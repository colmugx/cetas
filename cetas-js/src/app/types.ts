/**
 * Application-level contracts are UI-framework independent; terminal
 * rendering consumes these snapshots without owning agent lifecycle or
 * provider configuration.
 */

import type { PiPackagesSummary } from "./pi-packages.ts";
import type { HeldMail } from "./peer/runtime.ts";
import type { QuestionAnswerResponse } from "../controllers/question-answer.ts";

export type AppState = "needs_setup" | "ready" | "running" | "shutting_down";

/**
 * Host vocabulary for the operation owning busy state. `wakeup` is a core
 * projection: an extension-requested ordinary turn admitted without a host
 * promise (operation_started origin=wakeup), never a host-recovery guess.
 */
export type OperationKind = "turn" | "recovery" | "compact" | "wakeup";
export type OperationPhase = "idle" | "running" | "cancelling" | "finalizing";

export interface OperationSnapshot {
  readonly busy: boolean;
  readonly phase: OperationPhase;
  readonly id?: number;
  readonly kind?: OperationKind;
  /** Session the operation runs on; host and core operations both carry it. */
  readonly session?: string;
  readonly interruptible: boolean;
  readonly followUpsQueued: number;
  readonly compactPending: boolean;
  readonly shuttingDown: boolean;
}

export type UserInputSubmission =
  | {
      readonly kind: "queued";
      /**
       * Host-local queue id. The application owns the pending-input queue
       * (posoco 0.24 settles its follow-up inbox per operation), so this id
       * is the stable key a host bubble settles by — it survives every retry.
       * Delivery is serial: the entry only starts its own fresh turn once the
       * Agent is idle, so there is no Agent acceptance receipt here.
       */
      readonly id: string;
    }
  | { readonly kind: "full" }
  | { readonly kind: "started"; readonly completion: Promise<string> };

/**
 * Outcome of one queued-input enqueue. Host acceptance is immediate (the
 * input joins cetas's own queue) and the pump delivers it as a fresh turn.
 * `stale` / `full` stay in the vocabulary for hosts that still reason about
 * the Agent-side inbox, but this host never settles a queued input by them:
 * the entry keeps its FIFO slot until the Agent is idle.
 */
export type FollowUpQueueOutcome =
  | { readonly outcome: "accepted" }
  | { readonly outcome: "stale" }
  | { readonly outcome: "full" };

export interface CetasHostConfig {
  /** Working directory used by the session extension. */
  cwd: string;
  /** Universal Posoco runtime policy. */
  maxToolRounds: number;
  /**
   * Home directory holding all durable user state under `~/.cetas/`:
   * credentials, settings, profiles, sessions, and the global AGENTS.md
   * context lookup (`~/.cetas/agent/AGENTS.md`). Sensitive artifacts never
   * land in the project working tree (`cwd`).
   */
  home: string;
  /**
   * Permission posture for coding-agent tools. `"yolo"` (default)
   * pre-approves everything without asking; `"workspace_write"`
   * auto-approves reads and gates writes/shell/unknown through a UI confirm;
   * `"readonly"` rejects every non-read tool; `"interactive"` gates every
   * side-effecting tool. Unrecognized values fall back to
   * `"workspace_write"` — a typo never widens the posture.
   */
  permissionMode?: "readonly" | "workspace_write" | "interactive" | "yolo";
  /**
   * Root directory for session transcripts. When omitted the MoonBit side
   * resolves the per-project bucket `<home>/.cetas/sessions/session_<slug>_<hash>`
   * itself; hosts that want a custom layout pass an explicit directory.
   * Use `resolvedSessionsDir` (moonbit-bridge) to read the resolved path.
   */
  sessionsDir?: string;
  /**
   * Host-specific note appended to the forme extension's /help output
   * (keybindings and input conventions). Omitted or empty means no note.
   */
  hostHelpNote?: string;
  /**
   * Host distribution and version line (e.g. "0.10.9 (npm)") surfaced
   * through forme's /help output and the cetas-about manual. Omitted or
   * empty means no version line; the model then reports it as unknown.
   */
  versionNote?: string;
}

export interface ProviderModelCapability {
  id: string;
  label: string;
  provider: string;
  model: string;
  active: boolean;
  efforts: readonly string[];
  oauth: boolean;
  /** Provider-advertised authentication methods, e.g. api_key/oauth. */
  authMethods?: readonly string[];
}

