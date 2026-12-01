/**
 * interop-helper.ts — a real JS M7 peer process for cross-language tests.
 *
 * The Go integration test spawns this file with Bun, points it at one peers
 * directory, and then drives both directions over the real Unix transport.
 * It is a test fixture only: the terminal host composes `PeerRuntime` itself.
 */

import * as fs from "node:fs";
import * as path from "node:path";
import * as readline from "node:readline";
import { PeerRuntime, defaultPolicy } from "./runtime.ts";
import type { PeerMessage } from "./protocol.ts";

const dir = process.env.PEER_DIR ?? "";
const session = process.env.PEER_SESSION ?? "";
if (!dir || !session) {
  console.error("PEER_DIR and PEER_SESSION are required");
  process.exit(2);
}

const received: string[] = [];
const runtime = await PeerRuntime.start({
  dir,
  sessionId: session,
  cwd: "/workspace/js-helper",
  model: "test/js-model",
  permissionMode: "workspace_write",
  surface: "cetas-js",
  policy: { ...defaultPolicy(), delegate: true },
  deliver: (message: PeerMessage) => {
    received.push(message.text);
    if (message.kind === "ask") runtime.reply(message.correlation_id!, `js-answer:${message.text}`);
    return true;
  },
  delegate: async (message) => `js-summary:${message.text}`,
});

fs.writeFileSync(path.join(dir, `${session}.ready`), `${JSON.stringify(runtime.descriptor)}\n`, { mode: 0o600 });

const rl = readline.createInterface({ input: process.stdin });
rl.on("line", (line: string) => {
  void (async () => {
    const [command, argument] = line.split(":");
    try {
      if (command === "list") {
        const peers = await runtime.list();
        console.log(`PEERS:${JSON.stringify(peers.map((p) => p.session_id))}`);
      } else if (command === "send" && argument) {
        const target = (await runtime.list()).find((p) => p.session_id === argument);
        if (!target) throw new Error("target not found");
        const ack = await runtime.send(target, `msg_helper_${Date.now()}`, "from-js");
        console.log(`SEND:${ack.status}`);
      } else if (command === "ask" && argument) {
        const target = (await runtime.list()).find((p) => p.session_id === argument);
        if (!target) throw new Error("target not found");
        const reply = await runtime.ask(target, `corr_helper_${Date.now()}`, "from-js-question", 5000);
        console.log(`ASK:${reply.text}`);
      } else if (command === "received") {
        console.log(`RECEIVED:${JSON.stringify(received)}`);
      } else if (command === "quit") {
        await runtime.close();
        process.exit(0);
      }
    } catch (error) {
      console.log(`ERROR:${String(error)}`);
    }
  })();
});
