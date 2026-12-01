import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "bun:test";
import { readPeerInbound } from "./settings.ts";

test("peer inbound policy reads the local settings and validates overrides", () => {
  const home = mkdtempSync(join(tmpdir(), "cetas-peer-policy-"));
  try {
    expect(readPeerInbound(home, "")).toBe("accept");
    mkdirSync(join(home, ".cetas"));
    const file = join(home, ".cetas", "settings.json");
    writeFileSync(file, '\uFEFF{"cross_session_inbound":"hold"}');
    expect(readPeerInbound(home, "")).toBe("hold");
    expect(readPeerInbound(home, " refuse ")).toBe("refuse");
    expect(() => readPeerInbound(home, "unknown")).toThrow("CETAS_PEER_INBOUND");
    writeFileSync(file, '{"cross_session_inbound":null}');
    expect(() => readPeerInbound(home, "")).toThrow("settings.cross_session_inbound");
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});
