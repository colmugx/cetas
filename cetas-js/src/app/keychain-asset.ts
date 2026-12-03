/**
 * Keychain addon location for development runs (`bun host.ts`, `bun test`).
 * Bundled builds resolve a different variant: the compiled Bun executable
 * embeds the addon, and the npm bundle ships it next to `dist/cetas.js`.
 */
import { join } from "node:path";

export function keychainAddonPath(): string | null {
  return join(import.meta.dir, "..", "..", "native", "cetas-keychain.node");
}
