/**
 * Fuwabox helper binary location for a compiled Bun executable. The file import
 * attribute embeds the helper inside the single-file binary and hands back a
 * `/$bunfs/...` path that `fuwabox-helper.ts` materializes once on disk.
 */
// @ts-expect-error - Bun's file import attribute has no TypeScript form.
import helperPath from "../../native/fuwabox-helper" with { type: "file" };

export function fuwaboxHelperAssetPath(): string | null {
  return helperPath as string;
}
