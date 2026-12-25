/**
 * Fuwabox helper binary location for development runs (`bun host.ts`, `bun test`).
 * Bundled builds resolve a different variant: the compiled Bun executable embeds
 * the helper via `fuwabox-asset.bun.ts`, and the Node/npm bundle ships it next
 * to `dist/cetas.js` via `fuwabox-asset.node.ts`.
 */
import { existsSync } from "node:fs";
import { join } from "node:path";

export function fuwaboxHelperAssetPath(): string | null {
  const rootDir = join(import.meta.dir, "..", "..");
  const binName =
    process.platform === "win32" ? "fuwabox-helper.exe" : "fuwabox-helper";
  const candidates = [
    join(rootDir, "native", binName),
    join(
      rootDir,
      "..",
      "..",
      "fuwabox",
      "_build",
      "native",
      "debug",
      "build",
      "src",
      "helper",
      "helper.exe",
    ),
    join(
      rootDir,
      "..",
      "..",
      "fuwabox",
      "_build",
      "native",
      "release",
      "build",
      "src",
      "helper",
      "helper.exe",
    ),
  ];
  for (const candidate of candidates) {
    if (existsSync(candidate)) {
      return candidate;
    }
  }
  return null;
}
