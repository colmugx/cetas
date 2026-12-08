import * as moonbit from "mbt:colmugx/cetas-js/lib";
import { join } from "node:path";
import { scanAndLoadPiPackages, type PiPackagesSummary } from "./pi-packages.ts";
import { decodeAgentRunTurnResult, AgentBusyError } from "./agent-busy.ts";
import { answerResponseJson, type QuestionAnswerResponse } from "../controllers/question-answer.ts";
import { peerEnvelope, peerReplyEnvelope } from "./peer/protocol.ts";
import { readPeerInbound } from "./peer/settings.ts";
import { keychainAvailable, keychainRequest } from "./keychain-native.ts";
import {
  PeerRuntime,
  defaultPolicy,
  jsPeerDelegateEnabled,
  newId,
  peerDir,
  type DelegateBudget,
  type HeldMail,
} from "./peer/runtime.ts";
import type { AgentRunTurnResultWire } from "./agent-busy.ts";
import type {
  AgentCallbacks,
  CetasAgentBridge,
  CetasHostConfig,
  CancellationToken,
  CommandDescriptor,
  ImageAttachment,
  ProviderAuthCapability,
  ProviderSetupSnapshot,
} from "./types.ts";

const rateLimitExports = moonbit as unknown as {
  cetas_js_cancel_pending_ratelimit(agent: moonbit.CetasJsAgent): void;
};

/** Non-blocking ask exports (see lib/question_bridge.mbt). */
const questionExports = moonbit as unknown as {
  cetas_js_answer_question(
    agent: moonbit.CetasJsAgent,
    questionId: string,
    responseJson: string,
  ): string;
};

/** Native Keychain bridge (see lib/credential_backend.mbt). */
const keychainExports = moonbit as unknown as {
  cetas_js_runtime_set_keychain(
    runtime: moonbit.CetasJsRuntime,
    available: () => boolean,
    request: (requestJson: string) => Promise<string>,
  ): void;
};

/** M7 peer surface (see lib/peer_host.mbt). */
const peerExports = moonbit as unknown as {
  cetas_js_set_peer_callbacks(callbacks: { request(json: string): Promise<string> }): void;
  cetas_js_peer_deliver(agent: moonbit.CetasJsAgent, session: string, tag: string, envelope: string): boolean;
  cetas_js_peer_delegate(agent: moonbit.CetasJsAgent, task: string, timeoutMs: number): Promise<string>;
};

/** Eager session-model restore export (see lib/session_model_restore.mbt). */
const sessionModelRestoreExports = moonbit as unknown as {
  cetas_js_restore_session_model(
    agent: moonbit.CetasJsAgent,
    sessionId: string,
  ): Promise<string>;
};

/**
 * Typed outcome of the Agent-level server compaction. `ok:false` carries a
 * machine-readable `errorKind` (`cancelled` | `auto_compact_failed` |
 * `error`) from the MoonBit envelope — never matched against detail text.
 */
export interface CompactSessionOutcome {
  ok: boolean;
  finalSessionId?: string;
  mode?: string;
  messagesAfter?: number;
  errorKind?: "cancelled" | "auto_compact_failed" | "error";
  detail?: string;
}

/**
 * Adapter for the generated MoonBit boundary. Provider settings and
 * credentials remain behind the MoonBit/provider extension seam; this TS
 * layer only carries capability snapshots and command JSON.
 */
export class MoonbitCetasAgentBridge implements CetasAgentBridge {
  private readonly configValue: moonbit.CetasJsConfig;
  private readonly runtimeValue: moonbit.CetasJsRuntime;
  private readonly loadedPiEntries = new Set<string>();
  private toolCatalogValue: Readonly<Record<string, string>> = {};
  private piPackagesValue: PiPackagesSummary | undefined;
  private agentValue?: moonbit.CetasJsAgent;
  private peerRuntime?: PeerRuntime;
  private peerSession?: string;
  private peerStarting?: Promise<void>;
  private peerCwd = process.cwd();
  private readonly peerHome: string;
  private peerPermission = "workspace_write";
  private observerCallbackFn?: AgentCallbacks["observerCallback"];
  private remoteTurnActive = false;
  private remoteStreamedThisTurn = false;
  private localStreamText = "";

  constructor(config: CetasHostConfig) {
    this.peerHome = process.env.CETAS_HOME?.trim() || config.home;
    this.configValue = new moonbit.CetasJsConfig(
      config.cwd,
      config.maxToolRounds,
      config.home,
      // Product default posture: yolo. A typo in an explicit value still
      // falls back to workspace_write on the MoonBit side (never widens).
      config.permissionMode ?? "yolo",
      // Empty string is the bridge's "not chosen" convention; the MoonBit
      // constructor then resolves the per-project session bucket.
      config.sessionsDir ?? "",
      // Same empty-string convention for the /help host note.
      config.hostHelpNote ?? "",
      // Same empty-string convention for the version/distribution line.
      config.versionNote ?? "",
    );
    this.runtimeValue = new moonbit.CetasJsRuntime(this.configValue);
    // Installed before any composition: the store factory asks this
    // capability whenever the configured backend is `keychain`.
    keychainExports.cetas_js_runtime_set_keychain(
      this.runtimeValue,
      keychainAvailable,
      keychainRequest,
    );
  }

