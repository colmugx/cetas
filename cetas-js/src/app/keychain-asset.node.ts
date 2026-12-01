/**
 * Keychain addon location for the Node/npm bundle: the addon ships next to
 * `dist/cetas.js` in the same package, so it is resolved from the bundle's own
 * directory and never from PATH, the working directory, or the network.
 */
import { join } from "node:path";

export function keychainAddonPath(): string | null {
  return join(import.meta.dir, "cetas-keychain.node");
}
