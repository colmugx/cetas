/**
 * Keychain addon location for development runs (`bun host.ts`, `bun test`).
 * Bundled builds resolve a different variant: the compiled Bun executable
 * embeds the addon, and the npm bundle ships it next to `dist/cetas.js`.
 *
 * When running from a fresh checkout on macOS before `bun build.ts` has run,
 * compile `native/cetas-keychain.node` on demand so `keychainAvailable()`
 * works immediately in development mode.
 */
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { join } from "node:path";

export function keychainAddonPath(): string | null {
  if (process.platform !== "darwin") return null;
  const rootDir = join(import.meta.dir, "..", "..");
  const addonPath = join(rootDir, "native", "cetas-keychain.node");
  if (!existsSync(addonPath)) {
    const sourcePath = join(rootDir, "native", "keychain_addon.c");
    const coreDir = join(rootDir, "..", "extension", "posoco-kit-keychain", "src");
    if (existsSync(sourcePath) && existsSync(coreDir)) {
      try {
        spawnSync(
          "cc",
          [
            "-shared",
            "-fPIC",
            "-O2",
            "-I",
            coreDir,
            sourcePath,
            "-o",
            addonPath,
            "-framework",
            "Security",
            "-framework",
            "CoreFoundation",
          ],
          { cwd: rootDir, stdio: "ignore" },
        );
      } catch {
        // Best-effort dev compile; loadAddon handles a missing file cleanly.
      }
    }
  }
  return addonPath;
}