  /**
   * Tool name → owning extension id, snapshotted at agent creation. Empty
   * until `createAgent` resolves; parsing failures degrade to `{}`.
   */
  get toolLabels(): Readonly<Record<string, string>> {
    return this.toolCatalogValue;
  }

  async describeSetup(_config: CetasHostConfig): Promise<ProviderSetupSnapshot> {
    const raw = await moonbit.cetas_js_runtime_describe_setup(this.runtimeValue);
    return parseProviderSetup(raw);
  }

  async refreshModelCatalogs(
    _config: CetasHostConfig,
    providers?: readonly string[],
  ): Promise<ProviderSetupSnapshot> {
    const providerIdsJson = providers === undefined ? "" : JSON.stringify([...providers]);
    const raw = await moonbit.cetas_js_runtime_refresh_model_catalogs(this.runtimeValue, providerIdsJson);
    return parseProviderSetup(raw);
  }

  /**
   * Live `/models` catalog refresh (compose-first startup). Unlike
   * `refreshModelCatalogs` this never evicts a provider; the MoonBit side
   * updates its process/disk caches and hot-swaps the composed agent's
   * router before resolving the summary JSON
   * `{"results":[{"provider","status","slots"?,"reason"?}]}`. An empty
   * selector refreshes all refreshable providers. Aborting `signal`
   * cancels the refresh coroutine — the only rejection path.
   */
  refreshModelListsLive(
    _config: CetasHostConfig,
    providerIdsJson: string,
    signal?: AbortSignal,
  ): Promise<string> {
    // The MoonBit export takes the signal positionally; a fresh never-aborted
    // controller keeps signal-less callers (tests, smoke) on the same path.
    return moonbit.cetas_js_runtime_refresh_model_lists_live(
      this.runtimeValue,
      providerIdsJson,
      signal ?? new AbortController().signal,
    );
  }

  /**
   * Scan `<home>/.cetas/pi-packages` and load each pi extension entry into
   * this runtime. Per-package failures are collected by the loader; this
   * never throws. The last summary is exposed as `piPackages` for the host
   * to render as a notice — stdout belongs to the TUI.
   */
  async loadPiPackages(home: string): Promise<PiPackagesSummary> {
    const summary = await scanAndLoadPiPackages(
      join(home, ".cetas", "pi-packages"),
      async (entryFileUrl) => {
        const raw = await moonbit.cetas_js_pi_load_package(this.runtimeValue, entryFileUrl);
        const value: unknown = JSON.parse(raw);
        if (!isRecord(value) || value.ok !== true) {
          const message = isRecord(value) && typeof value.error === "string"
            ? value.error
            : "pi package load failed";
          throw new Error(message);
        }
      },
      this.loadedPiEntries,
    );
    this.piPackagesValue = summary;
    return summary;
  }

  get piPackages(): PiPackagesSummary | undefined {
    return this.piPackagesValue;
  }

  async createAgent(
    config: CetasHostConfig,
    callbacks: AgentCallbacks,
    cancellation?: CancellationToken,
  ): Promise<unknown> {
    // Pi tools must exist before composition so the agent's catalog sees them.
    await this.loadPiPackages(config.home);
    this.peerCwd = config.cwd;
    this.peerPermission = config.permissionMode ?? "workspace_write";
    this.observerCallbackFn = callbacks.observerCallback;
    peerExports.cetas_js_set_peer_callbacks({
      request: (json: string) => this.handlePeerRequest(json),
    });
    const agent = await moonbit.cetas_js_runtime_create_agent(
      this.runtimeValue,
      (eventJson: string) => {
        // Presence first: a peer's one-shot idle subscription resolves against
        // this host's own turn boundaries, never against a guess.
        this.notePeerActivity(eventJson);
        callbacks.observerCallback(eventJson);
      },
      callbacks.renderCallback,
      callbacks.requestCallback,
      () => cancellation?.isCancelled() ?? false,
    );
    this.agentValue = agent as moonbit.CetasJsAgent;
    this.toolCatalogValue = snapshotToolCatalog(agent);
    return agent;
  }

  connectMagpie(url: string, credential: string): Promise<string> {
    return moonbit.cetas_js_runtime_connect_magpie(this.runtimeValue, url, credential);
  }

  commitMagpieCredential(credential: string): Promise<void> {
    return moonbit.cetas_js_runtime_commit_magpie_credential(this.runtimeValue, credential);
  }

  finishMagpieCredential(rollback: boolean): Promise<void> {
    return moonbit.cetas_js_runtime_finish_magpie_credential(this.runtimeValue, rollback);
  }

  login(
    _config: CetasHostConfig,
    provider: string,
    callbacks: AgentCallbacks,
    cancellation?: CancellationToken,
    method?: string,
  ): Promise<string> {
    return moonbit.cetas_js_runtime_login_provider(
      this.runtimeValue,
      provider,
      callbacks.observerCallback,
      callbacks.requestCallback,
      () => cancellation?.isCancelled() ?? false,
      method ?? "",
    );
  }

