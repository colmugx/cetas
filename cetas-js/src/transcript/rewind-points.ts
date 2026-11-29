/**
 * Rewind-point enumeration over a persisted session transcript.
 *
 * Picker addresses are physical line numbers minus one. The Agent counts
 * decoded messages instead, so convert the selected address before rewinding.
 */

import { isSyntheticUserText } from "./replay.ts";
import { isRecord, textOfContent, type MessageContent } from "./message-content.ts";

export interface RewindPoint {
  /** Physical line index minus one. */
  messageIndex: number;
  /** Flat single-line preview of the message text, image-only rows marked "(image)". */
  preview: string;
}

const PREVIEW_MAX = 60;

/** A caller can reuse one split for listing and refilling the selected prompt. */
type RewindSource = string | readonly string[];

/** Shared filtering for both rewind listing and editor refill. */
function readUserContent(line: string): MessageContent | undefined {
  if (line.trim().length === 0) return undefined;
  let rec: unknown;
  try {
    rec = JSON.parse(line);
  } catch {
    return undefined;
  }
  if (!isRecord(rec) || rec.role !== "user") return undefined;
  const content = textOfContent(rec.content);
  return isSyntheticUserText(content.text) ? undefined : content;
}

function previewOf(text: string, hasImage: boolean): string {
  const flat = text.replace(/\s+/g, " ").trim();
  const parts = flat.length > 0 ? [flat] : [];
  if (hasImage) parts.push("(image)");
  const joined = parts.join(" ");
  return joined.length > PREVIEW_MAX ? `${joined.slice(0, PREVIEW_MAX - 1)}…` : joined;
}

/**
 * Full text of the user message at `messageIndex` — the editor-refill
 * counterpart of `listRewindPoints`, whose previews are truncated. Same
 * physical-line addressing; multi-line text keeps its newlines. Out-of-range,
 * blank/malformed, and non-user rows return null; an image-only user message
 * yields "" (there is no text to refill).
 */
export function readUserMessage(source: RewindSource, messageIndex: number): string | null {
  const lines = typeof source === "string" ? source.split("\n") : source;
  const line = lines[messageIndex + 1];
  return line === undefined ? null : (readUserContent(line)?.text ?? null);
}

/** User-message rewind points in transcript order, addressed by message index. */
export function listRewindPoints(source: RewindSource): RewindPoint[] {
  const points: RewindPoint[] = [];
  const lines = typeof source === "string" ? source.split("\n") : source;
  // Physical line 0 is the metadata header, never a message.
  for (let i = 1; i < lines.length; i++) {
    const content = readUserContent(lines[i]!);
    if (content === undefined) continue;
    // Guard on the flattened preview so whitespace-only rows don't render blank.
    const preview = previewOf(content.text, content.hasImage);
    if (preview.length === 0) continue;
    points.push({ messageIndex: i - 1, preview });
  }
  return points;
}

/** Convert a selected physical address to the Agent's decoded message index. */
export function rewindMessageIndex(source: RewindSource, messageIndex: number): number | null {
  const lines = typeof source === "string" ? source.split("\n") : source;
  const target = lines[messageIndex + 1];
  if (messageIndex < 0 || target === undefined || readUserContent(target) === undefined) {
    return null;
  }
  let index = -1;
  for (let i = 0; i <= messageIndex; i++) {
    if (/[^ \t\r]/.test(lines[i]!)) index++;
  }
  return index < 0 ? null : index;
}
