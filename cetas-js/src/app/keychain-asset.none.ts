/**
 * Keychain addon location for platforms without the macOS backend. Builds
 * for those targets resolve this module instead of embedding a Mach-O addon,
 * so `keychain` reports unavailable instead of shipping a dead binary.
 */
export function keychainAddonPath(): string | null {
  return null;
}