  /**
   * `/credentials`: the MoonBit command owns select/confirm and the setting
   * write; this bridge supplies the idle admission check the terminal needs
   * before a backend switch may be committed. Returns the command outcome
   * JSON unchanged.
   */
  invokeCredentials(
    argsJson: string,
    callbacks: AgentCallbacks,
    beforeSave: () => Promise<string>,
  ): Promise<string> {
    const credentialExports = moonbit as unknown as {
      cetas_js_runtime_invoke_credentials(
        runtime: moonbit.CetasJsRuntime,
        argsJson: string,
        renderCallback: (eventJson: string) => void,
        requestCallback: (eventJson: string) => Promise<string>,
        beforeSave: (unused: string) => Promise<string>,
      ): Promise<string>;
    };
    return credentialExports.cetas_js_runtime_invoke_credentials(
      this.runtimeValue,
      argsJson,
      callbacks.renderCallback,
      callbacks.requestCallback,
      () => beforeSave(),
    );
  }

  runTurn(
    agent: unknown,
    prompt: string,
    sessionId: string,
    signal?: AbortSignal,
    images?: readonly ImageAttachment[],
  ): Promise<string> {
    // Structured Busy boundary: the host-facing shape stays Promise<string>,
    // but the wire is the dedicated `cetas_js_run_turn_result` envelope —
    // `kind` discriminates structurally, so a legitimate assistant JSON
    // transcript can never be misread as a lost core admission. A Busy
    // envelope surfaces as the typed AgentBusyError rejection that keeps the
    // incumbent operation identity; every non-Busy error still rejects.
    return this.runTurnResult(agent, prompt, sessionId, signal, images).then(
      (result) => {
        if (result.kind === "busy") {
          throw new AgentBusyError(result.operation_id, result.session);
        }
        return result.transcript;
      },
    );
  }

  /**
   * Dedicated run-turn boundary: resolves the structurally discriminated
   * envelope instead of mixing raw transcript bytes with a Busy marker. The
   * envelope is decoded exactly once here; callers never re-parse the
   * transcript body.
   */
  runTurnResult(
    agent: unknown,
    prompt: string,
    sessionId: string,
    signal?: AbortSignal,
    images?: readonly ImageAttachment[],
  ): Promise<AgentRunTurnResultWire> {
    if (prompt.length > 0) {
      this.peerRuntime?.broadcastSessionEvent({
        type: "turn.accepted",
        session_id: sessionId,
        prompt,
        remote: true,
      });
    }
    // The MoonBit export takes the signal positionally; a fresh never-aborted
    // controller keeps signal-less callers (tests, smoke) on the same path.
    return moonbit
      .cetas_js_run_turn_result(
        agent as moonbit.CetasJsAgent,
        prompt,
        imagesJsonFor(images),
        sessionId,
        signal ?? new AbortController().signal,
      )
      .then(decodeAgentRunTurnResult);
  }

  cancelPendingRateLimit(agent: unknown): void {
    rateLimitExports.cetas_js_cancel_pending_ratelimit(agent as moonbit.CetasJsAgent);
  }

  /**
   * Report this session's activity to the peer runtime at every turn boundary.
   *
   * The published `busy` field and any waiting idle subscription both read this
   * same report, so an M7 notice can only ever say what this host actually
   * observed. Events that are not turn boundaries are ignored, and a malformed
   * event costs one presence update, never the observer callback.
   */
  private notePeerActivity(eventJson: string): void {
    const runtime = this.peerRuntime;
    if (!runtime) return;
    let parsed: Record<string, unknown>;
    try {
      const value: unknown = JSON.parse(eventJson);
      if (!isRecord(value)) return;
      parsed = value;
    } catch {
      return;
    }
    const type = parsed.type;
    if (type === "turn_started") {
      void runtime.setBusy(true).catch(() => undefined);
    } else if (type === "turn_completed" || type === "turn_failed" || type === "turn_cancelled") {
      void runtime.setBusy(false).catch(() => undefined);
    }
    if (this.remoteTurnActive) return;
    const sid = runtime.descriptor.session_id;
    switch (type) {
      case "turn_started":
        this.localStreamText = "";
        runtime.broadcastSessionEvent({ type: "turn.started", session_id: sid, remote: true });
        break;
      case "stream_chunk": {
        const raw = typeof parsed.raw === "string" ? parsed.raw : "";
        if (parsed.kind === "reasoning") {
          runtime.broadcastSessionEvent({
            type: "assistant.reasoning_delta",
            session_id: sid,
            delta: raw,
            remote: true,
          });
        } else {
          this.localStreamText += raw;
          runtime.broadcastSessionEvent({
            type: "assistant.text_delta",
            session_id: sid,
            delta: raw,
            remote: true,
          });
        }
        break;
      }
      case "tool_args_delta":
        runtime.broadcastSessionEvent({
          type: "tool.args_delta",
          session_id: sid,
          index: typeof parsed.index === "number" ? parsed.index : 0,
          ...(typeof parsed.id === "string" ? { id: parsed.id } : {}),
          ...(typeof parsed.name === "string" ? { name: parsed.name } : {}),
          ...(typeof parsed.delta === "string" ? { delta: parsed.delta } : {}),
          remote: true,
        });
        break;
      case "tool_call_started":
        runtime.broadcastSessionEvent({
          type: "tool.started",
          session_id: sid,
          tool_call_id: typeof parsed.tool_call_id === "string" ? parsed.tool_call_id : "",
          tool_name: typeof parsed.tool_name === "string" ? parsed.tool_name : "",
          arguments: parsed.args ?? {},
          phase: "pending",
          remote: true,
        });
        break;
      case "tool_call_completed": {
        const isErr = parsed.is_error === true;
        runtime.broadcastSessionEvent({
          type: "tool.completed",
          session_id: sid,
          tool_call_id: typeof parsed.tool_call_id === "string" ? parsed.tool_call_id : "",
          tool_name: typeof parsed.tool_name === "string" ? parsed.tool_name : "",
          result: typeof parsed.result === "string" ? parsed.result : "",
          is_error: isErr,
          phase: isErr ? "failed" : "completed",
          ...(isRecord(parsed.structured) ? { structured: parsed.structured } : {}),
          remote: true,
        });
        break;
      }
      case "message_end": {
        if (this.localStreamText.length === 0 && isRecord(parsed.message) && Array.isArray(parsed.message.content)) {
          const texts: string[] = [];
          for (const block of parsed.message.content) {
            if (isRecord(block) && block.type === "text" && typeof block.text === "string") {
              texts.push(block.text);
            }
          }
          if (texts.length > 0) this.localStreamText = texts.join("\n\n");
        }
        break;
      }
      case "turn_completed": {
        const finalText = this.localStreamText;
        this.localStreamText = "";
        runtime.broadcastSessionEvent({
          type: "turn.completed",
          session_id: sid,
          text: finalText,
          remote: true,
        });
        break;
      }
      case "turn_failed":
        this.localStreamText = "";
        runtime.broadcastSessionEvent({
          type: "turn.failed",
          session_id: sid,
          message: typeof parsed.error_message === "string" ? parsed.error_message : "turn failed",
          remote: true,
        });
        break;
      case "turn_cancelled":
        this.localStreamText = "";
        runtime.broadcastSessionEvent({
          type: "turn.cancelled",
          session_id: sid,
          remote: true,
        });
        break;
      default:
        break;
    }
  }