export interface ProviderAuthCapability {
  id: string;
  methods: readonly string[];
}

/**
 * Provider/router-owned setup information.  Endpoint and credential values
 * never cross this boundary; only capabilities safe for display and command
 * selection do.
 */
export interface ProviderSetupSnapshot {
  providers: readonly ProviderModelCapability[];
  oauthProviders: readonly string[];
  /** Provider-neutral authentication capabilities, including unconfigured providers. */
  authProviders?: readonly ProviderAuthCapability[];
  activeModelId?: string;
  /** Providers skipped because their catalog build failed; the rest still work. */
  warnings?: readonly string[];
}

export interface AppSnapshot {
  state: AppState;
  setup: ProviderSetupSnapshot;
  sessionId: string;
  error?: string;
  /** Last pi-package load summary, when the bridge ran one; host-rendered info. */
  piPackages?: PiPackagesSummary;
}

/** One provider's outcome from the background live catalog refresh. */
export interface CatalogRefreshEntry {
  provider: string;
  status: "refreshed" | "failed";
  /** Slots installed after a successful refresh; absent on failure. */
  slots?: number;
  /**
   * Failure detail, or a non-fatal warning (e.g. "refreshed, but the live
   * router swap failed: ..."); absent when there is nothing to explain.
   */
  reason?: string;
}

/** Parsed summary of one background live catalog refresh (`results` per provider). */
export interface CatalogRefreshSummary {
  results: readonly CatalogRefreshEntry[];
}

/** Wire-form inline image attachment (`media_type` + base64 `data`). */
export interface ImageAttachment {
  media_type: string;
  data: string;
}

export interface AgentCallbacks {
  observerCallback: (eventJson: string, parsed?: { readonly value: unknown }) => void;
  renderCallback: (eventJson: string) => void;
  requestCallback: (eventJson: string) => Promise<string>;
}

/** Cooperative cancellation observed by provider OAuth polling. */
export interface CancellationToken {
  isCancelled(): boolean;
}

/**
 * The only bridge surface the application needs from the MoonBit product
 * boundary.  The bridge may be backed by the generated JS module or a fake in
 * tests; neither implementation exposes Puppet, HostRuntime, catalog, or
 * journal concepts.
 */
