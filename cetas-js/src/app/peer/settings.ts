import { readFileSync } from "node:fs";
import { join } from "node:path";

export type PeerInboundMode = "accept" | "hold" | "refuse";

export function readPeerInbound(home: string, override = process.env.CETAS_PEER_INBOUND): PeerInboundMode {
  if (override?.trim()) return parseInbound(override.trim(), "CETAS_PEER_INBOUND");
  let text: string;
  try {
    text = readFileSync(join(home, ".cetas", "settings.json"), "utf8");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return "accept";
    throw error;
  }
  const root: unknown = JSON.parse(text.replace(/^\uFEFF/, ""));
  if (root === null || typeof root !== "object" || Array.isArray(root)) {
    throw new Error(".cetas/settings.json must be an object");
  }
  if (!("cross_session_inbound" in root)) return "accept";
  return parseInbound(root.cross_session_inbound, "settings.cross_session_inbound");
}

function parseInbound(value: unknown, source: string): PeerInboundMode {
  if (value === "accept" || value === "hold" || value === "refuse") return value;
  throw new Error(`${source} must be accept, hold, or refuse`);
}