  private handleRemoteSessionEvent(event: Record<string, unknown>): void {
    const type = typeof event.type === "string" ? event.type : "";
    switch (type) {
      case "turn.accepted": {
        const prompt = typeof event.prompt === "string" ? event.prompt : "";
        if (prompt.length > 0) {
          this.emitRemoteObserverEvent({
            type: "custom",
            source: "cetas.peer",
            label: "remote_user_prompt",
            data: { prompt },
            remote: true,
          });
        }
        break;
      }
      case "turn.started":
        this.remoteStreamedThisTurn = false;
        this.emitRemoteObserverEvent({ type: "turn_started", remote: true });
        break;
      case "assistant.text_delta": {
        const delta = typeof event.delta === "string" ? event.delta : "";
        if (delta.length > 0) {
          this.remoteStreamedThisTurn = true;
          this.emitRemoteObserverEvent({
            type: "stream_chunk",
            kind: "text",
            raw: delta,
            remote: true,
          });
        }
        break;
      }
      case "assistant.reasoning_delta": {
        const delta = typeof event.delta === "string" ? event.delta : "";
        if (delta.length > 0) {
          this.remoteStreamedThisTurn = true;
          this.emitRemoteObserverEvent({
            type: "stream_chunk",
            kind: "reasoning",
            raw: delta,
            remote: true,
          });
        }
        break;
      }
      case "tool.args_delta":
        this.emitRemoteObserverEvent({
          type: "tool_args_delta",
          index: typeof event.index === "number" ? event.index : 0,
          ...(typeof event.id === "string" ? { id: event.id } : {}),
          ...(typeof event.name === "string" ? { name: event.name } : {}),
          ...(typeof event.delta === "string" ? { delta: event.delta } : {}),
          remote: true,
        });
        break;
      case "tool.started":
        this.emitRemoteObserverEvent({
          type: "tool_call_started",
          tool_call_id: typeof event.tool_call_id === "string" ? event.tool_call_id : "",
          tool_name: typeof event.tool_name === "string" ? event.tool_name : "",
          args: event.arguments ?? event.args ?? {},
          remote: true,
        });
        break;
      case "tool.completed":
        this.emitRemoteObserverEvent({
          type: "tool_call_completed",
          tool_call_id: typeof event.tool_call_id === "string" ? event.tool_call_id : "",
          result: typeof event.result === "string" ? event.result : "",
          is_error: event.is_error === true || event.phase === "failed",
          ...(isRecord(event.structured) ? { structured: event.structured } : {}),
          remote: true,
        });
        break;
      case "turn.completed": {
        const text = typeof event.text === "string" ? event.text : "";
        if (!this.remoteStreamedThisTurn && text.length > 0) {
          this.emitRemoteObserverEvent({
            type: "message_end",
            message: {
              role: "assistant",
              content: [{ type: "text", text }],
            },
            remote: true,
          });
        }
        this.remoteStreamedThisTurn = false;
        this.emitRemoteObserverEvent({ type: "turn_completed", remote: true });
        break;
      }
      case "turn.failed":
        this.remoteStreamedThisTurn = false;
        this.emitRemoteObserverEvent({
          type: "turn_failed",
          error_message: typeof event.message === "string" ? event.message : "remote turn failed",
          error_kind: "remote_turn_failed",
          remote: true,
        });
        break;
      case "turn.cancelled":
      case "turn.abort_result":
        this.remoteStreamedThisTurn = false;
        this.emitRemoteObserverEvent({ type: "turn_cancelled", remote: true });
        break;
      default:
        break;
    }
  }

