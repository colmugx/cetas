/**
 * Real host path for M7 held mail.
 *
 * The JS terminal itself (CetasApplication + MoonbitCetasAgentBridge) opts
 * into a `hold` inbound policy, publishes its own peer endpoint, parks an
 * inbound one-way message instead of dropping it, and delivers it only when
 * the local human releases it. The second PeerRuntime here is only the caller:
 * nothing in this test stands in for the JS terminal's own wiring, and the
 * model's tool catalog has no release operation to call.
 */
import { afterEach, describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { CetasApplication } from "../application.ts";
import { MoonbitCetasAgentBridge } from "../moonbit-bridge.ts";
import { PeerRuntime, peerDir } from "./runtime.ts";

const SESSION = "peer-hold-host-session";
const PAYLOAD = "peer-hold-host: the tenant_id migration is done";

const cleanup: string[] = [];
const envBefore = {
  CETAS_PEER_ENABLED: process.env.CETAS_PEER_ENABLED,
  CETAS_PEER_INBOUND: process.env.CETAS_PEER_INBOUND,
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

async function startHost(): Promise<Host> {
  const cwd = await mkdtemp(join(tmpdir(), "cetas-peer-hold-"));
  const home = await mkdtemp(join(tmpdir(), "cetas-peer-hold-home-"));
  cleanup.push(cwd, home);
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
  process.env.CETAS_PEER_INBOUND = "hold";
  process.env.CETAS_HOME = home;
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
    const body = new TextDecoder().decode(init.body as Uint8Array);
    requests.push(body);
    return textSse("acknowledged the released peer message");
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

afterEach(async () => {
  restoreEnv();
  for (const path of cleanup.splice(0)) {
    await rm(path, { recursive: true, force: true });
  }
});

describe("M7 JS held mail over the real host", () => {
  test(
    "an inbound hold parks one-way mail until the local human releases it",
    async () => {
      const host = await startHost();
      const caller = await PeerRuntime.start({
        dir: peerDir(host.home),
        sessionId: "peer-hold-caller",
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
        expect(peers.map((peer) => peer.session_id)).toEqual([SESSION]);

        // The peer is acknowledged but nothing enters the session yet.
        expect((await caller.send(peers[0], "msg_hold_host_1", PAYLOAD)).status).toBe("held");
        expect(host.requests).toHaveLength(0);
        const held = await host.app.heldPeerMail();
        expect(held).toHaveLength(1);
        expect(held[0]).toMatchObject({
          messageId: "msg_hold_host_1",
          fromSession: "peer-hold-caller",
          fromSurface: "cetas-js",
          text: PAYLOAD,
        });

        // Releasing is the local human's action and starts a wakeup turn with
        // the lower-trust envelope as its only body.
        expect(await host.app.releasePeerHeld("msg_hold_host_1")).toBe(true);
        await waitFor(() => host.requests.length === 1, "the released message never woke the session");
        const request = JSON.parse(host.requests[0]) as {
          input?: Array<{ content?: Array<{ text?: string }> }>;
          tools?: Array<{ name?: string }>;
        };
        const bodies = (request.input ?? [])
          .flatMap((message) => (message.content ?? []).map((part) => part.text ?? ""))
          .join("\n");
        expect(bodies).toContain(PAYLOAD);
        expect(bodies).toContain('trust="false"');
        expect(bodies).toContain('kind="peer-message"');
        expect(await host.app.heldPeerMail()).toHaveLength(0);

        // The model's catalog carries the peer tools but no release operation:
        // held mail can only be approved by the local human.
        const peerTools = (request.tools ?? [])
          .map((tool) => tool.name ?? "")
          .filter((name) => name.startsWith("peer_"));
        expect(peerTools.sort()).toEqual(["peer_ask", "peer_delegate", "peer_inspect", "peer_list", "peer_reply", "peer_send"]);
        expect(peerTools.some((name) => name.includes("release") || name.includes("hold"))).toBe(false);
      } finally {
        await caller.close();
        host.restoreFetch();
        await host.app.shutdown().catch(() => undefined);
      }
    },
    60_000,
  );

  test(
    "discarding held mail never wakes the session",
    async () => {
      const host = await startHost();
      const caller = await PeerRuntime.start({
        dir: peerDir(host.home),
        sessionId: "peer-hold-caller-2",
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
        expect((await caller.send(peers[0], "msg_hold_host_2", PAYLOAD)).status).toBe("held");
        expect(await host.app.discardPeerHeld("msg_hold_host_2")).toBe(true);
        expect(await host.app.heldPeerMail()).toHaveLength(0);
        expect(await host.app.releasePeerHeld("msg_hold_host_2")).toBe(false);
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
