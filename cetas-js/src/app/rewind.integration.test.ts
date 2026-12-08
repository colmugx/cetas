import { afterEach, describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";

import {
  CetasJsConfig,
  CetasJsRuntime,
  cetas_js_rewind,
  cetas_js_run_turn_result,
  cetas_js_runtime_create_agent,
  cetas_js_shutdown,
} from "mbt:colmugx/cetas-js/lib";

const cleanup: string[] = [];

async function readRequestBody(body: unknown): Promise<string> {
  return new TextDecoder().decode(body as Uint8Array);
}

// Typed fakes cannot see the wire, so this suite drives the real MoonBit
// bridge against a temp sessionsDir and asserts on the JSONL bytes on disk:
// only the first `from_index` message lines remain and the kept lines are
// byte-identical to the original prefix. Line 0 is not byte-stable: posoco
// recomputes `posoco.context_state` for the kept transcript on every rewind
// and persists it through `SessionPort::checkpoint`, so the assertion is about
// the messages, not the header.
afterEach(async () => {
  for (const path of cleanup.splice(0)) {
    await rm(path, { recursive: true });
  }
});

function jsonlLines(text: string): string[] {
  return text.split("\n").filter((line) => line.length > 0);
}

describe("cetas_js_rewind wire format", () => {
  test("truncates the session JSONL to the kept message prefix", async () => {
    const cwd = await mkdtemp(join(tmpdir(), "cetas-js-rewind-"));
    const home = await mkdtemp(join(tmpdir(), "cetas-js-rewind-home-"));
    const sessionsDir = await mkdtemp(join(tmpdir(), "cetas-js-rewind-sessions-"));
    cleanup.push(cwd, home, sessionsDir);
    const replies = ["first reply", "second reply", "replacement reply"];
    const requests: string[] = [];
    const originalFetch = globalThis.fetch;
    globalThis.fetch = (async (input, init) => {
      // Only the model endpoint is scripted; other extensions sharing
      // globalThis.fetch degrade silently on a 503.
      if (!String(input).startsWith("http://cetas.test")) {
        return new Response("service unavailable", { status: 503 });
      }
      if (init?.body === undefined || init.body === null) {
        throw new Error("model request body is required");
      }
      const reply = replies[requests.length];
      requests.push(await readRequestBody(init.body));
      if (reply === undefined) {
        throw new Error("model received more requests than scripted");
      }
      return new Response(
        [
          `data: ${JSON.stringify({ choices: [{ delta: { content: reply } }] })}`,
          `data: ${JSON.stringify({
            choices: [{ finish_reason: "stop" }],
            usage: { prompt_tokens: 1, completion_tokens: 1, total_tokens: 2 },
          })}`,
          "",
        ].join("\n\n"),
        { headers: { "content-type": "text/event-stream" } },
      );
    }) as typeof fetch;

    try {
      await mkdir(join(home, ".cetas"), { recursive: true });
      await Bun.write(
        join(home, ".cetas/settings.json"),
        JSON.stringify({
          providers: {
            deepseek: {
              api_key: "test-key",
              base_url: "http://cetas.test/v1",
              model: "scripted-model",
            },
          },
        }),
      );
      // sessionsDir is passed explicitly (5th ctor arg) so the transcript
      // lands in the temp root instead of <home>/.cetas/sessions.
      const config = new (CetasJsConfig as unknown as new (
        cwd: string,
        maxToolRounds: number,
        home: string,
        permissionMode: string,
        sessionsDir: string,
      ) => unknown)(cwd, 4, home, "workspace_write", sessionsDir);
      const runtime = new (CetasJsRuntime as unknown as new (config: unknown) => CetasJsRuntime)(config);
      const agent = await cetas_js_runtime_create_agent(
        runtime,
        () => undefined,
        () => undefined,
        async () => {
          throw new Error("unexpected UI request in rewind integration test");
        },
        () => false,
      );

      try {
        const signal = new AbortController().signal;
        await cetas_js_run_turn_result(agent, "first question", "[]", "rewind-session", signal);
        await cetas_js_run_turn_result(agent, "follow-up", "[]", "rewind-session", signal);

        const sessionPath = join(sessionsDir, "rewind-session.jsonl");
        const before = jsonlLines(await Bun.file(sessionPath).text());
        // Persisted layout: line 0 metadata, then one line per message. The
        // workspace_write has no permission reminder, but the PTC mode
        // hook persists one <ptc-context> reminder. It is updated in place
        // on later turns, so there is only one PTC context message:
        // metadata | system | user1 | ptc-context | assistant1 | user2 | assistant2.
        expect(before).toHaveLength(7);
        // Line 0 is the metadata record; posoco core persists its projected
        // context state there since 0.15.0.
        const metadata = JSON.parse(before[0]!) as Record<string, unknown>;
        expect(Object.hasOwn(metadata, "posoco.context_state")).toBe(true);
        expect(before[1]).toContain("\"role\":\"system\"");
        expect(before[2]).toContain("first question");
        expect(before[3]).toContain("ptc-context");
        expect(before[4]).toContain("first reply");
        expect(before[5]).toContain("follow-up");
        expect(before[6]).toContain("second reply");

        // Rewind past the second exchange: keep messages [0, 4) =
        // system + first question + PTC context + first reply.
        const rewound = await cetas_js_rewind(agent, "rewind-session", 4);
        expect(JSON.parse(rewound)).toMatchObject({ ok: true });

        const afterText = await Bun.file(sessionPath).text();
        const after = jsonlLines(afterText);
        expect(after).toHaveLength(5);
        // The kept message lines are the original prefix, byte-for-byte. The
        // header is rewritten by posoco's rewind: it recomputes the context
        // state for the kept transcript and checkpoints it
        // (`rewind_metadata_checkpoint`), so `reading_message_count` shrinks
        // with the transcript while the title stays.
        const afterMetadata = JSON.parse(after[0]!) as {
          "posoco.title"?: string;
          "posoco.context_state"?: { reading_message_count?: number };
        };
        expect(afterMetadata["posoco.title"]).toBe("first question");
        expect(afterMetadata["posoco.context_state"]?.reading_message_count).toBe(4);
        expect(after.slice(1)).toEqual(before.slice(1, 5));

        // An out-of-range index clamps to the message count. The header moves
        // again even though nothing is truncated: `context_version` is the core
        // journal revision, so the recomputed header never matches the one on
        // disk. No message line may move.
        const clamped = await cetas_js_rewind(agent, "rewind-session", 999);
        expect(JSON.parse(clamped)).toMatchObject({ ok: true });
        const afterClamp = jsonlLines(await Bun.file(sessionPath).text());
        expect(afterClamp).toHaveLength(5);
        expect(afterClamp.slice(1)).toEqual(after.slice(1));

        // Storage-level failures ride the JSON envelope, not a rejection.
        const invalid = await cetas_js_rewind(agent, "..", 0);
        const invalidParsed = JSON.parse(invalid) as { ok: boolean; error?: string };
        expect(invalidParsed.ok).toBe(false);
        // The id is rejected while the runtime loads the session for the
        // rewind, so the category and the id travel, not the stage label: the
        // runtime, not the store, decides which operation touches it first.
        expect(invalidParsed.error).toContain("SessionError::Load");
        expect(invalidParsed.error).toContain("session_id='..'");

        // The same live Agent must use the rewound transcript, not the
        // pre-rewind snapshot it had already loaded into memory.
        await cetas_js_run_turn_result(agent, "replacement question", "[]", "rewind-session", signal);
        expect(requests).toHaveLength(3);
        const replacementRequest = requests[2]!;
        // Scope the assertion to the transcript: the system prompt and the
        // static tool descriptions legitimately contain these words.
        const replacementMessages = (
          JSON.parse(replacementRequest) as {
            messages: Array<{ role: string; content: unknown }>;
          }
        ).messages
          .filter((message) => message.role !== "system")
          .map((message) => JSON.stringify(message.content))
          .join("\n");
        expect(replacementMessages).toContain("first question");
        expect(replacementMessages).toContain("first reply");
        expect(replacementMessages).toContain("replacement question");
        expect(replacementMessages).not.toContain("follow-up");
        expect(replacementMessages).not.toContain("second reply");

        const replacementTranscript = await Bun.file(sessionPath).text();
        expect(replacementTranscript).toContain("replacement question");
        expect(replacementTranscript).toContain("replacement reply");
        // The persisted file also carries the system prompt, which quotes
        // workspace and environment text verbatim; only the message lines are
        // the transcript this assertion is about.
        const replacementMessageLines = jsonlLines(replacementTranscript)
          .slice(1)
          .filter((line) => !line.includes("\"role\":\"system\""));
        expect(replacementMessageLines.join("\n")).not.toContain("follow-up");
        expect(replacementMessageLines.join("\n")).not.toContain("second reply");
      } finally {
        await cetas_js_shutdown(agent);
      }
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
});