  private emitRemoteObserverEvent(payload: Record<string, unknown>): void {
    const cb = this.observerCallbackFn;
    if (!cb) return;
    const prev = this.remoteTurnActive;
    this.remoteTurnActive = true;
    try {
      cb(JSON.stringify(payload));
    } finally {
      this.remoteTurnActive = prev;
    }
  }

  /**
   * Bind the core Wakeup admission window (the host's active session).
   * Synchronous: `undefined` clears, and an empty string never crosses the
   * FFI — the MoonBit export follows the bridge's empty-string convention.
   */
  private ensurePeer(sessionId: string): void {
    if (sessionId === "" || !this.agentValue) return;
    if (this.peerSession === sessionId) return;
    const previous = this.peerRuntime;
    this.peerRuntime = undefined;
    this.peerSession = sessionId;
    const agent = this.agentValue;
    const delegate = jsPeerDelegateEnabled();
    const start = async (): Promise<void> => {
      if (previous) await previous.close();
      try {
        const runtime = await PeerRuntime.startShared({
          dir: peerDir(this.peerHome),
          sessionId,
          cwd: this.peerCwd,
          model: "",
          permissionMode: this.peerPermission,
          surface: "cetas-js",
          policy: { ...defaultPolicy(), inbound: readPeerInbound(this.peerHome), delegate },
          deliver: (message, envelope) => {
            const tag = `peer-${message.correlation_id || message.message_id}`;
            return peerExports.cetas_js_peer_deliver(agent, sessionId, tag, envelope);
          },
          delegate: delegate
            ? (message, budget) => this.runPeerDelegate(agent, peerEnvelope(message, message.from_name), budget)
            : undefined,
          onSessionEvent: (event) => this.handleRemoteSessionEvent(event),
        });
        // A session switch that landed while this endpoint was binding owns
        // the identity; never install a stale runtime.
        if (this.peerSession !== sessionId) {
          await runtime.close();
          return;
        }
        this.peerRuntime = runtime;
      } catch (error) {
        // A peer endpoint failure must not break the terminal session.
        if (this.peerSession === sessionId) this.peerRuntime = undefined;
        console.error(`cetas peer: ${String(error)}`);
      }
    };
    this.peerStarting = (this.peerStarting ?? Promise.resolve()).then(start, start);
  }

  /**
   * Run one inbound delegated task through the composed read-only child
   * composer. The MoonBit envelope carries either the bounded summary or an
   * explicit error; neither case touches the parent session's transcript.
   */
  private async runPeerDelegate(
    agent: moonbit.CetasJsAgent,
    task: string,
    budget: DelegateBudget,
  ): Promise<string> {
    const raw = await peerExports.cetas_js_peer_delegate(agent, task, budget.timeoutMs);
    let value: unknown;
    try {
      value = JSON.parse(raw);
    } catch {
      throw new Error("peer delegate returned non-JSON");
    }
    if (!isRecord(value)) throw new Error("peer delegate returned a non-object result");
    if (value.ok !== true) {
      throw new Error(
        typeof value.error === "string" && value.error !== ""
          ? value.error
          : "peer delegation failed",
      );
    }
    return typeof value.text === "string" ? value.text : "";
  }

