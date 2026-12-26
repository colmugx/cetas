/**
 * Bootstrap a bundled `fuwabox-helper` binary before initializing MoonBit's
 * `ShellTools` (Codex-CLI style). No Worker thread is needed: `posoco-ext-bash`
 * spawns each sandboxed command as an async detached subprocess and tears down
 * the entire process group (`-pid`) on timeout or cancellation.
 */
import { chmodSync, copyFileSync, existsSync, mkdirSync, renameSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { fuwaboxHelperAssetPath } from "./fuwabox-asset.ts";

function materializeEmbeddedHelper(
  assetPath: string,
  version: string,
): string | null {
  if (!assetPath.startsWith("/$bunfs/") && !assetPath.startsWith("/~BUN/")) {
    return assetPath;
  }
  try {
    const safeVersion = version.replace(/[^a-zA-Z0-9._-]/g, "_") || "dev";
    const cacheDir = join(homedir(), ".cache", "cetas", "bin");
    mkdirSync(cacheDir, { recursive: true });
    const ext = process.platform === "win32" ? ".exe" : "";
    const target = join(cacheDir, `fuwabox-helper-${safeVersion}${ext}`);
    if (!existsSync(target)) {
      const tmp = `${target}.${process.pid}.tmp`;
      copyFileSync(assetPath, tmp);
      if (process.platform !== "win32") {
        chmodSync(tmp, 0o755);
      }
      renameSync(tmp, target);
    }
    return target;
  } catch {
    return null;
  }
}

export function bootstrapFuwaboxHelper(version: string): string | null {
  const existing = process.env.FUWABOX_HELPER?.trim();
  if (existing) {
    return existing;
  }
  const asset = fuwaboxHelperAssetPath();
  if (!asset) {
    return null;
  }
  const resolved = materializeEmbeddedHelper(asset, version);
  if (!resolved) {
    return null;
  }
  process.env.FUWABOX_HELPER = resolved;
  // On Linux (15/15) and macOS (10/10 conformance pass), default a bundled
  // helper to fail-closed `required` unless the user opted out via CETAS_SANDBOX.
  if (
    (process.platform === "linux" || process.platform === "darwin") &&
    !process.env.CETAS_SANDBOX?.trim()
  ) {
    process.env.CETAS_SANDBOX = "required";
  }
  return resolved;
}
