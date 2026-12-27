import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";

export function experimentalSettingsPath(home: string): string {
  return join(home, ".cetas", "experimental.json");
}

export function isFuwaboxPlatformSupported(
  platform: NodeJS.Platform = process.platform,
): boolean {
  return platform !== "win32";
}

function parseExperimentalObject(raw: string | undefined): Record<string, unknown> {
  if (raw === undefined) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return {};
    }
    return parsed as Record<string, unknown>;
  } catch {
    return {};
  }
}

export async function readExperimentalSandboxEnabled(home: string): Promise<boolean> {
  try {
    const raw = await readFile(experimentalSettingsPath(home), "utf8");
    const obj = parseExperimentalObject(raw);
    return obj.sandbox !== false;
  } catch (error: unknown) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return true;
    }
    return true;
  }
}

export async function setExperimentalSandboxEnabled(
  home: string,
  enabled: boolean,
): Promise<void> {
  const dir = join(home, ".cetas");
  const path = experimentalSettingsPath(home);
  let original: string | undefined;
  try {
    original = await readFile(path, "utf8");
  } catch (error: unknown) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") {
      throw error;
    }
  }
  const next = parseExperimentalObject(original);
  next.sandbox = enabled;
  await mkdir(dir, { recursive: true, mode: 0o700 });
  const temp = join(dir, `.experimental-${process.pid}-${randomUUID()}.tmp`);
  try {
    await writeFile(temp, JSON.stringify(next, null, 2) + "\n", {
      encoding: "utf8",
      mode: 0o600,
      flag: "wx",
    });
    await rename(temp, path);
  } finally {
    await rm(temp, { force: true });
  }
}
