import { keychainAddonPath } from "./keychain-asset";

interface KeychainAddon {
  available(): boolean;
  request(
    op: string,
    service: string,
    account: string,
    record?: string,
  ): Promise<string | undefined>;
}

/** One `require` of the addon; a failed load stays failed for the process. */
let addon: KeychainAddon | null | undefined;

function loadAddon(): KeychainAddon | null {
  if (addon !== undefined) return addon;
  const path = keychainAddonPath();
  if (path === null) {
    addon = null;
    return addon;
  }
  try {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    const loaded = require(path) as KeychainAddon;
    addon =
      typeof loaded?.request === "function" && typeof loaded?.available === "function"
        ? loaded
        : null;
  } catch {
    // A missing macOS addon is reported as "unavailable", never as a silent
    // fallback to file storage.
    addon = null;
  }
  return addon;
}

/** Whether this host can use the native Keychain backend at all. */
export function keychainAvailable(): boolean {
  const loaded = loadAddon();
  if (loaded === null) return false;
  try {
    return loaded.available();
  } catch {
    return false;
  }
}

/**
 * Map one MoonBit keychain request onto the addon call. Responses keep the
 * credential record in memory only; nothing is logged, and failures carry a
 * kind plus the numeric OSStatus, never the record.
 */
export async function keychainRequest(requestJson: string): Promise<string> {
  const loaded = loadAddon();
  if (loaded === null) {
    return JSON.stringify({ ok: false, kind: "unavailable" });
  }
  let request: { op?: unknown; service?: unknown; account?: unknown; record?: unknown };
  try {
    request = JSON.parse(requestJson) as typeof request;
  } catch {
    return JSON.stringify({ ok: false, kind: "invalid_argument" });
  }
  const op = request.op;
  const service = request.service;
  const account = request.account;
  const record = request.record;
  if (
    (op !== "read" && op !== "write" && op !== "delete") ||
    typeof service !== "string" ||
    typeof account !== "string" ||
    (record !== undefined && typeof record !== "string")
  ) {
    return JSON.stringify({ ok: false, kind: "invalid_argument" });
  }
  if (op === "write" && typeof record !== "string") {
    return JSON.stringify({ ok: false, kind: "invalid_argument" });
  }
  try {
    const result = await loaded.request(
      op,
      service,
      account,
      record as string | undefined,
    );
    return JSON.stringify({
      ok: true,
      record: typeof result === "string" ? result : null,
    });
  } catch (error: unknown) {
    const message = error instanceof Error ? error.message : "";
    const status = /keychain status (-?\d+)/.exec(message);
    return JSON.stringify({
      ok: false,
      kind: "keychain_failure",
      ...(status ? { status: Number(status[1]) } : {}),
    });
  }
}
