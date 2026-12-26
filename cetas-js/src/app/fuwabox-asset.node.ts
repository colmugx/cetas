/**
 * Fuwabox helper binary location for the Node/npm bundle:
 * - Windows does not use local fuwabox (future: fuwapod), so return null.
 * - Unix npm packages stage per-platform helpers under
 *   `dist/native/<platform>-<arch>/fuwabox-helper`, with fallback to an
 *   adjacent `dist/fuwabox-helper` for local builds.
 */
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export function fuwaboxHelperAssetPath(): string | null {
  if (process.platform === "win32") {
    return null;
  }
  const dir =
    typeof import.meta.dir === "string"
      ? import.meta.dir
      : dirname(fileURLToPath(import.meta.url));
  const target = `${process.platform}-${process.arch}`;
  const platformCandidate = join(dir, "native", target, "fuwabox-helper");
  if (existsSync(platformCandidate)) {
    return platformCandidate;
  }
  const adjacentCandidate = join(dir, "fuwabox-helper");
  return existsSync(adjacentCandidate) ? adjacentCandidate : null;
}
