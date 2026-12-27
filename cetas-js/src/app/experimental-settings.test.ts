import { mkdtemp, readFile, rm, stat, writeFile, mkdir } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, test } from "bun:test";
import {
  experimentalSettingsPath,
  isFuwaboxPlatformSupported,
  readExperimentalSandboxEnabled,
  setExperimentalSandboxEnabled,
} from "./experimental-settings.ts";

const tempDirs: string[] = [];

async function makeTempHome(): Promise<string> {
  const dir = await mkdtemp(join(tmpdir(), "cetas-exp-settings-"));
  tempDirs.push(dir);
  return dir;
}

afterEach(async () => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop()!;
    await rm(dir, { recursive: true, force: true });
  }
});

describe("experimental-settings", () => {
  test("sandbox defaults to true without creating experimental.json", async () => {
    const home = await makeTempHome();
    expect(await readExperimentalSandboxEnabled(home)).toBe(true);
    await expect(stat(experimentalSettingsPath(home))).rejects.toThrow();
  });

  test("toggling sandbox preserves existing keys like bun_runtime", async () => {
    const home = await makeTempHome();
    const dir = join(home, ".cetas");
    await mkdir(dir, { recursive: true });
    await writeFile(
      experimentalSettingsPath(home),
      JSON.stringify({ bun_runtime: true }, null, 2) + "\n",
      "utf8",
    );

    expect(await readExperimentalSandboxEnabled(home)).toBe(true);
    await setExperimentalSandboxEnabled(home, false);
    expect(await readExperimentalSandboxEnabled(home)).toBe(false);

    const saved = JSON.parse(await readFile(experimentalSettingsPath(home), "utf8"));
    expect(saved).toEqual({ bun_runtime: true, sandbox: false });

    await setExperimentalSandboxEnabled(home, true);
    expect(await readExperimentalSandboxEnabled(home)).toBe(true);
  });

  test("malformed experimental.json defaults sandbox to true", async () => {
    const home = await makeTempHome();
    const dir = join(home, ".cetas");
    await mkdir(dir, { recursive: true });
    await writeFile(experimentalSettingsPath(home), "{not json", "utf8");
    expect(await readExperimentalSandboxEnabled(home)).toBe(true);
  });

  test("platform support skips win32", () => {
    expect(isFuwaboxPlatformSupported("darwin")).toBe(true);
    expect(isFuwaboxPlatformSupported("linux")).toBe(true);
    expect(isFuwaboxPlatformSupported("win32")).toBe(false);
  });
});
