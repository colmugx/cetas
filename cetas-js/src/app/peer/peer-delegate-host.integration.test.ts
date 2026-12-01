/**
 * Real host path for M7 inbound delegation.
 *
 * The JS terminal itself (CetasApplication + MoonbitCetasAgentBridge) opts
 * into M7 delegation, publishes its own peer endpoint, and answers an inbound
 * `peer.delegate` by running one bounded read-only child through the same
 * composer the `subagent` tool uses. The second PeerRuntime here is only the
 * caller: nothing in this test stands in for the JS terminal's own wiring.
 */
import { afterEach, describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { CetasApplication } from "../application.ts";
import { MoonbitCetasAgentBridge } from "../moonbit-bridge.ts";
import { PeerRuntime, peerDir } from "./runtime.ts";

const SESSION = "peer-delegate-host-session";
const TASK = "peer-delegate-host: summarize the workspace read-only";
const SUMMARY = "delegated summary: one note file, no writes";

const cleanup: string[] = [];
const envBefore = {
  CETAS_PEER_ENABLED: process.env.CETAS_PEER_ENABLED,
  CETAS_PEER_DELEGATE: process.env.CETAS_PEER_DELEGATE,
  CETAS_HOME: process.env.CETAS_HOME,
};

function restoreEnv(): void {
  for (const [key, value] of Object.entries(envBefore)) {
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
}

async function waitFor(predicate: () => boolean, message: string): Promise<void> {
  const deadline = Date.now() + 10_000;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error(message);
    await Bun.sleep(10);
  }
}

async function readRequestBody(body: unknown): Promise<string> {
  return new TextDecoder().decode(body as Uint8Array);
}

function textSse(text: string): Response {
  const body = [
    `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}`,
    `data: ${JSON.stringify({
      type: "response.completed",
      response: {
        status: "completed",
        output: [],
        usage: { input_tokens: 1, output_tokens: 1, total_tokens: 2 },
      },
    })}`,
    "data: [DONE]",
    "",
  ].join("\n\n");
  return new Response(body, { headers: { "content-type": "text/event-stream" } });
}

interface Host {
  app: CetasApplication;
  home: string;
  requests: string[];
  restoreFetch(): void;
}

async function startHost(delegate: boolean): Promise<Host> {
  const cwd = await mkdtemp(join(tmpdir(), "cetas-peer-delegate-"));
  const home = await mkdtemp(join(tmpdir(), "cetas-peer-delegate-home-"));
  cleanup.push(cwd, home);
  await writeFile(join(cwd, "note.txt"), "delegation fixture\n");
  await mkdir(join(home, ".cetas"), { recursive: true });
  await writeFile(
    join(home, ".cetas/settings.json"),
    JSON.stringify({
      providers: {
        openai: {
          api_key: "test-key",
          base_url: "http://cetas.test/v1",
          model: "scripted-model",
        },
      },
    }),
  );
  process.env.CETAS_PEER_ENABLED = "1";
  process.env.CETAS_HOME = home;
  if (delegate) process.env.CETAS_PEER_DELEGATE = "1";
  else delete process.env.CETAS_PEER_DELEGATE;
  const originalFetch = globalThis.fetch;
  const requests: string[] = [];
  globalThis.fetch = (async (input: unknown, init: { body?: unknown }) => {
    const url = String(input);
    if (!url.startsWith("http://cetas.test")) {
      return new Response("service unavailable", { status: 503 });
    }
    if (!url.endsWith("/responses")) {
      return new Response(JSON.stringify({ data: [] }), {
        headers: { "content-type": "application/json" },
      });
    }
    const body = await readRequestBody(init.body);
    requests.push(body);
    // Only the delegated child turn asks for this task; the terminal never
    // runs a main-session turn in this test.
    return textSse(body.includes(TASK) ? SUMMARY : "unexpected main-session turn");
  }) as unknown as typeof fetch;
  const config = {
    cwd,
    home,
    maxToolRounds: 4,
    sessionsDir: join(home, "sessions"),
  };
  const app = new CetasApplication({
    bridge: new MoonbitCetasAgentBridge(config),
    config,
    callbacks: {
      observerCallback: () => undefined,
      renderCallback: () => undefined,
      requestCallback: async () => "",
    },
    initialSessionId: SESSION,
  });
  await app.start();
  return {
    app,
    home,
    requests,
    restoreFetch: () => {
      globalThis.fetch = originalFetch;
    },
  };
}

async function filesUnder(dir: string): Promise<string[]> {
  try {
    const entries = await readdir(dir, { withFileTypes: true });
    const files: string[] = [];
    for (const entry of entries) {
      const full = join(dir, entry.name);
      if (entry.isDirectory()) files.push(...(await filesUnder(full)));
      else files.push(full);
    }
    return files;
  } catch {
    return [];
  }
}

afterEach(async () => {
  restoreEnv();
  for (const path of cleanup.splice(0)) {
    await rm(path, { recursive: true, force: true });
  }
});

describe("M7 JS inbound delegation over the real host", () => {
  test(
    "an inbound delegate runs one bounded read-only child and answers with its summary",
    async () => {
      const host = await startHost(true);
      const caller = await PeerRuntime.start({
        dir: peerDir(host.home),
        sessionId: "peer-delegate-caller",
        cwd: "/workspace/caller",
        model: "test/model",
        permissionMode: "workspace_write",
      });
      try {
        await waitFor(() => host.app.snapshot().state === "ready", "host never became ready");
        // The descriptor is written asynchronously after the agent binds the
        // active session; poll through real discovery instead of the file.
        let peers = await caller.list();
        for (let attempt = 0; attempt < 200 && peers.length === 0; attempt++) {
          await Bun.sleep(10);
          peers = await caller.list();
        }
        expect(peers.map((peer) => peer.session_id)).toEqual([SESSION]);
        const target = peers[0];
        expect(target.capabilities).toContain("peer.delegate");

        const reply = await caller.delegate(target, "corr_delegate_host_1", TASK, 20_000);
        expect(reply.ok).toBe(true);
        expect(reply.text).toContain(SUMMARY);

        // One real child model request, composed read-only: the delegated
        // task carries exactly the read/grep/glob face and the delegate
        // system prompt. There is no main-session request in this test.
        expect(host.requests).toHaveLength(1);
        const request = JSON.parse(host.requests[0]) as {
          tools?: Array<{ type?: string; name?: string }>;
          input?: unknown;
        };
        // Function tools are exactly the read-only face. Provider-hosted
        // tools (web_search) are added by the provider, not the child face.
        const tools = (request.tools ?? [])
          .filter((tool) => (tool as { type?: string }).type === "function")
          .map((tool) => tool.name ?? "");
        expect(tools.sort()).toEqual(["glob", "grep", "read"]);
        const input = JSON.stringify(request.input);
        expect(input).toContain("delegated by another Cetas session");
        expect(input).toContain("Mode: read-only");
        expect(input).toContain(TASK);

        // The task never enters the target's main transcript: the child store
        // is in-memory, so no persisted session carries the task or summary.
        for (const file of await filesUnder(join(host.home, "sessions"))) {
          const text = await readFile(file, "utf8");
          expect(text).not.toContain(TASK);
          expect(text).not.toContain(SUMMARY);
        }
        expect(host.app.snapshot().sessionId).toBe(SESSION);
      } finally {
        await caller.close();
        host.restoreFetch();
        await host.app.shutdown().catch(() => undefined);
      }
    },
    60_000,
  );

  test(
    "without the delegate opt-in the endpoint does not advertise delegation",
    async () => {
      const host = await startHost(false);
      const caller = await PeerRuntime.start({
        dir: peerDir(host.home),
        sessionId: "peer-delegate-caller-2",
        cwd: "/workspace/caller",
        model: "test/model",
        permissionMode: "workspace_write",
      });
      try {
        await waitFor(() => host.app.snapshot().state === "ready", "host never became ready");
        let peers = await caller.list();
        for (let attempt = 0; attempt < 200 && peers.length === 0; attempt++) {
          await Bun.sleep(10);
          peers = await caller.list();
        }
        expect(peers).toHaveLength(1);
        expect(peers[0].capabilities).not.toContain("peer.delegate");
        await expect(
          caller.delegate(peers[0], "corr_delegate_host_2", TASK, 10_000),
        ).rejects.toThrow(/does not advertise peer\.delegate/);
        expect(host.requests).toHaveLength(0);
      } finally {
        await caller.close();
        host.restoreFetch();
        await host.app.shutdown().catch(() => undefined);
      }
    },
    60_000,
  );
});
