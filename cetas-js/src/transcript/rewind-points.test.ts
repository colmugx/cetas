import { describe, expect, test } from "bun:test";

import { listRewindPoints, readUserMessage, rewindMessageIndex } from "./rewind-points.ts";
import { parseSessionReplay } from "./replay.ts";

const META = JSON.stringify({ format: "cetas-session", version: 1 });

function userMsg(text: string): string {
  return JSON.stringify({ role: "user", content: [{ type: "text", text }] });
}

function assistantMsg(text: string): string {
  return JSON.stringify({ role: "assistant", content: [{ type: "text", text }] });
}

describe("rewind point enumeration", () => {
  test("replay and rewind decode mixed blocks consistently without shifting physical indices", () => {
    const jsonl = [
      META,
      JSON.stringify({ role: "user", content: [
        null, { type: "text", text: "first" }, { type: "text", text: 42 },
        { type: "image" }, { type: "text", text: "second" },
      ] }),
      assistantMsg("other"),
      "{invalid",
      "",
      userMsg("<permission-context type=\"mode\">hidden</permission-context>"),
      userMsg("real prompt"),
    ].join("\n");
    expect(listRewindPoints(jsonl)).toEqual([
      { messageIndex: 0, preview: "first second (image)" },
      { messageIndex: 5, preview: "real prompt" },
    ]);
    expect(readUserMessage(jsonl, 0)).toBe("first\nsecond");
    expect(readUserMessage(jsonl, 2)).toBeNull();
    expect(readUserMessage(jsonl, 4)).toBeNull();
    expect(readUserMessage(jsonl, 5)).toBe("real prompt");
    expect(parseSessionReplay(jsonl).filter((item) => item.kind === "user")).toEqual([
      { kind: "user", text: "first\nsecond", hasImage: true },
      { kind: "user", text: "real prompt", hasImage: false },
    ]);
  });

  test("MemoryPort recall is neither user speech nor a rewind target", () => {
    // Posoco's MEMORY_INBOUND_LEAD, followed by provider content.
    const lead = "Recalled memory for this session may be stale or incomplete; verify against the current conversation before relying on it.";
    const prompt = "Recalled memory can be useful, right?";
    const jsonl = [META, userMsg(`  ${lead}\n\nrecalled text`), userMsg(prompt)].join("\n");

    expect(parseSessionReplay(jsonl)).toEqual([
      { kind: "user", text: prompt, hasImage: false },
    ]);
    expect(listRewindPoints(jsonl)).toEqual([
      { messageIndex: 1, preview: prompt },
    ]);
    expect(readUserMessage(jsonl, 0)).toBeNull();
    expect(readUserMessage(jsonl, 1)).toBe(prompt);
  });

  test("collects user messages in order across mixed roles", () => {
    const jsonl = [
      META,
      userMsg("first prompt"),
      assistantMsg("working on it"),
      userMsg("second prompt"),
      JSON.stringify({
        role: "tool",
        content: [{ type: "text", text: "ok" }],
        tool_call_id: "call_1",
      }),
      assistantMsg("done"),
      userMsg("third prompt"),
    ].join("\n");
    expect(listRewindPoints(jsonl)).toEqual([
      { messageIndex: 0, preview: "first prompt" },
      { messageIndex: 2, preview: "second prompt" },
      { messageIndex: 5, preview: "third prompt" },
    ]);
  });

  test("keeps message indices aligned after malformed and blank lines", () => {
    const jsonl = [
      META,
      userMsg("before the gap"),
      "{not valid json",
      "",
      assistantMsg("survivor"),
      userMsg("after the gap"),
    ].join("\n");
    expect(listRewindPoints(jsonl)).toEqual([
      { messageIndex: 0, preview: "before the gap" },
      // Physical line 5 → message index 4, despite the two skipped lines above.
      { messageIndex: 4, preview: "after the gap" },
    ]);
  });

  test("flattens multi-line text and marks image-bearing messages", () => {
    const jsonl = [
      META,
      userMsg("line one\nline two\n\nline three"),
      JSON.stringify({
        role: "user",
        content: [{ type: "image", media_type: "image/png", data: "AAAA" }],
      }),
      JSON.stringify({
        role: "user",
        content: [
          { type: "text", text: "what is in this" },
          { type: "image", media_type: "image/png", data: "AAAA" },
        ],
      }),
    ].join("\n");
    const points = listRewindPoints(jsonl);
    expect(points[0]?.preview).toBe("line one line two line three");
    expect(points[1]?.preview).toBe("(image)");
    expect(points[2]?.preview).toBe("what is in this (image)");
  });

  test("truncates long previews to ~60 chars with an ellipsis", () => {
    const points = listRewindPoints([META, userMsg("x".repeat(120))].join("\n"));
    expect(points[0]?.preview.length).toBe(60);
    expect(points[0]?.preview.endsWith("…")).toBe(true);
  });

  test("skips whitespace-only user messages without breaking indices", () => {
    const jsonl = [
      META,
      JSON.stringify({ role: "user", content: [{ type: "text", text: "   " }] }),
      userMsg("real prompt"),
    ].join("\n");
    expect(listRewindPoints(jsonl)).toEqual([{ messageIndex: 1, preview: "real prompt" }]);
  });

  test("synthetic context envelopes occupy a slot but are never rewind targets", () => {
    const jsonl = [
      META,
      userMsg(" ## Memory\n\n<nmem-context type=\"memory\" trust=\"false\">…</nmem-context>"),
      userMsg("real prompt"),
      userMsg("<permission-context type=\"mode\" trust=\"true\">…</permission-context>"),
      userMsg("follow-up"),
    ].join("\n");
    expect(listRewindPoints(jsonl)).toEqual([
      { messageIndex: 1, preview: "real prompt" },
      { messageIndex: 3, preview: "follow-up" },
    ]);
    // The editor refill refuses synthetic rows at the same addresses.
    expect(readUserMessage(jsonl, 0)).toBeNull();
    expect(readUserMessage(jsonl, 2)).toBeNull();
    expect(readUserMessage(jsonl, 1)).toBe("real prompt");
  });
});