export interface CetasAgentBridge<AgentHandle = unknown> {
  /**
   * Explicitly refresh provider-owned model catalogs. `undefined` means all
   * providers; a non-empty list refreshes only those provider ids. The bridge
   * owns the process cache, while setup discovery below remains cache-only.
   */
  refreshModelCatalogs?(
    config: CetasHostConfig,
    providers?: readonly string[],
  ): Promise<ProviderSetupSnapshot>;
  /**
   * Background live catalog refresh for the compose-first startup. The
   * bridge updates its process/disk caches and hot-swaps a composed agent's
   * router slots, then resolves the summary JSON
   * `{"results":[{"provider","status","slots"?,"reason"?}]}`. An empty
   * `providerIdsJson` selects all refreshable providers. Never rejects:
   * failures ride the summary; the only rejection path is aborting
   * `signal` (shutdown cancels a stalled refresh). Optional — bridges
   * without the live-refresh export skip the background task entirely.
   */
  refreshModelListsLive?(
    config: CetasHostConfig,
    providerIdsJson: string,
    signal?: AbortSignal,
  ): Promise<string>;
  describeSetup(config: CetasHostConfig): Promise<ProviderSetupSnapshot>;
  /**
   * Last pi-package load summary, updated whenever the bridge (re)loads
   * `~/.cetas/pi-packages` before composing an Agent. Bridges without pi
   * package support leave it undefined.
   */
  readonly piPackages?: PiPackagesSummary;
  createAgent(
    config: CetasHostConfig,
    callbacks: AgentCallbacks,
    cancellation?: CancellationToken,
  ): Promise<AgentHandle>;
  /**
   * Run provider-owned authentication through the extension seam.  Cetas uses
   * this path before and after an Agent exists so an unconfigured provider is
   * still reachable; successful credentials are followed by setup discovery
   * and (when needed) Agent recomposition. The provider extension persists
   * credentials and returns a normal CommandOutcome JSON string.
   */
  /** Read-only discovery: this call must not mutate persistent credentials. */
  connectMagpie?(url: string, credential: string): Promise<string>;
  /** Stage a credential update while retaining its undo data within the bridge. */
  commitMagpieCredential?(credential: string): Promise<void>;
  /** Finalize the staged credential or roll it back. */
  finishMagpieCredential?(rollback: boolean): Promise<void>;
  login?(
    config: CetasHostConfig,
    provider: string,
    callbacks: AgentCallbacks,
    cancellation?: CancellationToken,
    method?: string,
  ): Promise<string>;
  /**
   * `/credentials`: choose where provider credentials are stored. Works with
   * no composed Agent, so a backend that cannot run on this machine is
   * recoverable before the first login. `beforeSave` is the host's admission
   * check — it resolves `"ready"` only while no turn or command owns the
   * credential store, and the backend write happens only when it does.
   */
  invokeCredentials?(
    argsJson: string,
    callbacks: AgentCallbacks,
    beforeSave: () => Promise<string>,
  ): Promise<string>;
  /**
   * Run one user turn on the long-lived Agent handle.
   *
   * Inline image attachments ride the MoonBit bridge's wire form
   * (`media_type` + base64 `data`), appended after the prompt text block;
   * the prompt's `@path` mentions stay for provenance.
   *
   * Busy contract: when core admits another operation (e.g. a wakeup turn)
   * first, nothing has run and the bridge rejects with `AgentBusyError`
   * (src/app/agent-busy.ts) carrying the incumbent `operation_id`/`session`
   * — never an error string to match on. The MoonBit wire behind this is the
   * dedicated `cetas_js_run_turn_result` envelope (`kind: "transcript" |
   * "busy"`), so a legitimate assistant JSON transcript can never be
   * misread as a lost admission; callers retain the input and re-attempt
   * after the incumbent's settled boundary.
   */
  runTurn(
    agent: AgentHandle,
    prompt: string,
    sessionId: string,
    signal?: AbortSignal,
    images?: readonly ImageAttachment[],
  ): Promise<string>;
  /** Permanently invalidate every recovery recorded before a context change. */
  cancelPendingRateLimit(agent: AgentHandle): void;
  /**
   * Bind the host's active window session for core Wakeup admission;
   * `undefined` clears. Synchronous and safe while idle: a real change drops
   * the previous window's pending wakeup tickets and never cancels an
   * already admitted operation. Optional — bridges without the export leave
   * the core unbound, so wakeup admission is rejected until one is composed.
   */
  setActiveSession?(agent: AgentHandle, sessionId: string | undefined): void;
  /**
   * Eagerly apply a session's recorded model/effort selection at the host's
   * user-intent session switch, so the status bar reflects it immediately and
   * the first message never force-switches over an explicit post-resume
   * /model choice. The MoonBit side also emits the `session_model_restored`
   * Custom event for the transcript notice. Optional — bridges without the
   * export fall back to the turn-time restore.
   */
  restoreSessionModel?(
    agent: AgentHandle,
    sessionId: string,
  ): Promise<{ applied: boolean; already_restored: boolean }>;
  /**
   * Whether the active model slot advertises the `image_in` capability.
   * Used as the attach-time gate: `false` means send no images and warn
   * (switch model via /model). Absent on older bridges — callers treat that
   * as "allow" so a stale bundle never blocks input.
   */
  activeModelSupportsImages?(agent: AgentHandle): boolean;
  /**
   * Request an abort of the agent's active run (the host's ESC interrupt).
   * Best-effort and synchronous: the run loop observes it at its next safe
   * point, so the pending `runTurn` resolves with the partial transcript
   * rather than rejecting. Returns the enqueue outcome for diagnostics.
   */
  abortTurn?(agent: AgentHandle): string;
  /**
   * Queue a user message on the active run. The Agent drains follow-ups one
   * at a time at turn boundaries, driving a full new turn per message (each
   * surfacing as a TurnStarted observer event). Returns the raw MoonBit
   * `EnqueueOutcome` string: `Accepted(...)`, `RejectedStale(...)` when no
   * run is active, or `RejectedQueueFull(depth=...)`.
   */
  enqueueFollowUp?(
    agent: AgentHandle,
    prompt: string,
    images?: readonly ImageAttachment[],
  ): string;
  shutdown(agent: AgentHandle): Promise<void>;
  /**
   * Resolve one parked non-blocking question with the human's answer.
   * Returns whether the extension accepted it (false = unknown, expired,
   * already answered, or the wrong answer kind). The accepted answer is
   * delivered to the model on the next model call by the extension; the
   * caller separately submits the human's echo as ordinary input so a turn
   * exists to carry it. Optional: bridges without the non-blocking ask
   * extension omit it.
   */
  answerQuestion?(
    agent: AgentHandle,
    questionId: string,
    response: QuestionAnswerResponse,
  ): boolean;
  listCommands(agent: AgentHandle): readonly CommandDescriptor[];
  invokeCommand(agent: AgentHandle, id: string, argsJson: string): Promise<string>;
  /**
   * Rewind a persisted session: drop stored messages at `fromIndex` and
   * after, keeping `[0, fromIndex)`; the session metadata line is preserved
   * and out-of-range indexes are clamped. Storage failures reject (the
   * runTurn error path) rather than resolving.
   */
  rewind(agent: AgentHandle, sessionId: string, fromIndex: number): Promise<void>;
  /**
   * Resume a session's interrupted turn from its persisted transcript (the
   * Agent replays a trailing user message or appends a fixed continuation).
   * A turn-shaped operation: leases like runTurn and rejects with the same
   * typed errors. Optional because test bridges may omit it; callers fail
   * with a typed error rather than degrading silently.
   */
  resumeTurn?(agent: AgentHandle, sessionId: string, signal?: AbortSignal): Promise<string>;
  /**
   * One-shot workspace file index (paths relative to `config.cwd`,
   * directories with a trailing `/`) for `@`-mention autocomplete.
   * Stateless and Agent-free: available before setup and mid-turn. Optional
   * because test bridges may omit it; callers degrade to no `@` completion.
   */
  listWorkspaceFiles?(config: CetasHostConfig): Promise<readonly string[]>;
  /**
   * Session picker titles for one sessions directory as a JSON array
   * `[{"id":...,"title":...}]` (MoonBit `display_title` per session).
   * Stateless and Agent-free. Optional; callers degrade to id-based labels.
   */
  sessionTitles?(sessionsDir: string): Promise<string>;
  /**
   * Every persisted session of every project bucket under `home` as a JSON
   * array of `SessionCatalogRow`s (id, title, bucket, dir, folder, cwd) — the
   * `/sessions` "All" view. Stateless and Agent-free. Optional; a host
   * without it shows the current folder only.
   */
  sessionCatalog?(home: string): Promise<string>;
  /**
   * Held peer mail parked for an explicit local release (M7). Human-facing
   * only: the model's `peer_*` tool channel can neither list nor release held
   * mail. Optional; a bridge without an M7 runtime returns an empty list.
   */
  peerHeldMail?(): Promise<readonly HeldMail[]>;
  /**
   * Release one held peer message into the session. This is the *only* path
   * that delivers held mail, and only a local human action calls it.
   * Optional; callers treat an absent bridge as "nothing to release".
   */
  releasePeerHeld?(messageId: string): Promise<boolean>;
  /** Discard one held peer message without delivering it. Optional. */
  discardPeerHeld?(messageId: string): Promise<boolean>;
}