  private async handlePeerRequest(json: string): Promise<string> {
    const fail = (content: string): string => JSON.stringify({ ok: false, content });
    if (this.peerStarting) await this.peerStarting;
    const runtime = this.peerRuntime;
    if (!runtime) return fail("peer transport is not enabled for this session");
    let request: {
      op?: string;
      session_id?: string;
      text?: string;
      task?: string;
      timeout_ms?: number;
      correlation_id?: string;
      notify_when_idle?: boolean;
    };
    try {
      request = JSON.parse(json);
    } catch {
      return fail("peer request is malformed");
    }
    try {
      switch (request.op) {
        case "list": {
          const peers = await runtime.list();
          const lines = peers.map((p) => `${p.session_id} (${p.name}, ${p.surface})${p.busy ? " [busy]" : ""}`);
          return JSON.stringify({
            ok: true,
            content: lines.length > 0 ? lines.join("\n") : "no other live Cetas sessions",
            details: {
              self: runtime.descriptor.session_id,
              peers: peers.map((p) => ({
                session_id: p.session_id, name: p.name, surface: p.surface,
                cwd: p.cwd, model: p.model, busy: p.busy, capabilities: p.capabilities,
              })),
            },
          });
        }
        case "inspect": {
          const peer = await runtime.inspect(request.session_id ?? "");
          return JSON.stringify({ ok: true, content: JSON.stringify(peer), details: { peer } });
        }
        case "send": {
          const peer = await runtime.inspect(request.session_id ?? "");
          // A subscription is only meaningful for a target that honours it, so
          // a host without the capability gets plain mail and no false promise.
          if (request.notify_when_idle === true && peer.capabilities.includes("notify_when_idle")) {
            const outcome = await runtime.subscribe(
              peer,
              newId("msg"),
              newId("corr"),
              request.text ?? "",
              request.timeout_ms && request.timeout_ms > 0 ? request.timeout_ms : 120_000,
            );
            const ok = outcome.status === "accepted";
            const details: Record<string, unknown> = { status: outcome.status, notified: outcome.notice !== undefined };
            let content = `${outcome.status}: ${outcome.detail || "message admitted"}`;
            if (outcome.notice) {
              details.correlation_id = outcome.notice.correlation_id;
              details.idle_at_ms = outcome.notice.idle_at_ms;
              content += `; the target reported idle at ${outcome.notice.idle_at_ms}`;
            } else if (ok) {
              content += "; no idle notice arrived before the deadline";
            }
            return JSON.stringify({ ok, content, details });
          }
          const ack = await runtime.send(peer, newId("msg"), request.text ?? "");
          const ok = ack.status === "accepted" || ack.status === "held";
          return JSON.stringify({ ok, content: `${ack.status}: ${ack.detail}`, details: { status: ack.status } });
        }
        case "ask": {
          const peer = await runtime.inspect(request.session_id ?? "");
          const reply = await runtime.ask(peer, newId("corr"), request.text ?? "", request.timeout_ms ?? 120000);
          return JSON.stringify({ ok: reply.ok, content: peerReplyEnvelope(reply, peer.surface), details: { correlation_id: reply.correlation_id, code: reply.code } });
        }
        case "delegate": {
          const peer = await runtime.inspect(request.session_id ?? "");
          const reply = await runtime.delegate(
            peer,
            newId("corr"),
            request.task ?? request.text ?? "",
            request.timeout_ms ?? 120000,
          );
          return JSON.stringify({
            ok: reply.ok,
            content: peerReplyEnvelope(reply, peer.surface),
            details: { correlation_id: reply.correlation_id, code: reply.code },
          });
        }
        case "reply": {
          const correlation = request.correlation_id ?? "";
          if (!runtime.reply(correlation, request.text ?? "")) {
            return fail(`no pending inbound correlation ${correlation}`);
          }
          return JSON.stringify({ ok: true, content: "reply delivered" });
        }
        default:
          return fail(`unknown peer operation: ${request.op ?? ""}`);
      }
    } catch (error) {
      return fail(String(error));
    }
  }

  setActiveSession(agent: unknown, sessionId?: string): void {
    moonbit.cetas_js_set_active_session(agent as moonbit.CetasJsAgent, sessionId ?? "");
    this.ensurePeer(sessionId ?? "");
  }

  /**
   * Eagerly apply the session's recorded model selection at a user-intent
   * session switch. The MoonBit export never rejects; `applied:false` covers
   * both "nothing recorded" and "already attempted for this session".
   */
  async restoreSessionModel(
    agent: unknown,
    sessionId: string,
  ): Promise<{ applied: boolean; already_restored: boolean }> {
    const raw = await sessionModelRestoreExports.cetas_js_restore_session_model(
      agent as moonbit.CetasJsAgent,
      sessionId,
    );
    const value: unknown = JSON.parse(raw);
    if (!isRecord(value)) throw new Error("session model restore response must be an object");
    return {
      applied: value.applied === true,
      already_restored: value.already_restored === true,
    };
  }

  /** Interrupted-turn recovery through the Agent's resume_turn entry. */
  resumeTurn(
    agent: unknown,
    sessionId: string,
    signal?: AbortSignal,
  ): Promise<string> {
    return moonbit.cetas_js_resume_turn(
      agent as moonbit.CetasJsAgent,
      sessionId,
      signal ?? new AbortController().signal,
    );
  }

  activeModelSupportsImages(agent: unknown): boolean {
    return moonbit.cetas_js_active_model_supports_images(agent as moonbit.CetasJsAgent) === "true";
  }

  abortTurn(agent: unknown): string {
    return moonbit.cetas_js_abort_turn(agent as moonbit.CetasJsAgent);
  }

  /**
   * Agent-level server compaction on the long-lived handle (same Agent, no
   * recomposition). The MoonBit export never rejects; failures arrive as the
   * typed envelope, cancellations included.
   */
  async compactSession(
    agent: unknown,
    sessionId: string,
    signal?: AbortSignal,
  ): Promise<CompactSessionOutcome> {
    const raw = await moonbit.cetas_js_compact_session(
      agent as moonbit.CetasJsAgent,
      sessionId,
      signal ?? new AbortController().signal,
    );
    const value: unknown = JSON.parse(raw);
    if (!isRecord(value)) throw new Error("compact response must be an object");
    if (value.ok === true) {
      return {
        ok: true,
        finalSessionId: requireString(value.final_session_id, "compact.final_session_id"),
        mode: requireString(value.mode, "compact.mode"),
        messagesAfter: requireNumber(value.messages_after, "compact.messages_after"),
      };
    }
    const kind = value.error_kind;
    if (kind !== "cancelled" && kind !== "auto_compact_failed" && kind !== "error") {
      throw new Error("compact response.error_kind is unsupported");
    }
    return {
      ok: false,
      errorKind: kind,
      detail: requireString(value.detail, "compact.detail"),
    };
  }

  enqueueFollowUp(
    agent: unknown,
    prompt: string,
    images?: readonly ImageAttachment[],
  ): string {
    return moonbit.cetas_js_enqueue_follow_up(agent as moonbit.CetasJsAgent, prompt, imagesJsonFor(images));
  }