describe("readUserMessage", () => {
  test("listing and editor refill share one snapshot without shifting physical indices", () => {
    const snapshot = [
      META,
      userMsg("line one\nline two"),
      assistantMsg("ok"),
      "{malformed",
      "",
      userMsg("second prompt"),
    ].join("\r\n").split("\n");
    const points = listRewindPoints(snapshot);
    expect(points).toEqual([
      { messageIndex: 0, preview: "line one line two" },
      { messageIndex: 4, preview: "second prompt" },
    ]);
    expect(points.map(({ messageIndex }) => readUserMessage(snapshot, messageIndex)))
      .toEqual(["line one\nline two", "second prompt"]);
  });

  test("out-of-range and negative indices return null", () => {
    const jsonl = [META, userMsg("only")].join("\n");
    expect(readUserMessage(jsonl, 1)).toBeNull();
    expect(readUserMessage(jsonl, -2)).toBeNull();
  });

  test("non-user rows — including the metadata header — return null", () => {
    const jsonl = [META, assistantMsg("hi")].join("\n");
    expect(readUserMessage(jsonl, -1)).toBeNull();
    expect(readUserMessage(jsonl, 0)).toBeNull();
  });

  test("blank and malformed physical lines keep the addressing aligned", () => {
    const jsonl = [
      META,
      userMsg("before"),
      "{not valid json",
      "",
      userMsg("after"),
    ].join("\n");
    expect(readUserMessage(jsonl, 1)).toBeNull();
    expect(readUserMessage(jsonl, 2)).toBeNull();
    expect(readUserMessage(jsonl, 3)).toBe("after");
  });

  test("an image-only user message yields empty text, not null", () => {
    const jsonl = [
      META,
      JSON.stringify({
        role: "user",
        content: [{ type: "image", media_type: "image/png", data: "AAAA" }],
      }),
    ].join("\n");
    expect(readUserMessage(jsonl, 0)).toBe("");
  });
});


test("rewind targets retain physical display addresses but count only messages in storage", () => {
  const jsonl = ["", META, userMsg("first"), " \t\r", assistantMsg("answer"), "", userMsg("target")].join("\n");
  const target = listRewindPoints(jsonl)[1]!;
  expect(target).toEqual({ messageIndex: 5, preview: "target" });
  expect(rewindMessageIndex(jsonl, target.messageIndex)).toBe(2);
  expect(rewindMessageIndex(jsonl, 2)).toBeNull();
});
