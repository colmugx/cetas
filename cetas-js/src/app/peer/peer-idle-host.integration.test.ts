/**
 * Real host path for the M7 one-shot idle subscription.
 *
 * The JS terminal itself (CetasApplication + MoonbitCetasAgentBridge) opts into
 * M7, publishes its own peer endpoint, and reports its own turn boundaries as
 * presence. The second PeerRuntime here is only the caller: nothing stands in
 * for the terminal's wiring, so this proves that a subscription resolves
 * against the host's real turns and not against a timer.
 */
import { afterEach, describe, expect, test } from "bun:test";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { CetasApplication } from "../application.ts";
import { MoonbitCetasAgentBridge } from "../moonbit-bridge.ts";
import { PeerRuntime, peerDir } from "./runtime.ts";

const SESSION = "peer-idle-host-session";
const HELD_TURN = "peer-idle-host: hold this turn open";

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

async function waitFor(predicate: () => boolean | Promise<boolean>, message: string): Promise<void> {
  const deadline = Date.now() + 20_000;
  while (!(await predicate())) {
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
  /** Release the held model response and let the foreground turn finish. */
  release(): void;
  /** True once the held turn actually reached the model. */
  held(): boolean;
  restoreFetch(): void;
}

async function startHost(): Promise<Host> {
  const cwd = await mkdtemp(join(tmpdir(), "cetas-peer-idle-"));
  const home = await mkdtemp(join(tmpdir(), "cetas-peer-idle-home-"));
  cleanup.push(cwd, home);
  await writeFile(join(cwd, "note.txt"), "idle fixture\n");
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
  delete process.env.CETAS_PEER_DELEGATE;
  const originalFetch = globalThis.fetch;
  let heldSeen = false;
  let releaseHeld: () => void = () => undefined;
  const heldGate = new Promise<void>((resolve) => {
    releaseHeld = resolve;
  });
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
    if (body.includes(HELD_TURN)) {
      heldSeen = true;
      await heldGate;
      return textSse("held turn finished");
    }
    return textSse("peer message noted");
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
    release: () => releaseHeld(),
    held: () => heldSeen,
    restoreFetch: () => {
      globalThis.fetch = originalFetch;
    },
  };
}

async function hostPeer(caller: PeerRuntime): Promise<Awaited<ReturnType<PeerRuntime["list"]>>[number]> {
  let peers = await caller.list();
  for (let attempt = 0; attempt < 300 && peers.length === 0; attempt++) {
    await Bun.sleep(10);
    peers = await caller.list();
  }
  if (peers.length !== 1) throw new Error(`expected one peer, saw ${peers.length}`);
  return peers[0]!;
}

afterEach(async () => {
  restoreEnv();
  for (const path of cleanup.splice(0)) {
    await rm(path, { recursive: true, force: true });
  }
});

describe("M7 JS idle subscription over the real host", () => {
  test(
    "presence and the notice follow the host's own turn boundaries",
    async () => {
      const host = await startHost();
      const caller = await PeerRuntime.start({
        dir: peerDir(host.home),
        sessionId: "peer-idle-caller",
        cwd: "/workspace/caller",
        model: "test/model",
        permissionMode: "workspace_write",
      });
      try {
        await waitFor(() => host.app.snapshot().state === "ready", "host never became ready");
        const target = await hostPeer(caller);
        // The host advertises the subscription because it honours it.
        expect(target.capabilities).toContain("notify_when_idle");
        expect(target.busy).toBe(false);

        // Hold one real foreground turn open, then subscribe while it runs.
        const submission = await host.app.submitUserInput(HELD_TURN, SESSION);
        if (submission.kind !== "started") throw new Error("the held turn was queued, not started");
        const turn = submission.completion;
        await waitFor(() => host.held(), "the held turn never reached the model");
        await waitFor(async () => (await caller.inspect(SESSION)).busy, "presence never reported busy");

        let resolved = false;
        const pending = caller
          .subscribe(target, "msg_host_idle", "corr_host_idle", "tell me when idle", 20_000)
          .then((outcome) => {
            resolved = true;
            return outcome;
          });
        await Bun.sleep(400);
        expect(resolved).toBe(false);

        host.release();
        await turn;
        const outcome = await pending;
        expect(outcome.status).toBe("accepted");
        expect(outcome.notice?.message_id).toBe("msg_host_idle");
        expect(outcome.notice?.correlation_id).toBe("corr_host_idle");
        expect(outcome.notice?.from_session).toBe(SESSION);
        expect(outcome.notice!.idle_at_ms).toBeGreaterThan(0);
        // Presence returns to idle after the turn, so the next peer sees it.
        await waitFor(async () => !(await caller.inspect(SESSION)).busy, "presence never returned to idle");
      } finally {
        host.release();
        await caller.close();
        host.restoreFetch();
        await host.app.shutdown().catch(() => undefined);
      }
    },
    90_000,
  );
});