  answerQuestion(
    agent: unknown,
    questionId: string,
    response: QuestionAnswerResponse,
  ): boolean {
    // Resolve only. The accepted answer rides the extension's next
    // `before_model` envelope; the caller separately submits the human's
    // echo as ordinary input so a turn (or a queued follow-up) carries it.
    const raw = questionExports.cetas_js_answer_question(
      agent as moonbit.CetasJsAgent,
      questionId,
      answerResponseJson(response),
    );
    const verdict = JSON.parse(raw) as { ok?: unknown };
    return verdict.ok === true;
  }

  async shutdown(agent: unknown): Promise<void> {
    this.peerSession = undefined;
    if (this.peerStarting) await this.peerStarting;
    const runtime = this.peerRuntime;
    this.peerRuntime = undefined;
    if (runtime) await runtime.close();
    return moonbit.cetas_js_shutdown(agent as moonbit.CetasJsAgent);
  }

  listCommands(agent: unknown): readonly CommandDescriptor[] {
    return parseCommandList(moonbit.cetas_js_list_commands(agent as moonbit.CetasJsAgent));
  }

  /**
   * Held peer mail awaiting an explicit local release.
   *
   * Human-facing only. Deliberately *not* an operation of `handlePeerRequest`:
   * that method is the model's `peer_*` tool channel, and a model must never be
   * able to release (or even list) its own inbound mail.
   */
  async peerHeldMail(): Promise<readonly HeldMail[]> {
    if (this.peerStarting) await this.peerStarting;
    return this.peerRuntime?.heldMail() ?? [];
  }

  /** Explicit local release of one held message. Human-only entry point. */
  async releasePeerHeld(messageId: string): Promise<boolean> {
    if (this.peerStarting) await this.peerStarting;
    return this.peerRuntime?.releaseHeld(messageId) ?? false;
  }

  /** Explicit local discard of one held message. Human-only entry point. */
  async discardPeerHeld(messageId: string): Promise<boolean> {
    if (this.peerStarting) await this.peerStarting;
    return this.peerRuntime?.discardHeld(messageId) ?? false;
  }

  invokeCommand(agent: unknown, id: string, argsJson: string): Promise<string> {
    return moonbit.cetas_js_invoke_command(agent as moonbit.CetasJsAgent, id, argsJson);
  }

  async rewind(agent: unknown, sessionId: string, fromIndex: number): Promise<void> {
    // The MoonBit export encodes storage failures in its JSON envelope
    // instead of rejecting; surface them as rejections so callers get the
    // runTurn-style error path.
    const raw = await moonbit.cetas_js_rewind(agent as moonbit.CetasJsAgent, sessionId, fromIndex);
    const value: unknown = JSON.parse(raw);
    if (!isRecord(value)) throw new Error("rewind response must be an object");
    if (value.ok !== true) {
      const message = typeof value.error === "string" ? value.error : "rewind failed";
      throw new Error(message);
    }
  }

  listWorkspaceFiles(_config: CetasHostConfig): Promise<readonly string[]> {
    // The declaration generator treats MoonBit FixedArray as opaque.
    return moonbit.cetas_js_list_workspace_files(this.configValue) as Promise<readonly string[]>;
  }

  sessionTitles(sessionsDir: string): Promise<string> {
    return moonbit.cetas_js_session_titles(sessionsDir);
  }

  sessionCatalog(home: string): Promise<string> {
    return moonbit.cetas_js_session_catalog(home);
  }
}

/**
 * Resolved per-project sessions directory for a host config. The bucket
 * formula lives in posoco-ext-fs-session; TypeScript only asks for the
 * resolved path (never re-derives it). Mirrors the MoonBit config
 * constructor: an explicit `sessionsDir` wins, otherwise the per-project
 * bucket is resolved here.
 */
export function resolvedSessionsDir(config: CetasHostConfig): string {
  return config.sessionsDir ??
    moonbit.cetas_js_sessions_dir(config.home, config.cwd);
}

function imagesJsonFor(images?: readonly ImageAttachment[]): string {
  return images === undefined || images.length === 0
    ? "[]"
    : JSON.stringify(images);
}

// Intentionally lenient unlike the strict parsers below: the catalog only
// feeds display titles, so any failure degrades to an empty mapping instead
// of failing agent creation.
function snapshotToolCatalog(agent: moonbit.CetasJsAgent): Record<string, string> {
  try {
    const value: unknown = JSON.parse(moonbit.cetas_js_tool_catalog(agent));
    if (!isRecord(value)) return {};
    const catalog: Record<string, string> = {};
    for (const [name, extId] of Object.entries(value)) {
      if (typeof extId === "string") catalog[name] = extId;
    }
    return catalog;
  } catch {
    return {};
  }
}

