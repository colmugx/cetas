/**
 * Fuwabox helper binary location for the Node/npm bundle: the helper ships
 * beside `dist/cetas.js` in the same package directory.
 */
import { existsSync } from "node:fs";
import { join } from "node:path";

export function fuwaboxHelperAssetPath(): string | null {
  const name =
    process.platform === "win32" ? "fuwabox-helper.exe" : "fuwabox-helper";
  const candidate = join(import.meta.dir, name);
  return existsSync(candidate) ? candidate : null;
}
