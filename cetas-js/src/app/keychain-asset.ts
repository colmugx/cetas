/**
 * Keychain addon location for the Bun builds.
 *
 * `with { type: "file" }` makes Bun embed the Mach-O addon in a compiled
 * single-file executable and hand back a `/$bunfs/...` path. The Node/npm
 * bundle swaps this module for `keychain-asset.node.ts` at build time, since
 * a Node bundle must ship the addon next to `dist/cetas.js` instead.
 */
// @ts-expect-error - Bun's file import attribute has no TypeScript form.
import addonPath from "../../native/cetas-keychain.node" with { type: "file" };

export function keychainAddonPath(): string | null {
  return addonPath as string;
}
