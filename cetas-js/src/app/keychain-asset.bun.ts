/**
 * Keychain addon location for a compiled Bun executable. The import attribute
 * makes Bun embed the Mach-O addon and hand back a `/$bunfs/...` path, so the
 * shipped binary needs no addon beside it.
 */
// @ts-expect-error - Bun's file import attribute has no TypeScript form.
import addonPath from "../../native/cetas-keychain.node" with { type: "file" };

export function keychainAddonPath(): string | null {
  return addonPath as string;
}