function parseProviderSetup(raw: string): ProviderSetupSnapshot {
  const value: unknown = JSON.parse(raw);
  if (!isRecord(value)) throw new Error("provider setup response must be an object");
  const providersRaw = value.providers;
  const oauthRaw = value.oauthProviders;
  if (!Array.isArray(providersRaw)) {
    throw new Error("provider setup response must contain a providers array");
  }
  if (oauthRaw !== undefined && !Array.isArray(oauthRaw)) {
    throw new Error("provider setup response.oauthProviders must be an array");
  }
  const authProviders = value.authProviders === undefined
    ? undefined
    : parseAuthProviders(value.authProviders);
  const oauthProviders = oauthRaw === undefined
    ? (authProviders ?? [])
      .filter((entry) => entry.methods.includes("oauth"))
      .map((entry) => entry.id)
    : oauthRaw.map((entry, index) => requireString(entry, `oauthProviders[${index}]`));
  return {
    providers: providersRaw.map((entry, index) => parseProvider(entry, index)),
    oauthProviders,
    ...(authProviders === undefined ? {} : { authProviders }),
    ...(value.warnings === undefined || value.warnings === null
      ? {}
      : {
          warnings: (value.warnings as unknown[]).map((entry, index) =>
            requireString(entry, `warnings[${index}]`)),
        }),
    ...(value.activeModelId === undefined
      ? {}
      : { activeModelId: requireString(value.activeModelId, "activeModelId") }),
  };
}

function parseAuthProviders(value: unknown): readonly ProviderAuthCapability[] {
  if (!Array.isArray(value)) throw new Error("provider setup response.authProviders must be an array");
  return value.map((entry, index) => {
    const path = `authProviders[${index}]`;
    const record = requireRecord(entry, path);
    const methods = record.methods;
    if (!Array.isArray(methods)) throw new Error(`${path}.methods must be an array`);
    return {
      id: requireString(record.id ?? record.provider, `${path}.id`),
      methods: methods.map((method, methodIndex) =>
        requireString(method, `${path}.methods[${methodIndex}]`)),
    };
  });
}

function parseProvider(value: unknown, index: number) {
  const path = `providers[${index}]`;
  const record = requireRecord(value, path);
  const efforts = record.efforts;
  if (!Array.isArray(efforts)) throw new Error(`${path}.efforts must be an array`);
  const authMethods = record.authMethods;
  return {
    id: requireString(record.id, `${path}.id`),
    label: requireString(record.label, `${path}.label`),
    provider: requireString(record.provider, `${path}.provider`),
    model: requireString(record.model, `${path}.model`),
    active: requireBoolean(record.active, `${path}.active`),
    efforts: efforts.map((effort, effortIndex) =>
      requireString(effort, `${path}.efforts[${effortIndex}]`)),
    oauth: requireBoolean(record.oauth, `${path}.oauth`),
    ...(authMethods === undefined
      ? {}
      : {
          authMethods: Array.isArray(authMethods)
            ? authMethods.map((method, methodIndex) =>
                requireString(method, `${path}.authMethods[${methodIndex}]`))
            : (() => {
                throw new Error(`${path}.authMethods must be an array`);
              })(),
        }),
  };
}

function parseCommandList(raw: string): readonly CommandDescriptor[] {
  const value: unknown = JSON.parse(raw);
  if (!Array.isArray(value)) throw new Error("command list response must be an array");
  return value.map((entry, index) => {
    const path = `commands[${index}]`;
    const record = requireRecord(entry, path);
    const params = record.params;
    const aliases = record.aliases;
    if (!Array.isArray(params)) throw new Error(`${path}.params must be an array`);
    if (!Array.isArray(aliases)) throw new Error(`${path}.aliases must be an array`);
    return {
      id: requireString(record.id, `${path}.id`),
      label: requireString(record.label, `${path}.label`),
      description: requireString(record.description, `${path}.description`),
      category: requireString(record.category, `${path}.category`),
      ctype: requireString(record.ctype, `${path}.ctype`),
      params: params.map((param, paramIndex) => parseParameter(param, `${path}.params[${paramIndex}]`)),
      aliases: aliases.map((alias, aliasIndex) =>
        requireString(alias, `${path}.aliases[${aliasIndex}]`)),
      visible: requireBoolean(record.visible, `${path}.visible`),
      ...(record.shortcut === undefined
        ? {}
        : { shortcut: requireString(record.shortcut, `${path}.shortcut`) }),
    };
  });
}

function parseParameter(value: unknown, path: string) {
  const record = requireRecord(value, path);
  const result = {
    name: requireString(record.name, `${path}.name`),
    label: requireString(record.label, `${path}.label`),
    description: requireString(record.description, `${path}.description`),
    ptype: requireString(record.ptype, `${path}.ptype`),
    required: requireBoolean(record.required, `${path}.required`),
    positional: requireBoolean(record.positional, `${path}.positional`),
  } as {
    name: string;
    label: string;
    description: string;
    ptype: string;
    required: boolean;
    positional: boolean;
    default?: unknown;
    choices?: readonly string[];
  };
  if (record.default !== undefined) result.default = record.default;
  if (record.choices !== undefined) {
    if (!Array.isArray(record.choices)) throw new Error(`${path}.choices must be an array`);
    result.choices = record.choices.map((choice, index) =>
      requireString(choice, `${path}.choices[${index}]`));
  }
  return result;
}

function requireString(value: unknown, path: string): string {
  if (typeof value !== "string") throw new Error(`${path} must be a string`);
  return value;
}

function requireNumber(value: unknown, path: string): number {
  if (typeof value !== "number") throw new Error(`${path} must be a number`);
  return value;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}
function requireRecord(value: unknown, path: string): Record<string, unknown> {
  if (!isRecord(value)) throw new Error(`${path} must be an object`);
  return value;
}

function requireBoolean(value: unknown, path: string): boolean {
  if (typeof value !== "boolean") throw new Error(`${path} must be a boolean`);
  return value;
}
