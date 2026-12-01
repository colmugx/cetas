/**
 * host-acceptance-driver.ts — a real JS M7 host process for cross-host tests.
 *
 * The Go acceptance test spawns this file with Bun, sets `CETAS_HOME` to a
 * directory it shares with the Go host, and drives turns over stdin. This is
 * not a PeerRuntime fixture: it composes the same `CetasApplication` +
 * `MoonbitCetasAgentBridge` pair the terminal entry point uses, so the peer
 * endpoint, model-facing `peer_*` tools, inbound wakeup, and delegated child
 * all go through production wiring. The model itself is the caller's
 * deterministic fake HTTP endpoint, selected through the shared settings file.
 *
 * Commands (one JSON object per stdin line):
 *   {"cmd":"turn","prompt":"..."}
 *   {"cmd":"quit"}
 *
 * Events (one JSON object per stdout line):
 *   {"event":"ready","session":"..."}
 *   {"event":"turn","prompt":"...","transcript":"...","error":null}
 *   {"event":"closed"}
 *   {"event":"error","message":"..."}
 */

import { existsSync } from "node:fs";
import { join } from "node:path";
import * as readline from "node:readline";
import { CetasApplication } from "../application.ts";
import { buildCetasHostConfig } from "../host-config.ts";
import { MoonbitCetasAgentBridge } from "../moonbit-bridge.ts";
import { peerDir } from "./runtime.ts";

const home = process.env.CETAS_HOME ?? "";
const workspace = process.env.CETAS_WORKSPACE ?? "";
const sessionId = process.env.CETAS_SESSION_ID ?? "";
if (home === "" || workspace === "" || sessionId === "") {
  console.error("CETAS_HOME, CETAS_WORKSPACE and CETAS_SESSION_ID are required");
  process.exit(2);
}

// The bridge snapshots these at construction; set them before it exists so a
// host started without them cannot silently compose a different surface.
process.env.CETAS_PEER_ENABLED = "1";
process.env.CETAS_PEER_DELEGATE = "1";
process.env.CETAS_PEER_INBOUND = "accept";

function emit(event: Record<string, unknown>): void {
  console.log(JSON.stringify(event));
}

const trace = process.env.CETAS_HOST_ACCEPTANCE_TRACE === "1";
const config = buildCetasHostConfig({ cwd: workspace, home, maxToolRounds: 8 });
const app = new CetasApplication({
  bridge: new MoonbitCetasAgentBridge(config),
  config,
  callbacks: {
    observerCallback: (json: string) => {
      if (!trace) return;
      try {
        const event = JSON.parse(json) as { type?: string; label?: string };
        const label = event.label ?? event.type ?? "";
        // Wakeup admission is the interesting host fact when a peer turn
        // does not run; full observer traffic would bury it.
        if (label.includes("wakeup") || label.includes("operation")) {
          console.error(`cetas host observer: ${json}`);
        }
      } catch {
        console.error(`cetas host observer: ${json}`);
      }
    },
    renderCallback: () => undefined,
    requestCallback: async () => "",
  },
  initialSessionId: sessionId,
});

/**
 * Run one turn, waiting out an inbound peer wakeup that already owns the
 * session. Only the application's typed busy rejection is retried; any real
 * turn failure propagates to the caller.
 */
async function runTurn(prompt: string): Promise<string> {
  const deadline = Date.now() + 20_000;
  for (;;) {
    try {
      return await app.runTurn(prompt);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const busy = message.includes("already_running") ||
        message.includes("a turn is already running") ||
        message.includes("cannot run a turn while");
      if (!busy || Date.now() >= deadline) throw error;
      await Bun.sleep(25);
    }
  }
}

async function shutdown(): Promise<void> {
  try {
    await app.shutdown();
  } catch (error) {
    console.error(`cetas host shutdown: ${String(error)}`);
  }
  emit({ event: "closed" });
}

const setup = await app.start();
if (setup.state !== "ready") {
  emit({ event: "error", message: `host state ${setup.state}` });
  await shutdown();
  process.exit(3);
}

// The endpoint is published asynchronously after the agent binds its active
// session; announce readiness only once the descriptor is really on disk.
const descriptor = join(peerDir(home), `${sessionId}.json`);
const readyDeadline = Date.now() + 20_000;
while (!existsSync(descriptor)) {
  if (Date.now() >= readyDeadline) {
    emit({ event: "error", message: "peer descriptor never published" });
    await shutdown();
    process.exit(4);
  }
  await Bun.sleep(10);
}
emit({ event: "ready", session: sessionId });

let quit = false;
const rl = readline.createInterface({ input: process.stdin });
rl.on("line", (line: string) => {
  void (async () => {
    if (quit) return;
    let command: { cmd?: string; prompt?: string };
    try {
      command = JSON.parse(line) as { cmd?: string; prompt?: string };
    } catch {
      emit({ event: "error", message: "malformed command" });
      return;
    }
    if (command.cmd === "quit") {
      quit = true;
      rl.close();
      await shutdown();
      process.exit(0);
    }
    if (command.cmd !== "turn") {
      emit({ event: "error", message: `unknown command ${command.cmd ?? ""}` });
      return;
    }
    const prompt = command.prompt ?? "";
    try {
      const transcript = await runTurn(prompt);
      emit({ event: "turn", prompt, transcript, error: null });
    } catch (error) {
      emit({
        event: "turn",
        prompt,
        transcript: "",
        error: error instanceof Error ? error.message : String(error),
      });
    }
  })();
});
rl.on("close", () => {
  if (!quit) void shutdown().then(() => process.exit(0));
});
process.on("SIGTERM", () => {
  quit = true;
  void shutdown().then(() => process.exit(0));
});
