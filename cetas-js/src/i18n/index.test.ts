import { afterEach, expect, test } from "bun:test";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { getLocale, normalizeLocale, resolveLocale, saveLocalePreference, setLocale, t, tf } from "./index.ts";
import type { Locale } from "./index.ts";

afterEach(() => setLocale("en-US"));

test("the same catalog renders in English and Chinese", () => {
  expect(normalizeLocale("zh_CN.UTF-8")).toBe("zh-CN");
  setLocale("zh-CN");
  expect(t("welcome.tagline")).toContain("智能体");
  expect(tf("notice.queued", { count: 3 })).toContain("3");
});

test("CLI overrides environment, which overrides shared settings", () => {
  const home = mkdtempSync(join(tmpdir(), "cetas-i18n-"));
  try {
    mkdirSync(join(home, ".cetas"));
    writeFileSync(join(home, ".cetas", "settings.json"), '{"providers":{"example":{}},"ui":{"theme":"dark"}}');
    saveLocalePreference(home, "zh-CN");
    const root = JSON.parse(readFileSync(join(home, ".cetas", "settings.json"), "utf8"));
    expect(root.providers).toEqual({ example: {} });
    expect(root.ui.theme).toBe("dark");
    expect(resolveLocale({ argv: [], home, env: { LANG: "en_US.UTF-8" } })).toBe("zh-CN");
    expect(resolveLocale({ argv: [], home, env: { CETAS_LANG: "en-US" } })).toBe("en-US");
    expect(resolveLocale({ argv: ["--lang", "zh-CN"], home, env: { CETAS_LANG: "en-US" } })).toBe("zh-CN");
    expect(getLocale()).toBe("en-US");
  } finally { rmSync(home, { recursive: true, force: true }); }
});

test("unsupported system locale does not mask later supported variables", () => {
  const home = mkdtempSync(join(tmpdir(), "cetas-i18n-"));
  try {
    expect(resolveLocale({ argv: [], home, env: { LC_ALL: "C.UTF-8", LC_MESSAGES: "zh_CN.UTF-8", LANG: "en_US.UTF-8" } })).toBe("zh-CN");
    expect(resolveLocale({ argv: [], home, env: { LC_ALL: "fr_FR", LC_MESSAGES: "C", LANG: "zh_CN" } })).toBe("zh-CN");
    expect(resolveLocale({ argv: [], home, env: { LC_ALL: "fr_FR", LANG: "C" }, systemLocale: "zh-CN" })).toBe("en-US");
    expect(resolveLocale({ argv: [], home, env: {}, systemLocale: "zh-CN" })).toBe("zh-CN");
  } finally { rmSync(home, { recursive: true, force: true }); }
});

interface LocaleContractCase {
  name: string;
  args: string[];
  env: Record<string, string>;
  settings?: string;
  locale?: Locale;
  error?: boolean;
}

const contract = JSON.parse(readFileSync(new URL("../../../i18n/locale-contract.json", import.meta.url), "utf8")) as LocaleContractCase[];
for (const fixture of contract) {
  test("shared locale contract: " + fixture.name, () => {
    const home = mkdtempSync(join(tmpdir(), "cetas-i18n-contract-"));
    try {
      if (fixture.settings !== undefined) {
        mkdirSync(join(home, ".cetas"));
        writeFileSync(join(home, ".cetas", "settings.json"), fixture.settings);
      }
      const resolve = () => resolveLocale({ argv: fixture.args, env: fixture.env, home, systemLocale: "en-US" });
      if (fixture.error) expect(resolve).toThrow();
      else if (fixture.locale === undefined) throw new Error(`contract case "${fixture.name}" asserts a locale but declares none`);
      else expect(resolve()).toBe(fixture.locale);
    } finally { rmSync(home, { recursive: true, force: true }); }
  });
}