export interface CommandParameter {
  name: string;
  label: string;
  description: string;
  ptype: string;
  required: boolean;
  positional: boolean;
  default?: unknown;
  choices?: readonly string[];
}

/** Picker title for one persisted session (MoonBit `display_title`). */
export interface SessionTitle {
  id: string;
  title: string;
}

/** One row of the cross-project session catalog (MoonBit wire shape). */
export interface SessionCatalogRow {
  readonly id: string;
  readonly title: string;
  readonly bucket: string;
  readonly dir: string;
  readonly folder: string;
  readonly cwd?: string;
}

export interface CommandDescriptor {
  id: string;
  label: string;
  description: string;
  category: string;
  ctype: string;
  params: readonly CommandParameter[];
  aliases: readonly string[];
  visible: boolean;
  /** pi-tui key id (e.g. "shift+tab") declared by the extension; bound by the shell. */
  shortcut?: string;
}

export interface ApplicationError {
  readonly code:
    | "not_ready"
    | "already_running"
    | "shutting_down"
    | "invalid_state"
    | "bridge_failure";
  readonly message: string;
  readonly cause?: unknown;
}

export class CetasApplicationError extends Error implements ApplicationError {
  readonly name = "CetasApplicationError";

  constructor(
    readonly code: ApplicationError["code"],
    message: string,
    readonly cause?: unknown,
  ) {
    super(message);
  }
}
