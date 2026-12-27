/**
 * pi-tui adapter for cetas-js.
 *
 * This module owns terminal layout, input routing, slash interaction, and
 * rendering of provider-neutral application/events. The application itself
 * remains in `src/app`; this shell never resolves providers, endpoints, or
 * credentials and only invokes the application command boundary.
 */

import chalk from "chalk";
import { getLocale, normalizeLocale, saveLocalePreference, t, tOr, tf } from "../src/i18n/index.ts";
import type { Channel, PackageManager } from "../src/app/version.ts";
import { spawn } from "node:child_process";
import { existsSync, readFileSync, statSync } from "node:fs";
import { enableCetasWorkflows, workflowsEnabled } from "../src/app/workflow-delivery.ts";
import {
  isFuwaboxPlatformSupported,
  readExperimentalSandboxEnabled,
  setExperimentalSandboxEnabled,
} from "../src/app/experimental-settings.ts";
import { openWorkflowBoard, closeWorkflowBoards, hasOpenWorkflowBoards } from "./workflow-board-server.ts";
import { homedir } from "node:os";
import {
  Container,
  Editor,
  Loader,
  Text,
  TUI,
  TuiAltScreen,
  TuiMainScreen,
  VStack,
  type Component,
  type EditorTheme,
  type ProgramStatus,
  type SelectListTheme,
} from "@earendil-works/pi-tui";
import { isKeyRelease, matchesKey, type KeyId } from "@earendil-works/pi-tui";

import {
  CetasApplication,
  isBoardWorkflowControl,
  type AgentCallbacks,
  type AppSnapshot,
  type AppState,
  type CetasHostConfig,
  type CommandDescriptor,
  type ProviderAuthCapability,
  type SessionTitle,
  type UserInputSubmission,
} from "../src/app/index.ts";
import type { CatalogRefreshSummary } from "../src/app/types.ts";
import { parseObserverJson } from "../src/app/observer-projection.ts";
import { newSessionId, sessionFilePath } from "../src/app/session-id.ts";
import { PiCommands, piCommandArgItems } from "../src/app/pi-commands.ts";
import { parseSessionReplay, type ReplayItem } from "../src/transcript/replay.ts";
import {
  listRewindPoints,
  readUserMessage,
  rewindMessageIndex,
  type RewindPoint,
} from "../src/transcript/rewind-points.ts";
import {
  parseCetasEvent,
  type CetasEvent,
} from "../src/events.ts";
import {
  hasImageMention,
  resolveImageAttachments,
  type ImageAttachment,
} from "../src/app/image-attachments.ts";
import { EventRouter } from "../src/controllers/event-router.ts";
import { SubagentActivityStore } from "../src/controllers/subagent-activity.ts";
import { BoardActivityStore } from "../src/controllers/board-activity.ts";
import { WakeupActivityStore } from "../src/controllers/wakeup-activity.ts";
import { QuestionActivityStore, type PendingQuestion } from "../src/controllers/question-activity.ts";
import {
  parseQuestionAnswerPrefix,
  parseAnswerArgument,
  answerFromText,
  type QuestionAnswerResponse,
} from "../src/controllers/question-answer.ts";
import {
  parseCoreCustom,
  decisionFailureDiagnostic,
  type CoreCustomParse,
} from "../src/core-events.ts";

import { LiveActivitiesHeader, renderLiveActivities, projectLiveActivities, type LiveActivitiesSource, type LiveActivityStyle, defaultActivityStyle } from "./live-activities.ts";
import { createTerminalActivityStyle } from "./terminal-colors.ts";
import {
  errorNotice,
  systemNotice,
  AssistantMessage,
  QueuedUserMessage,
  ToolRow,
  TranscriptContainer,
  UserMessage,
} from "../src/transcript/components.ts";
import { ThinkingComponent } from "../src/transcript/thinking.ts";
import { UiRegistry } from "../src/ui-registry.ts";
import { registerBuiltinToolRenderers } from "../src/tool-renderers/index.ts";
import {
  UiRenderHost,
  UiRequestBar,
  createUiRenderCallback,
  createUiRequestCallback,
  isPlanReviewRequest,
  type UiRequest,
  type UiResponse,
} from "./extension-ui.ts";
import { CommandLock } from "./command-lock.ts";
import { CommandRunner } from "./command-runner.ts";
import { MessageDialog } from "./message-dialog.ts";
import { SelectionDialog } from "./selection-dialog.ts";
import { banner } from "./primitives.ts";
import {
  formatPickCandidateNotices,
  ModelPickerOverlay,
  parseModelPickerOutcome,
  type ModelSelection,
  type ModelCatalogEntry,
} from "./model-picker.ts";
import {
  SkillsOverlay,
  parseSkillActivation,
  parseSkillsOutcome,
} from "./skills-overlay.ts";
import { OAuthOverlay } from "./oauth-overlay.ts";
import { AuthPromptOverlay, parseAuthPromptRequest } from "./auth-prompt-overlay.ts";
import {
  SessionsOverlay,
  applySessionTitles,
  isResumableHere,
  listSessionEntries,
  mergeSessionCatalog,
  recordCwd,
  type SessionCatalogEntry,
  type SessionEntry,
} from "./sessions-overlay.ts";
import { RewindOverlay } from "./rewind-overlay.ts";
import { ModalVeilHost } from "./modal-mask.ts";
import { UpdateOverlay } from "./update-picker.ts";
import { UpdateWorkflow } from "./update-workflow.ts";
import { formatQuotaLines } from "./quota-view.ts";
import { updateHandoffCommand } from "../src/app/update-check.ts";
import { theme, configureTerminalTheme } from "./theme.ts";
import { WelcomeHeader } from "./welcome-header.ts";
import { contextOccupancy, readWorkspaceGitBranch, type StatusbarDashboardContext } from "./statusbar-dashboard.ts";
import { createVirtualScroll, type VirtualTranscriptDocument } from "../src/transcript/virtual-document.ts";
import { DeferredTranscriptComponent } from "../src/transcript/deferred-component.ts";
import { TranscriptSearchIndex, transcriptTextRange } from "../src/transcript/search-index.ts";
import { copyTextToClipboard } from "./clipboard.ts";
import { AboveAutocompleteEditor } from "./above-autocomplete-editor.ts";
import { projectProgramStatus, classifyRequestStatus } from "./program-status.ts";

const identity = (value: string): string => value;

const EXIT_CONFIRM_WINDOW_MS = 2_000;

/** Terminal farewell printed after the TUI restores the main screen. */
export function formatFarewell(sessionId: string): string {
  const session = sessionId.trim().length === 0 ? t("exit.no_session") : sessionId;
  return tf("exit.farewell", { session });
}

/**
 * TUI keybinding and input conventions, surfaced through the forme
 * extension's /help command. Lives here because only the shell knows its own
 * keys; the host passes it into the agent config as the help note.
 */
export function localizedCetasTuiHelpNote(): string {
  return [
  t("help.turn"),
  t("help.esc"),
  t("help.double_esc"),
  t("help.followup"),
  t("help.path"),
  t("help.permission"),
  t("help.question"),
  t("help.questions"),
  t("help.thinking"),
  t("help.tool"),
].join("\n");
}
export const CETAS_TUI_HELP_NOTE = localizedCetasTuiHelpNote();

const selectListTheme: SelectListTheme = {
  selectedPrefix: identity,
  selectedText: chalk.cyan,
  description: chalk.gray,
  scrollInfo: identity,
  noMatch: chalk.red,
};

const editorTheme: EditorTheme = {
  borderColor: theme.brand,
  selectList: selectListTheme,
};

export interface TerminalShellOptions {
  tui: TUI;
  cwd: string;
  /** User home for the /pi package surface; defaults to the OS home. */
  home?: string;
  /** Resolved project sessions directory (MoonBit-owned bucket layout). */
  sessionsDir: string;
  maxToolRounds: number;
  initialSessionId: string;
  /** Tool name → extension id (bridge tool catalog); labels tool rows. */
  toolLabels?: ReadonlyMap<string, string>;
  /** Version, distribution channel and install manager; drives /update. */
  versionInfo?: { version: string; channel: Channel; manager: PackageManager };
  /** Host-owned process exit hook; tests can leave it undefined. */
  onExit?: (code: number) => void;
  /**
   * Host-owned browser opener. The library never launches a browser; tests
   * leave it undefined and production passes `openInBrowser`.
   */
  openBoardUrl?: (url: string) => void;
  /**
   * Graceful-shutdown watchdog: when it fires (or a second shutdown request
   * arrives first) the shell forces the exit hook. Default 10s.
   */
  forceExitDelayMs?: number;
  /**
   * Host-owned project switch for a cross-folder `/sessions` resume: compose
   * a fresh application bound to `cwd` (its tools, workspace anchor, and
   * session bucket all follow that directory) and return it with its resolved
   * sessions directory. Hosts that omit it keep cross-folder resume
   * unavailable: the picker says so instead of resuming a session in the
   * wrong directory.
   */
  switchProject?: (cwd: string) => Promise<ProjectSwitch>;
}

/** Result of a host-owned project switch (see `TerminalShellOptions`). */
export interface ProjectSwitch {
  /** Application composed against the requested directory. */
  app: CetasApplication;
  /** That application's resolved per-project sessions directory. */
  sessionsDir: string;
}

/** `posoco_ext_nowledge_mem` → `nowledge-mem`; foreign ids pass through. */
function displayExt(id: string): string {
  if (!id.startsWith("posoco_ext_")) return id;
  return id.slice("posoco_ext_".length).replace(/_/g, "-");
}

/**
 * Row title for a tool: `ext:tool_name` when the owning extension's display
 * name differs from the tool name; the bare `tool_name` otherwise (builtin
 * `posoco_ext_read` owns `read` — that must not render as `read:read`) and
 * when the catalog has no entry for the tool.
 */
export function toolDisplayLabel(
  extId: string | undefined,
  toolName: string,
): string {
  if (extId === undefined) return toolName;
  const display = displayExt(extId);
  return display === toolName ? toolName : `${display}:${toolName}`;
}

interface CommandOutcome {
  type: "success" | "failure" | "needs_input";
  feedback?: string;
  structured?: unknown;
  reason?: string;
  prompt?: string;
  ui_hint?: string;
}

/**
 * All terminal side effects live behind this class. `host.ts` only constructs
 * the bridge/application and delegates callbacks here.
 */
export class TerminalShell {
  readonly tui: TUI;
  readonly callbacks: AgentCallbacks;

  private app?: CetasApplication;
  private sessionId: string;
  /**
   * Working directory of the composed application. Mutable because a
   * cross-folder `/sessions` resume swaps in an application built for the
   * other project (see `switchProject`).
   */
  private cwd: string;
  /** Sessions bucket of the active project; follows `cwd` on a switch. */
  private sessionsDir: string;
  private readonly home: string;
  private readonly piCommands: PiCommands;
  private readonly onExit: (code: number) => void;
  private readonly openBoardUrl?: (url: string) => void;
  private readonly switchProject?: (cwd: string) => Promise<ProjectSwitch>;
  private readonly updateOverlay: UpdateOverlay;
  private readonly updateWorkflow: UpdateWorkflow;
  /** Set by "Update now"; exit() runs it after teardown instead of onExit. */
  private pendingUpdateHandoff?: () => void;

  private readonly transcript: Container;
  private readonly virtualTranscript?: VirtualTranscriptDocument;
  private clipboardWarningShown = false;
  private readonly transcriptSearch = new TranscriptSearchIndex();
  private activeSearchHit = -1;
  private readonly welcomeHeader: WelcomeHeader;
  private welcomeSnapshot?: AppSnapshot;
  private readonly statusLoader: Loader;
  private readonly statusWrapper: Container;
  private readonly setupStatus: Container;
  private readonly extensionStatus: Container;
  private readonly extensionWidgets: Container;
  private readonly editor: Editor;
  private readonly statusBarMount: Container;
  private readonly sessionContext = new Map<string, string>();
  private lastBranchCheck = 0;
  private cachedGitBranch?: string;
  private readonly router: EventRouter;
  private readonly subagents = new SubagentActivityStore();
  /** Folded Board ticket state for the ambient Activities header. */
  private readonly boardActivities = new BoardActivityStore();
  /** Folded `posoco.wakeup` projection for the ambient header. */
  private readonly wakeups = new WakeupActivityStore();
  /** Parked non-blocking questions (`notify_user`) of this shell. */
  private readonly questions = new QuestionActivityStore();
  /** Repaints the question header while a parked question can expire. */
  private questionTicker?: ReturnType<typeof setInterval>;
  /** Envelope notices already rendered, once per ticket. */
  private readonly wakeupEnvelopesShown = new Set<string>();
  /** Background activity above the editor, separate from transcript history. */
  private readonly agentSwarm: Container;
  private readonly liveActivities: LiveActivitiesHeader;
  private terminalActivityStyle?: LiveActivityStyle;
  /** Active core decision calls, tracked by stable IDs; bounded, no transcript noise. */
  private readonly liveDecisions = new Set<string>();
  private readonly askRegion: Container;
  private swarmLines: string[] = [];
  private readonly uiRenderHost: UiRenderHost;
  private readonly uiRequestBar: UiRequestBar;
  private readonly uiRegistry = new UiRegistry();
  private readonly modals: ModalVeilHost;
  private readonly selectionDialog: SelectionDialog;
  private readonly commands: CommandRunner;
  private readonly messageDialog: MessageDialog;
  private readonly modelPicker: ModelPickerOverlay;
  private readonly oauthOverlay: OAuthOverlay;
  private readonly authPromptOverlay: AuthPromptOverlay;
  private readonly skillsOverlay: SkillsOverlay;
  private readonly sessionsOverlay: SessionsOverlay;
  private readonly rewindOverlay: RewindOverlay;
  /** Replay: tool-call rows awaiting their result line during resume. */
  private readonly replayedToolRows = new Map<string, ToolRow>();
  /** Lazily fetched once: the skills catalog is snapshotted at agent composition. */
  private skillsAutocompleteItems?: ReadonlyArray<{ label: string; detail: string; insert_text: string }>;
  /** Workspace file index for `@` mentions; TTL-cached because the walk is bounded but not free. */
  private fileIndexItems?: readonly string[];
  private fileIndexLoadedAt = 0;

  private commandBusy = false;
  private workflowCommandActive = false;
  /**
   * Latest turn status message (set by setTurnStatus). When a mid-turn
   * command finishes, clearCommandStatus restores it so the command's label
   * never outlives the command.
   */
  private turnStatusMessage?: string;
  /** Timestamp of the last idle ESC — arms the double-press rewind window. */
  private lastEscapeAt?: number;
  /** Termination notices already rendered; guards against double display. */
  private terminationNotices = 0;
  /**
   * operation_finalized wire events observed. A /compact command outcome
   * renders only when no finalize event was rendered for the same operation
   * (the fallback for a bundle without the finalize wire events).
   */
  private finalizedOperations = 0;
  /**
   * Single command-busy gate for every local command flow. An empty label
   * arms the gate without touching the status line (picker/session flows
   * never showed one); runLogin re-acquires under the provider picker, which
   * the lock tolerates by re-arming. Release is idempotent, so overlay
   * close/select callbacks and finally blocks can never double-release.
   */
  private readonly commandLock: CommandLock;
  /** ctrl+o state — persists across messages; new tool rows inherit it. */
  private toolOutputExpanded = false;
  /** Queued bubbles awaiting their TurnStarted; promoted oldest-first. */
  private readonly queuedPrompts: QueuedUserMessage[] = [];
  /**
   * The same bubbles keyed by the host-local queue id, so a host terminal
   * verdict (`message_undelivered` after the retry budget) settles the exact
   * bubble instead of guessing by order.
   */
  private readonly queuedPromptById = new Map<string, QueuedUserMessage>();
  private commandShortcuts: ReadonlyArray<{ keyId: KeyId; command: string }> = [];

  private started = false;
  private setupNoticeShown = false;
  private setupErrorShown?: string;
  private shutdownPromise?: Promise<void>;
  /** Graceful-shutdown watchdog; fires forceExit when the drain stalls. */
  private forceExitTimer?: ReturnType<typeof setTimeout>;
  /** First Ctrl+C arms this timestamp; the second press within the window exits. */
  private exitConfirmAt?: number;
  private exitConfirmTimer?: ReturnType<typeof setTimeout>;
  private exitConfirmStatusShown = false;
  /** Terminal farewell prints once after the TUI has restored the main screen. */
  private farewellPrinted = false;
  /** Force exit runs once; the graceful chain defers to it afterwards. */
  private exitDelivered = false;
  /** Set by stopForHostFault: the surface is gone and must not repaint. */
  private hostFaultStopped = false;
  private readonly forceExitDelayMs: number;
  /** Last application state rendered; edge detection only, never authority. */
  private renderedAppState?: AppState;
  /** Single root OSC 7501 status; never stores prompt or extension content. */
  private pendingUiRequests = 0;
  private pendingAuthRequests = 0;
  private programStatusStopping = false;
  private lastProgramStatus?: string;
  /**
   * Bridge events the lenient parser skipped since the last turn_started.
   * Grows in-memory across skips within one turn window.
   */
  private skippedBridgeEvents = 0;
  /** Whether this turn window already rendered the single skip notice. */
  private skippedEventsNoticed = false;

  constructor(options: TerminalShellOptions) {
    if (options.initialSessionId.length === 0) {
      throw new Error("initial session id must not be empty");
    }
    if (!Number.isSafeInteger(options.maxToolRounds) || options.maxToolRounds < 0) {
      throw new Error("maxToolRounds must be a non-negative integer (0 = unbounded)");
    }
    this.tui = options.tui;
    this.cwd = options.cwd;
    this.sessionsDir = options.sessionsDir;
    this.home = options.home ?? homedir();
    this.piCommands = new PiCommands({
      home: options.home ?? homedir(),
      // Reload through the application's public boundary: refreshSetup
      // recomposes the agent, and the bridge re-scans pi packages
      // (idempotently) before creating it.
      reload: async () => {
        await this.requireApp().refreshSetup();
        return this.requireApp().snapshot().piPackages;
      },
      lastSummary: () => this.app?.snapshot().piPackages,
    });
    this.sessionId = options.initialSessionId;
    this.switchProject = options.switchProject;
    this.onExit = options.onExit ?? (() => {});
    this.openBoardUrl = options.openBoardUrl;
    this.forceExitDelayMs = options.forceExitDelayMs ?? 10_000;
    this.callbacks = {
      observerCallback: (eventJson, parsed) => {
        if (!this.hostFaultStopped) {
          const payload = parsed ?? { value: parseObserverJson(eventJson) };
          this.handleObserverEvent(eventJson, payload);
        }
      },
      renderCallback: (eventJson) => {
        if (!this.hostFaultStopped) this.handleUiRender(eventJson);
      },
      requestCallback: (eventJson) => this.hostFaultStopped
        ? Promise.reject(new Error("host stopped after a fatal fault"))
        : this.handleUiRequestWithStatus(eventJson),
    };

    registerBuiltinToolRenderers();
    this.tui.setClearOnShrink(false);
    this.welcomeHeader = new WelcomeHeader(() => ({
      cwd: this.cwd,
      home: options.home ?? homedir(),
      state: this.welcomeSnapshot?.state,
      rows: this.tui.terminal.rows,
      versionInfo: options.versionInfo,
    }));
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(this.welcomeHeader);

    this.transcript = new TranscriptContainer();
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(this.transcript);

    this.statusLoader = new Loader(
      this.tui,
      (value) => theme.accent(value),
      (value) => theme.muted(value),
      "",
    );
    this.statusWrapper = new Container();
    this.setupStatus = new Container();
    this.extensionStatus = new Container();
    this.agentSwarm = new Container();
    this.liveActivities = new LiveActivitiesHeader(
      () => this.liveActivitiesSource(),
      (role, text) => this.terminalActivityStyle?.(role, text) ?? defaultActivityStyle(role, text),
    );
    this.agentSwarm.addChild(this.liveActivities);
    const statusRegion = new Container();
    statusRegion.addChild(this.statusWrapper);
    statusRegion.addChild(this.agentSwarm);
    statusRegion.addChild(this.setupStatus);
    statusRegion.addChild(this.extensionStatus);
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(statusRegion);

    this.extensionWidgets = new Container();
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(this.extensionWidgets);

    // Interactive asks (permission approval, extension questions) render
    // inline here — directly above the editor — instead of a centered
    // overlay that fights the streaming transcript for the same rows.
    this.askRegion = new Container();
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(this.askRegion);

    this.editor = this.tui instanceof TuiAltScreen
      ? new AboveAutocompleteEditor(this.tui, editorTheme)
      : new Editor(this.tui, editorTheme);
    this.editor.setAutocompleteProvider(this.uiRegistry);
    if (!(this.tui instanceof TuiAltScreen)) this.tui.addChild(this.editor);
    this.tui.setFocus(this.editor);

    // The status bar is data-driven: ext-statusbar pushes `status:statusbar`
    // renders and this host mounts them below the editor as a single line.
    this.statusBarMount = new Container();
    if (this.tui instanceof TuiAltScreen) {
      const { view, document } = createVirtualScroll(
        this.transcript, this.tui,
        () => Math.max(1, this.tui.terminal.rows - 6),
      );
      this.virtualTranscript = document;
      document.attachCopy(async (text) => {
        const result = await copyTextToClipboard(text);
        if (result === "unavailable" && !this.clipboardWarningShown) {
          this.clipboardWarningShown = true;
          this.addTranscriptChild(systemNotice(
            "Clipboard copy unavailable: the terminal does not provide a clipboard transport",
          ));
        }
      });
      const root = new VStack([
        { component: this.welcomeHeader, basis: "auto", shrink: 1 },
        { component: view, grow: 1, shrink: 1, minSize: 1 },
        { component: statusRegion, basis: "auto", shrink: 0 },
        { component: this.extensionWidgets, basis: "auto", shrink: 0 },
        { component: this.askRegion, basis: "auto", shrink: 0 },
        { component: (this.editor as AboveAutocompleteEditor).menuComponent, basis: "auto", shrink: 0 },
        { component: this.editor, basis: "auto", shrink: 0 },
        { component: this.statusBarMount, basis: "auto", shrink: 0 },
      ]);
      this.tui.setLayoutRoot(root);
    } else {
      this.tui.addChild(this.statusBarMount);
    }

    this.uiRenderHost = new UiRenderHost(
      this.tui,
      {
        status: this.extensionStatus,
        notice: this.transcript,
        widget: this.extensionWidgets,
      },
      {
        "status:statusbar": {
          mount: this.statusBarMount,
          format: "dashboard",
          dashboardContext: () => this.statusbarDashboardContext(),
        },
      },
    );
    this.uiRequestBar = new UiRequestBar(this.tui, this.askRegion, () => {
      this.tui.setFocus(this.editor);
    });
    // Every overlay-style popup goes through the veil host so centered
    // modals render over a dimmed background.
    this.modals = new ModalVeilHost(this.tui);
    this.selectionDialog = new SelectionDialog(this.modals, selectListTheme);
    this.messageDialog = new MessageDialog(this.modals);
    this.modelPicker = new ModelPickerOverlay(this.modals);
    this.oauthOverlay = new OAuthOverlay(this.modals, () => {
      this.app?.cancelCurrentOperation();
    });
    this.authPromptOverlay = new AuthPromptOverlay(this.modals);
    this.skillsOverlay = new SkillsOverlay(this.modals);
    this.sessionsOverlay = new SessionsOverlay(this.modals);
    this.rewindOverlay = new RewindOverlay(this.modals);
    this.updateOverlay = new UpdateOverlay(this.modals);
    this.commandLock = new CommandLock(
      (label) => {
        this.commandBusy = true;
        this.editor.disableSubmit = true;
        if (label.length > 0) this.setCommandStatus(label);
        this.publishProgramStatus();
      },
      () => this.finishCommand(),
    );
    this.commands = new CommandRunner(
      label => this.commandLock.acquire(label),
      () => this.commandLock.release(),
    );
    this.updateWorkflow = new UpdateWorkflow({
      version: options.versionInfo,
      home: this.home,
      commands: this.commands,
      overlay: this.updateOverlay,
      busy: () => this.operationBusy || this.commandBusy,
      notice: (message, isError) => this.addTranscriptChild(isError ? errorNotice(message) : systemNotice(message)),
      install: (command) => {
        this.beginUpdateHandoff(command);
        this.requestShutdown(0);
      },
    });

    this.router = new EventRouter({
      addTranscriptChild: (component) => this.addTranscriptChild(component),
      setStatus: (kind, message) => this.setTurnStatus(kind, message),
      requestRender: () => this.tui.requestRender(),
      cwd: this.cwd,
      toolLabel: (name) => toolDisplayLabel(options.toolLabels?.get(name), name),
      initialToolExpanded: () => this.toolOutputExpanded,
      subagentActivity: this.subagents,
      canRefreshSubagentRow: (row) => this.canRefreshSubagentRow(row),
      onSessionRedirect: (_from, to) => {
        // Follow the redirect immediately so later prompts target the new
        // thread, and adopt it at the app boundary as an observed runtime
        // fact — adoptSessionRedirect carries no running-operation guards,
        // unlike setSession. `app` may be undefined pre-attach.
        this.sessionId = to;
        try {
          this.app?.adoptSessionRedirect(to);
        } catch (error: unknown) {
          this.addTranscriptChild(
            systemNotice(`session switch deferred: ${errorMessage(error)}`),
          );
        }
      },
      onSubagentEvent: (ev) => this.handleSubagentEvent(ev),
      onQuestionEvent: (ev) => this.handleQuestionEvent(ev),
    });

    this.tui.addInputListener((data) => this.handleInput(data));
    this.editor.onSubmit = (prompt) => {
      void this.submit(prompt).catch((error) =>
        this.addTranscriptChild(errorNotice(errorMessage(error))),
      );
    };
    this.registerAutocomplete();
  }

  attachApplication(app: CetasApplication): void {
    if (this.app !== undefined) throw new Error("cetas application is already attached");
    this.activateApplication(app);
  }

  /**
   * Adopt `app` as the live application. Shared by the initial attach and the
   * cross-folder `/sessions` resume, which swaps in an application composed
   * for another project directory.
   */
  private activateApplication(app: CetasApplication): void {
    this.app = app;
    // The host attaches before app.start() composes the agent, so this first
    // pass only sees the hardcoded entries; handleSnapshot refreshes once the
    // bridge catalog (with extension shortcuts) exists.
    this.refreshCommandShortcuts();
    // The shell constructs before the application, so the background
    // live-refresh summaries subscribe here instead of the options object.
    // Optional call: attach also accepts minimal duck-typed app doubles in
    // tests, which predate the registration seam.
    app.setOnCatalogRefresh?.((summary) => this.handleCatalogRefresh(summary));
  }

  /**
   * Background live catalog-refresh summary. Policy: silent success (the
   * refresh already hot-swapped the running agent's router MoonBit-side, so
   * a success line is noise), loud failure — one ⚠ line per failed provider
   * (the failure also persists MoonBit-side in catalog_issues and resurfaces
   * in setup warnings).
   */
  private handleCatalogRefresh(summary: CatalogRefreshSummary): void {
    for (const entry of summary.results) {
      if (entry.status === "refreshed") continue;
      this.addTranscriptChild(
        errorNotice(
          `⚠ ${entry.provider} catalog refresh failed: ${entry.reason ?? "unknown reason"} — keeping current slots`,
        ),
      );
    }
  }

  /**
   * Start application discovery and then enter pi-tui's render loop.
   *
   * TUI first: the render loop starts immediately with the command lock held
   * ("starting cetas" in the status loader, submit disabled through the same
   * commandBusy gate every command flow uses); app.start() then composes from
   * local caches, resolves into handleSnapshot, and the lock release clears
   * the transient indicator. No blank-terminal wait for provider catalogs —
   * the all-provider refresh runs in the application's background task.
   */
  async start(): Promise<AppSnapshot | undefined> {
    if (this.started) throw new Error("terminal shell is already started");
    const app = this.requireApp();
    this.started = true;
    this.commandLock.acquire("starting cetas");
    this.tui.start();
    // Query OSC 10/11/4 after the TUI has installed its input parser. A
    // terminal that never responds uses the fixed semantic fallback colors.
    void this.tui.queryTerminalColors({ timeoutMs: 250, onLateReply: (colors) => this.applyTerminalColors(colors) })
      .then((colors) => this.applyTerminalColors(colors))
      .catch(() => {});
    this.publishProgramStatus();
    this.tui.requestRender(true);
    let snapshot: AppSnapshot | undefined;
    try {
      snapshot = await app.start();
      this.handleSnapshot(snapshot);
    } catch (error: unknown) {
      const message = error instanceof Error ? error.message : String(error);
      this.addTranscriptChild(errorNotice(message));
      this.handleSnapshot(app.snapshot());
      // Keep the shell alive so users can repair settings and retry `/login`.
      console.error("cetas-js setup failed", error);
    } finally {
      // Replaces the transient starting indicator and re-arms the editor.
      this.commandLock.release();
    }
    // Providers whose catalog build failed are skipped, not fatal: tell the
    // user which ones are missing so the settings can be repaired while the
    // healthy providers keep working.
    for (const warning of app.snapshot().setup.warnings ?? []) {
      this.addTranscriptChild(systemNotice(`⚠ ${warning}`));
    }
    // Pi-package load outcomes render as transcript notices; console output
    // would flash over the TUI.
    const pi = app.snapshot().piPackages;
    if (pi !== undefined) {
      if (pi.failures.length > 0) {
        this.addTranscriptChild(errorNotice(`pi packages: ${pi.failures.join("; ")}`));
      } else if (pi.packages > 0) {
        this.addTranscriptChild(
          systemNotice(`pi packages: ${pi.packages} loaded (${pi.entries} entr${pi.entries === 1 ? "y" : "ies"})`),
        );
      }
    }
    return snapshot;
  }

  async submit(prompt: string): Promise<void> {
    if (this.hostFaultStopped) throw new Error("host stopped after a fatal fault");
    const trimmed = prompt.trim();
    const commandId = trimmed.startsWith("/") ? trimmed.slice(1).split(/\s/, 1)[0]! : "";
    if (this.commandBusy && !isBoardWorkflowControl(commandId)) {
      throw new Error("editor submitted while a command is running");
    }
    this.editor.setText("");
    if (trimmed.startsWith("/")) {
      try {
        await this.dispatchSlash(trimmed);
      } catch (error: unknown) {
        this.addTranscriptChild(errorNotice(`${trimmed} failed: ${errorMessage(error)}`));
      }
      return;
    }
    if (trimmed.startsWith("$")) {
      try {
        await this.submitSkillMention(trimmed);
      } catch (error: unknown) {
        this.addTranscriptChild(errorNotice(`${trimmed} failed: ${errorMessage(error)}`));
      }
      return;
    }
    if (trimmed.length === 0) return;

    // `@qN <answer>` addresses a parked non-blocking question. It must win
    // over `@path` resolution, or a bare number would be looked up as a
    // filename mention.
    const questionAnswer = parseQuestionAnswerPrefix(trimmed);
    if (questionAnswer !== undefined) {
      const question = this.questions.get(questionAnswer.questionId);
      if (question === undefined) {
        this.addTranscriptChild(
          errorNotice(`${questionAnswer.questionId.replace("question-", "@q")} matches no pending question`),
        );
        return;
      }
      const response = answerFromText(question.kind, questionAnswer.text, question.options);
      if (response === undefined) {
        this.addTranscriptChild(
          systemNotice(
            `${question.short_id || question.id} wants ${answerShapeHint(question.kind, question.options)} — e.g. @q${question.id.replace("question-", "")} <value>, or /answer ${question.short_id || question.id}`,
          ),
        );
        return;
      }
      await this.answerQuestion(questionAnswer.questionId, response, trimmed);
      return;
    }

    const app = this.requireApp();
    const { images, paths } = await this.resolveImageMentions(app, trimmed);
    await this.submitApplicationInput(
      app,
      trimmed,
      trimmed,
      new UserMessage(trimmed, paths),
      images,
    );
  }

  /**
   * `@path` image mentions become inline attachments, gated on the active
   * model's `image_in` capability: an image-incapable model attaches nothing
   * and gets a visible warning (Codex-style attach-time gate) instead of a
   * request the encoder must downgrade. Resolution problems are warnings,
   * never submit failures — the text mention always goes out.
   */
  private async resolveImageMentions(
    app: CetasApplication,
    prompt: string,
  ): Promise<{ images: ImageAttachment[]; paths: string[] }> {
    if (!hasImageMention(prompt)) return { images: [], paths: [] };
    if (!app.supportsImageInput()) {
      this.addTranscriptChild(
        systemNotice(
          "⚠ the active model does not accept image input; @image mentions were not attached (switch with /model)",
        ),
      );
      return { images: [], paths: [] };
    }
    const resolution = await resolveImageAttachments(prompt, this.cwd, () =>
      app.listWorkspaceFiles(),
    );
    for (const warning of resolution.warnings) {
      this.addTranscriptChild(systemNotice(`⚠ ${warning}`));
    }
    return { images: resolution.attachments, paths: resolution.paths };
  }

  /**
   * Submit through the application's atomic admission boundary. Renderer
   * state never decides whether this is a fresh turn or a follow-up.
   */
  private async submitApplicationInput(
    app: CetasApplication,
    prompt: string,
    displayPrompt: string,
    echo: Component,
    images: readonly ImageAttachment[] = [],
    prefixEcho: readonly Component[] = [],
  ): Promise<void> {
    const terminationBefore = this.terminationNotices;
    let submission: UserInputSubmission;
    try {
      submission = await app.submitUserInput(
        prompt,
        this.sessionId,
        images.length > 0 ? images : undefined,
      );
    } catch (error: unknown) {
      const message = error instanceof Error ? error.message : String(error);
      this.addTranscriptChild(errorNotice(message));
      this.tui.requestRender();
      return;
    }

    if (submission.kind === "full") {
      this.addTranscriptChild(
        errorNotice("follow-up queue is full (64); wait for the turn to finish"),
      );
      return;
    }
    this.welcomeHeader.compact = true;
    for (const component of prefixEcho) this.addTranscriptChild(component);
    if (submission.kind === "queued") {
      const bubble = new QueuedUserMessage(displayPrompt);
      this.queuedPrompts.push(bubble);
      // The host-local queue id is stable across delivery attempts: the
      // application settles its terminal "undelivered" verdict on it. A
      // queued input is delivered serially, as its own new turn, so the
      // bubble is promoted by that turn's TurnStarted.
      this.queuedPromptById.set(submission.id, bubble);
      this.addTranscriptChild(bubble);
      return;
    }

    this.addTranscriptChild(echo);
    try {
      await submission.completion;
    } catch (error: unknown) {
      if (isAbortError(error)) {
        if (this.terminationNotices === terminationBefore) {
          this.terminationNotices += 1;
          this.addTranscriptChild(systemNotice("⏹ interrupted"));
        }
      } else {
        const message = error instanceof Error ? error.message : String(error);
        this.addTranscriptChild(errorNotice(message));
      }
      this.tui.requestRender();
    } finally {
      // Queued bubbles are deliberately left alone: the application owns the
      // pending queue now and re-delivers them (as follow-ups or as the next
      // fresh turn), so only its terminal "undelivered" verdict may settle
      // one. Marking them here would claim a non-delivery that never happened.
      this.tui.requestRender();
    }
  }

  /**
   * User-requested interrupt (Ctrl+C / SIGINT): the first press arms a short
   * confirmation window, the second exits. While a shutdown drain is already
   * pending, another interrupt keeps the existing force-exit escalation.
   */
  requestExitInterrupt(): void {
    if (this.hostFaultStopped) return;
    if (this.shutdownPromise !== undefined) {
      this.clearExitConfirm();
      this.requestShutdown(0);
      return;
    }
    const now = Date.now();
    if (this.exitConfirmAt !== undefined && now - this.exitConfirmAt <= EXIT_CONFIRM_WINDOW_MS) {
      this.clearExitConfirm();
      this.requestShutdown(0);
      return;
    }
    this.exitConfirmAt = now;
    if (this.exitConfirmTimer !== undefined) clearTimeout(this.exitConfirmTimer);
    this.exitConfirmTimer = setTimeout(() => {
      this.exitConfirmTimer = undefined;
      if (this.exitConfirmAt === undefined) return;
      this.exitConfirmAt = undefined;
      if (this.exitConfirmStatusShown) {
        this.exitConfirmStatusShown = false;
        if (!this.commandBusy) this.clearCommandStatus();
      }
    }, EXIT_CONFIRM_WINDOW_MS);
    this.exitConfirmTimer.unref?.();
    if (this.tui instanceof TuiAltScreen) {
      this.tui.flash(t("status.exit_confirm"), EXIT_CONFIRM_WINDOW_MS);
    } else if (!this.commandBusy) {
      this.setCommandStatus(t("status.exit_confirm"));
      this.exitConfirmStatusShown = true;
    }
  }

  private clearExitConfirm(): void {
    if (this.exitConfirmTimer !== undefined) {
      clearTimeout(this.exitConfirmTimer);
      this.exitConfirmTimer = undefined;
    }
    this.exitConfirmAt = undefined;
    if (this.exitConfirmStatusShown) {
      this.exitConfirmStatusShown = false;
      if (!this.commandBusy) this.clearCommandStatus();
    }
  }

  private printFarewell(): void {
    if (this.farewellPrinted) return;
    this.farewellPrinted = true;
    process.stdout.write(formatFarewell(this.sessionId) + "\n");
  }

  /**
   * Begin (or escalate) process shutdown. The first request drains
   * gracefully under a watchdog; while that drain is still pending, any
   * further request — a second Ctrl+C, another `/exit` — exits immediately.
   * A shutdown whose promises never settle must still end the process.
   */
  requestShutdown(code = 0): void {
    if (this.hostFaultStopped) return;
    this.clearExitConfirm();
    if (this.shutdownPromise === undefined) {
      this.armForceExitWatchdog(code);
      void this.shutdown().then(
        () => this.deliverExit(code),
        (error: unknown) => {
          console.error("cetas-js shutdown failed", error);
          this.deliverExit(1);
        },
      );
      return;
    }
    this.forceExit(code, "forced by repeated interrupt");
  }

  private armForceExitWatchdog(code: number): void {
    this.forceExitTimer = setTimeout(() => {
      this.forceExitTimer = undefined;
      this.forceExit(code, "shutdown timed out");
    }, this.forceExitDelayMs);
    this.forceExitTimer.unref?.();
  }

  private clearForceExitWatchdog(): void {
    if (this.forceExitTimer !== undefined) {
      clearTimeout(this.forceExitTimer);
      this.forceExitTimer = undefined;
    }
  }

  /** Best-effort teardown followed by the exit hook; runs at most once. */
  private forceExit(code: number, reason: string): void {
    this.programStatusStopping = true;
    this.publishProgramStatus();
    this.clearForceExitWatchdog();
    if (this.exitDelivered) return;
    this.exitDelivered = true;
    const bestEffort = (step: () => void) => {
      try {
        step();
      } catch {
        // A broken surface must not block the exit it is delaying.
      }
    };
    bestEffort(() => this.uiRequestBar.cancel());
    bestEffort(() => this.commands.cancel());
    bestEffort(() => this.modelPicker.hide());
    bestEffort(() => this.oauthOverlay.hide());
    bestEffort(() => this.authPromptOverlay.hide());
    bestEffort(() => this.skillsOverlay.hide());
    bestEffort(() => this.rewindOverlay.hide());
    bestEffort(() => this.updateOverlay.hide());
    bestEffort(() => this.messageDialog.hide());
    bestEffort(() => this.selectionDialog.hide());
    bestEffort(() => this.uiRenderHost.dispose());
    if (this.started) bestEffort(() => this.tui.stop({ preserveScreen: this.tui instanceof TuiAltScreen }));
    if (this.pendingUpdateHandoff === undefined) this.printFarewell();
    console.error(`cetas: ${reason} — exiting now`);
    this.exit(code);
  }

  private deliverExit(code: number): void {
    if (this.exitDelivered) return;
    this.exitDelivered = true;
    if (this.pendingUpdateHandoff === undefined) this.printFarewell();
    this.exit(code);
  }

  /**
   * Single funnel for every process exit. A pending update handoff replaces
   * the host exit hook: the TUI is already torn down, so the install child
   * owns the terminal and exits the process itself.
   */
  private exit(code: number): void {
    const handoff = this.pendingUpdateHandoff;
    if (handoff === undefined) {
      this.onExit(code);
      return;
    }
    this.pendingUpdateHandoff = undefined;
    handoff();
  }

  /** Fatal teardown cannot await Agent shutdown or use a broken output pipe. */
  stopForHostFault(outputBroken: boolean): void {
    if (this.hostFaultStopped) return;
    this.programStatusStopping = true;
    if (!outputBroken) this.publishProgramStatus();
    this.hostFaultStopped = true;
    this.exitDelivered = true;
    this.pendingUpdateHandoff = undefined;
    this.commands.cancel();
    this.clearForceExitWatchdog();
    this.stopSwarmTicker();
    this.statusLoader.stop();
    try {
      this.uiRenderHost.dispose({ requestRender: false });
    } finally {
      if (this.started && !outputBroken) this.tui.stop({ preserveScreen: this.tui instanceof TuiAltScreen });
    }
  }

  /**
   * Surface a benign one-line notice (update availability) in the transcript;
   * muted styling — never rendered as an error.
   */
  surfaceNotice(message: string): void {
    if (this.hostFaultStopped || this.shutdownPromise !== undefined) return;
    this.addTranscriptChild(systemNotice(message));
    this.tui.requestRender();
  }

  async shutdown(): Promise<void> {
    if (this.shutdownPromise !== undefined) return this.shutdownPromise;
    this.programStatusStopping = true;
    this.publishProgramStatus();
    this.shutdownPromise = (async () => {
      this.uiRequestBar.cancel();
      this.commands.cancel();
      this.modelPicker.hide();
      this.oauthOverlay.hide();
      this.authPromptOverlay.hide();
      this.skillsOverlay.hide();
      this.rewindOverlay.hide();
      this.updateOverlay.hide();
      this.messageDialog.hide();
      this.selectionDialog.hide();
      try {
        await closeWorkflowBoards();
        if (this.app !== undefined) await this.app.shutdown();
      } finally {
        this.stopSwarmTicker();
        this.stopQuestionTicker();
        this.statusLoader.stop();
        this.subagents.clear();
        this.wakeups.clear();
        this.questions.clear();
        this.liveDecisions.clear();
        this.wakeupEnvelopesShown.clear();
        this.agentSwarm.clear();
        this.replayedToolRows.clear();
        if (!this.hostFaultStopped) {
          this.uiRenderHost.dispose();
          if (this.started) this.tui.stop({ preserveScreen: this.tui instanceof TuiAltScreen });
        }
        // The graceful drain finished; the force-exit watchdog is no longer
        // wanted (requestShutdown armed it before starting this drain).
        this.clearForceExitWatchdog();
      }
    })();
    return this.shutdownPromise;
  }

  handleSnapshot(snapshot: AppSnapshot): void {
    if (this.hostFaultStopped) return;
    this.welcomeSnapshot = snapshot;
    const previousState = this.renderedAppState;
    this.renderedAppState = snapshot.state;
    if (
      snapshot.state === "running" &&
      previousState !== "running" &&
      !this.commandBusy
    ) {
      this.setTurnStatus("working", "starting");
    } else if (
      snapshot.state !== "running" &&
      previousState === "running" &&
      !this.commandBusy
    ) {
      this.setTurnStatus("idle");
    }
    this.setupStatus.clear();
    if (snapshot.state === "needs_setup" && this.welcomeHeader.compact) {
      this.setupStatus.addChild(
        new Text(
            theme.warning("⚠ setup required") +
            theme.muted(" — use /model or /login [provider] [method]"),
          1,
          0,
        ),
      );
      this.ensureSetupNotice(snapshot.error);
    } else if (snapshot.state === "needs_setup" && snapshot.error !== undefined) {
      // The welcome card owns the first-run guidance; genuine failures still
      // belong in the transcript rather than disappearing behind branding.
      this.ensureSetupNotice(snapshot.error);
    }
    // Extension command shortcuts only exist after app.start() composed the
    // agent — attachApplication ran too early to see them.
    if (snapshot.state === "ready") this.refreshCommandShortcuts();
    this.publishProgramStatus();
    this.tui.requestRender();
  }

  /**
   * Generic command shortcuts: any extension command that declares a pi-tui
   * key id (e.g. ext-plan's "shift+tab") becomes a live keybinding. Invisible
   * defs qualify on purpose: pi shortcuts register as shortcut-only entries
   * that must never surface in command lists but still need their key.
   */
  private refreshCommandShortcuts(): void {
    this.commandShortcuts = (this.app?.listCommands() ?? [])
      .filter((descriptor) => descriptor.shortcut !== undefined)
      .map((descriptor) => ({
        keyId: descriptor.shortcut as KeyId,
        command: `/${descriptor.id}`,
      }));
  }

  /**
   * Report one coarse, terminal-owned application status through OSC 7501.
   * The full Subagent/Wakeup/observer state remains in Cetas' own Header.
   * ProcessTerminal negotiates support, so this is a no-op in unsupported PTYs.
   * Test/embedder terminals may not implement the new optional capability.
   */
  private publishProgramStatus(): void {
    const terminal = this.tui.terminal;
    if (typeof terminal.setProgramStatus !== "function") return;
    const status: ProgramStatus = projectProgramStatus({
      appState: this.renderedAppState,
      operationBusy: this.operationBusy,
      commandBusy: this.commandBusy,
      turnActive: this.turnStatusMessage !== undefined,
      pendingQuestions: this.pendingUiRequests,
      pendingAuth: this.pendingAuthRequests,
      boardPresence: this.boardActivities.presence(),
      stopping: this.programStatusStopping || this.hostFaultStopped,
    });
    const key = JSON.stringify(status);
    if (key === this.lastProgramStatus) return;
    // Diagnostic output must never make an otherwise healthy Agent fail.
    try {
      terminal.setProgramStatus(status);
      this.lastProgramStatus = key;
    } catch {
      // Broken/partial terminals are outside the Agent's failure domain.
    }
  }

  private handleUiRequestWithStatus(eventJson: string): Promise<string> {
    const kind = classifyRequestStatus(eventJson);
    this.pendingUiRequests += 1;
    if (kind === "auth") this.pendingAuthRequests += 1;
    this.publishProgramStatus();
    let result: Promise<string>;
    try {
      result = this.handleUiRequest(eventJson);
    } catch (error: unknown) {
      result = Promise.reject(error);
    }
    return Promise.resolve(result).finally(() => {
      this.pendingUiRequests -= 1;
      if (kind === "auth") this.pendingAuthRequests -= 1;
      this.publishProgramStatus();
    });
  }

  /** Reuse the extension-provided metrics; host owns visual hierarchy. */
  private statusbarDashboardContext(): StatusbarDashboardContext {
    // Git HEAD is read only at a low cadence, never for every stream token.
    const now = Date.now();
    if (now - this.lastBranchCheck >= 5_000 || this.lastBranchCheck === 0) {
      this.cachedGitBranch = readWorkspaceGitBranch(this.cwd);
      this.lastBranchCheck = now || 1;
    }
    const running = this.subagents.running(this.sessionId);
    return {
      branch: this.cachedGitBranch,
      contextValue: this.sessionContext.get(this.sessionId),
      status: this.pendingAuthRequests > 0 ? t("status.waiting_auth_short")
        : this.pendingUiRequests > 0 ? t("status.waiting_reply")
          : this.operationBusy || this.commandBusy || this.renderedAppState === "running" ? t("status.working")
            : this.renderedAppState === "needs_setup" ? t("status.setup_required") : t("status.ready"),
      activeAgents: running.length,
      awaitingReplies: running.reduce((count, agent) => count + agent.questions.length, this.pendingUiRequests),
      pendingUserQuestions: this.questions.pendingFor(this.sessionId).length,
    };
  }

  private get operationBusy(): boolean {
    const operation = this.app?.operationSnapshot;
    return operation?.busy === true || operation?.compactPending === true;
  }

  private requireApp(): CetasApplication {
    if (this.app === undefined) throw new Error("cetas application is not attached");
    return this.app;
  }

  private addTranscriptChild(component: Component): void {
    this.transcript.addChild(component);
    this.transcriptSearch.clear();
    this.activeSearchHit = -1;
    this.virtualTranscript?.clearSearchHighlight();
    this.tui.requestRender();
  }

  private ensureSetupNotice(error?: string): void {
    if (this.setupNoticeShown && error === undefined) return;
    if (!this.setupNoticeShown) {
      this.addTranscriptChild(
        systemNotice(
          t("notice.no_provider"),
        ),
      );
      this.setupNoticeShown = true;
    }
    if (error !== undefined && error !== this.setupErrorShown) {
      this.addTranscriptChild(errorNotice(`provider setup: ${error}`));
      this.setupErrorShown = error;
    }
  }

  private setTurnStatus(
    kind: "working" | "retry" | "compaction" | "idle",
    message?: string,
  ): void {
    if (kind === "idle") {
      this.turnStatusMessage = undefined;
      if (!this.commandBusy) {
        this.statusWrapper.clear();
        this.statusLoader.stop();
      }
    } else {
      this.turnStatusMessage = message ?? "working";
      this.statusLoader.setMessage(message ?? "working");
      this.statusLoader.start();
      this.statusWrapper.clear();
      this.statusWrapper.addChild(this.statusLoader);
    }
    this.publishProgramStatus();
    this.tui.requestRender();
  }

  private setCommandStatus(message: string): void {
    this.publishProgramStatus();
    this.statusLoader.setMessage(message);
    this.statusLoader.start();
    this.statusWrapper.clear();
    this.statusWrapper.addChild(this.statusLoader);
    this.tui.requestRender();
  }

  private clearCommandStatus(): void {
    this.publishProgramStatus();
    // The command is over; its label must not outlive it. While an operation
    // is still running, the shared spinner returns to the turn's status; only
    // a settled app clears the line entirely.
    if (this.operationBusy) {
      const restore = this.turnStatusMessage ?? "working";
      this.statusLoader.setMessage(restore);
      this.statusLoader.start();
      this.statusWrapper.clear();
      this.statusWrapper.addChild(this.statusLoader);
      this.tui.requestRender();
      return;
    }
    this.statusWrapper.clear();
    this.statusLoader.stop();
    this.tui.requestRender();
  }

  private canRefreshSubagentRow(row: ToolRow): boolean {
    if (!(this.tui instanceof TuiMainScreen) || this.tui.hasOverlay()) return false;
    const { columns: width, rows: height } = this.tui.terminal;
    const painted = this.tui.captureRenderState();
    if (painted.previousLines.length === 0) return true;
    if (painted.previousWidth !== width || painted.previousHeight !== height) return false;
    const prefix: string[] = [];
    let mounted = false;
    for (const root of this.tui.children) {
      if (root !== this.transcript) {
        prefix.push(...root.render(width));
        continue;
      }
      for (const child of this.transcript.children) {
        if (child === row) {
          mounted = true;
          break;
        }
        prefix.push(...child.render(width));
      }
      break;
    }
    if (!mounted || prefix.length < painted.previousViewportTop) return false;
    const cached = row.render(width);
    if (prefix.length + cached.length > painted.previousViewportTop + height) return false;
    // The row sits fully inside the previous viewport: an in-place content
    // refresh stays incremental. Content equality is deliberately NOT
    // required — a changed tail/tool is exactly what we are refreshing.
    return true;
  }

  private handleObserverEvent(eventJson: string, parsed?: { readonly value: unknown }): void {
    if (this.shutdownPromise !== undefined) return;
    const value = parsed === undefined ? parseObserverJson(eventJson) : parsed.value;
    if (this.handleOperationLifecycleEvent(value)) return;
    const outcome = parseObserverEventLenient(value);
    if ("skipped" in outcome) {
      this.noteDegradedEvent(outcome.skipped);
      return;
    }
    const event = outcome.event;
    if (event.type === "bunraku_call") {
      // Known and structured: the transcript already shows the enclosing
      // run_code row with its outcome, and per-nested-call rows would only
      // spam it. Flow rendering over these envelopes belongs to scena.
      return;
    }
    if (event.type === "turn_started") {
      this.skippedBridgeEvents = 0;
      this.skippedEventsNoticed = false;
      this.promoteQueuedPrompt();
    }
    if (event.type === "message_applied") {
      // Delivery facts are host bookkeeping: cetas delivers queued input
      // serially, as a fresh turn, so its bubble is promoted by that turn's
      // TurnStarted instead. The receipt names an Agent-side command id the
      // host-local bubble map never carries; unknown ids are ignored.
      if (event.delivery === "turn") this.applyDeliveredPrompt(event.command_id);
      return;
    }
    if (event.type === "message_undelivered") {
      // The application owns the pending queue and synthesizes exactly one
      // terminal verdict, keyed by the host-local queue id after the retry
      // budget was exhausted.
      this.markUndeliveredPrompt(event.command_id, event.reason);
      return;
    }
    if (event.type === "custom") {
      const core = parseCoreCustom(event.source, event.label, event.data);
      if (core.kind === "malformed") {
        // A matched core source with a contract-violating payload is a
        // version-skew fact, not a foreign custom: degrade visibly.
        this.noteDegradedEvent(core.reason);
        return;
      }
      if (core.kind !== "foreign") {
        // Core projection events are bookkeeping with dedicated surfaces;
        // the generic `· source/label` notice would only spam the transcript.
        this.handleCoreCustom(core);
        return;
      }
    }
    if (event.type === "custom" && this.commandBusy) {
      this.oauthOverlay.notify(event);
    }
    let routed = event;
    if (
      event.type === "turn_failed" &&
      this.app?.operationSnapshot.phase === "cancelling"
    ) {
      this.terminationNotices += 1;
      this.addTranscriptChild(systemNotice("⏹ interrupted"));
      routed = { type: "turn_completed" };
    }
    this.router.handleEvent(routed);
  }

  private swarmTicker: ReturnType<typeof setInterval> | undefined;

  /**
   * One frozen core projection custom (operation/wakeup/tasks/decision).
   * `posoco.operation` is the application layer's authority — the shell
   * renders nothing for it. Wakeup tickets drive the ambient header plus a
   * single environment notice per executing envelope; task receipts feed
   * the pending-delivery count; only decision failures render (successes
   * never spam the transcript).
   */
  private handleCoreCustom(core: CoreCustomParse): void {
    switch (core.kind) {
      case "operation":
        return;
      case "wakeup": {
        if (!this.wakeups.apply(core.event)) return;
        if (
          core.event.state === "executing" &&
          core.event.envelope !== undefined &&
          !this.wakeupEnvelopesShown.has(core.event.ticket_id)
        ) {
          this.wakeupEnvelopesShown.add(core.event.ticket_id);
          this.addTranscriptChild(
            systemNotice(
              `◌ wakeup envelope — environment signal · ${oneLineBound(core.event.envelope)}`,
            ),
          );
        }
        this.refreshSwarmLine();
        return;
      }
      case "task":
        // Attribution uses the receipt's own session (frozen schema), never
        // the shell's current session: a receipt for another session must
        // not leak into this session's waiting count.
        if (this.subagents.noteOutcomeReady(core.event.task_id, core.event.session)) {
          this.refreshSwarmLine();
        }
        return;
      case "decision": {
        if (core.event.label === "started") {
          // A bounded set prevents stalled observer hooks retaining unbounded
          // IDs. Completed decisions are removed rather than logged as live.
          if (this.liveDecisions.size >= 64 && !this.liveDecisions.has(core.event.call_id)) {
            const oldest = this.liveDecisions.values().next().value;
            if (oldest !== undefined) this.liveDecisions.delete(oldest);
          }
          this.liveDecisions.add(core.event.call_id);
        } else {
          this.liveDecisions.delete(core.event.call_id);
        }
        this.refreshSwarmLine();
        if (core.event.label === "failed") {
          this.addTranscriptChild(
            errorNotice(`⚠ decision failed (${decisionFailureDiagnostic(core.event)})`),
          );
        }
        return;
      }
    }
  }

  private handleSubagentEvent(ev: CetasEvent & { type: "subagent_event" }): void {
    if (!this.subagents.apply(ev, this.sessionId)) return;
    const activity = this.subagents.get(ev.child_session);
    if (activity?.owner_session === this.sessionId && activity.background !== true) {
      if (this.router.refreshSubagentRow(activity.parent_call)) this.tui.requestRender();
    }
    // Background children are SILENT in the transcript: live state lives in
    // the header above the input, and the result reaches the conversation
    // through the task-outcome envelope on the next ordinary turn. Never
    // scroll transcript rows for background bookkeeping.
    this.refreshSwarmLine();
    this.ensureSwarmTicker();
  }

  /**
   * Non-blocking ask facts (`notify_user`). Like subagent events these are
   * host display state only: the question text never enters the model
   * context, and an answer reaches it through the extension's envelope.
   * Only the answered id is removed; other pending questions stay owed.
   */
  private handleQuestionEvent(ev: CetasEvent & { type: "question_event" }): void {
    if (!this.questions.apply(ev.label, ev.data, this.sessionId)) return;
    this.refreshSwarmLine();
    this.refreshQuestionTicker();
  }

  /**
   * Re-render while a parked question can still expire on screen. The ask
   * itself never blocks the turn, so nothing else would repaint the header.
   * Only an answer to that exact id removes the card; ordinary input leaves
   * every pending question in place.
   */
  private refreshQuestionTicker(): void {
    if (this.shutdownPromise !== undefined) return;
    if (this.questions.pendingFor(this.sessionId).length === 0) {
      this.stopQuestionTicker();
      return;
    }
    if (this.questionTicker !== undefined) return;
    this.questionTicker = setInterval(() => {
      const expired = this.questions.expire();
      for (const id of expired) {
        this.addTranscriptChild(
          systemNotice(`⌛ ${id.replace("question-", "@q")} expired before an answer arrived`),
        );
      }
      this.refreshSwarmLine();
      this.refreshQuestionTicker();
    }, 1000);
  }

  private stopQuestionTicker(): void {
    if (this.questionTicker === undefined) return;
    clearInterval(this.questionTicker);
    this.questionTicker = undefined;
  }

  private ensureSwarmTicker(): void {
    if (
      this.shutdownPromise !== undefined ||
      (this.subagents.running(this.sessionId).length === 0 &&
        this.boardActivities.running().length === 0)
    ) {
      this.stopSwarmTicker();
      return;
    }
    if (this.swarmTicker !== undefined) return;
    this.swarmTicker = setInterval(() => {
      this.refreshSwarmLine();
      if (this.router.refreshRunningSubagents() > 0) this.tui.requestRender();
      this.ensureSwarmTicker();
    }, 1000);
  }

  private stopSwarmTicker(): void {
    if (this.swarmTicker === undefined) return;
    clearInterval(this.swarmTicker);
    this.swarmTicker = undefined;
  }

  /**
   * Answer one parked question by id (`/answer`, `@qN`): submit the human's
   * reply as ordinary input (the app decides queued follow-up vs new turn)
   * and tell the extension which question it answers, so the next model
   * call carries the `[question-reply …]` envelope. A refused reply must
   * not look delivered — the store settles it locally, since the extension
   * fires no event for a refusal.
   */
  private async answerQuestion(
    questionId: string,
    response: QuestionAnswerResponse,
    echo: string,
  ): Promise<void> {
    const question = this.questions.get(questionId);
    if (question === undefined) {
      this.addTranscriptChild(
        errorNotice(`question ${questionId.replace("question-", "@q")} is no longer pending`),
      );
      return;
    }
    try {
      const accepted = await this.requireApp().answerQuestion(
        questionId,
        response,
        echo,
        this.sessionId,
      );
      if (!accepted) {
        this.addTranscriptChild(
          errorNotice(
            `answer refused: question ${questionId.replace("question-", "@q")} expired or was already answered`,
          ),
        );
        // The extension fires no event for a refusal; settle locally so the
        // card does not linger until the deadline.
        this.questions.apply(
          "question_answered",
          {
            question_id: questionId,
            short_id: question.short_id,
            origin_call: question.origin_call,
            question: question.text,
            kind: question.kind,
            options: question.options,
            asked_at: question.asked_at,
            deadline_at: question.deadline_at,
          },
          this.sessionId,
        );
        this.refreshSwarmLine();
        this.refreshQuestionTicker();
        return;
      }
      // Accepted: the extension's own question_answered event clears the
      // card; nothing local to fold.
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`answer failed: ${errorMessage(error)}`));
    }
  }

  private applyTerminalColors(colors: import("@earendil-works/pi-tui").TerminalColors): void {
    if (this.hostFaultStopped || this.shutdownPromise !== undefined) return;
    configureTerminalTheme(colors);
    this.terminalActivityStyle = createTerminalActivityStyle(colors);
    if (this.editor instanceof AboveAutocompleteEditor) this.editor.setTerminalColors(colors);
    this.refreshSwarmLine();
    // OSC replies arrive after startup; repaint transcript boxes and Markdown
    // in place so previously rendered rows also follow the terminal palette.
    this.tui.requestRender(true);
  }

  private liveActivitiesSource(): LiveActivitiesSource {
    const records = this.subagents.running(this.sessionId);
    const boardActivities = this.boardActivities.running();
    const wakeups = this.wakeups.executing(this.sessionId);
    const resultsWaiting = this.subagents.resultsWaiting(this.sessionId);
    const userQuestions = this.questions.pendingFor(this.sessionId);
    const width = this.tui.terminal.columns;
    // The expensive chrome height estimation is unnecessary when the live
    // window is empty. Both statusbar and editor retain their existing layout.
    if (
      records.length === 0 && boardActivities.length === 0 &&
      wakeups.length === 0 && resultsWaiting === 0 &&
      this.liveDecisions.size === 0 && userQuestions.length === 0
    ) {
      return {
        records, boardActivities, wakeups, resultsWaiting,
        activeDecisions: 0, now: Date.now(),
      };
    }
    const chrome = [
      this.statusWrapper, this.setupStatus, this.extensionStatus,
      this.extensionWidgets, this.askRegion, this.editor, this.statusBarMount,
    ];
    return {
      records, boardActivities, wakeups, resultsWaiting,
      activeDecisions: this.liveDecisions.size,
      userQuestions,
      now: Date.now(), height: this.tui.terminal.rows,
      bottomReserve: 4 + chrome.reduce((rows, component) => rows + component.render(width).length, 0),
    };
  }

  private refreshSwarmLine(): void {
    const lines = renderLiveActivities(
      projectLiveActivities(this.liveActivitiesSource()), this.tui.terminal.columns,
      this.terminalActivityStyle ?? defaultActivityStyle,
    );
    if (lines.length === this.swarmLines.length && lines.every((line, i) => line === this.swarmLines[i])) return;
    this.swarmLines = lines;
    this.tui.requestRender();
  }

  private refreshSessionSubagents(): void {
    this.replayedToolRows.clear();
    this.liveDecisions.clear();
    this.refreshSwarmLine();
    this.ensureSwarmTicker();
  }

  /**
   * Wire operation-lifecycle events (context state, compact progress,
   * operation finalize) the TS event union may not know yet. They must render
   * here instead of degrading to "skipped event" notices — they are the
   * user-visible compact feedback and the single finalize display. Returns
   * true when the bytes carried one of these tags.
   */
  private handleOperationLifecycleEvent(parsed: unknown): boolean {
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return false;
    }
    const event = parsed as Record<string, unknown>;
    const text = (key: string): string =>
      typeof event[key] === "string" ? (event[key] as string) : "";
    switch (event.type) {
      case "context_state": {
        const state = event.state;
        if (typeof state !== "object" || state === null || Array.isArray(state)) return true;
        const record = state as Record<string, unknown>;
        const sessionId = record.session_id;
        if (typeof sessionId !== "string" || sessionId.length === 0) return true;
        const value = contextOccupancy(state);
        if (value === undefined) return true;
        // Use the core reading only when no status extension provides ctx.
        // Index by session to avoid carrying occupancy into a new session.
        this.sessionContext.delete(sessionId);
        this.sessionContext.set(sessionId, value);
        if (this.sessionContext.size > 64) {
          this.sessionContext.delete(this.sessionContext.keys().next().value!);
        }
        if (sessionId === this.sessionId) this.tui.requestRender();
        return true;
      }
      case "compact_started":
        this.setTurnStatus("compaction", `compacting (${text("trigger")})`);
        return true;
      case "compact_finished": {
        const messages = event.messages_after;
        const count = typeof messages === "number" ? `${messages}` : "?";
        this.addTranscriptChild(
          systemNotice(`context compacted (${text("mode")}, ${count} messages)`),
        );
        return true;
      }
      case "operation_finalized": {
        this.finalizedOperations += 1;
        const operation = text("operation") || "operation";
        const outcome = text("outcome");
        if (outcome === "cancelled") {
          this.terminationNotices += 1;
          this.addTranscriptChild(systemNotice(`⏹ ${operation} interrupted`));
        } else if (outcome === "failed") {
          this.addTranscriptChild(errorNotice(`${operation} failed: ${text("detail")}`));
        }
        return true;
      }
      default:
        return false;
    }
  }

  /**
   * Visible degradation for bridge bytes we cannot parse (version skew, bad
   * payload) and for degraded extension UI callbacks: at most one transcript
   * notice renders per turn window so a skewed bundle cannot flood the UI,
   * and NOTHING is ever written to the raw console — stray stderr lines
   * corrupt pi-tui's frame sync and can push the input area off screen.
   * The callback must never throw across the FFI.
   */
  private noteDegradedEvent(reason: string): void {
    this.skippedBridgeEvents += 1;
    if (this.skippedEventsNoticed) return;
    this.skippedEventsNoticed = true;
    const count = this.skippedBridgeEvents;
    this.addTranscriptChild(
      errorNotice(
        `⚠ dropped ${count} degraded UI event${count === 1 ? "" : "s"} (last: ${reason})`,
      ),
    );
  }

  /** A drained follow-up's turn is starting: restyle the oldest queued bubble. */
  private promoteQueuedPrompt(): void {
    const bubble = this.queuedPrompts.shift();
    if (bubble === undefined) return;
    this.forgetQueuedPromptId(bubble);
    bubble.promote();
    this.tui.requestRender();
  }

  /**
   * One `message_applied` receipt (posoco 0.24). A receipt means the message
   * is in the transcript now, so a matching bubble becomes a normal user row.
   * Serial delivery never registers an Agent command id on a bubble, so this
   * is a no-op for this host; unknown ids are ignored by contract.
   */
  private applyDeliveredPrompt(commandId: string): void {
    const bubble = this.queuedPromptById.get(commandId);
    if (bubble === undefined) return;
    this.forgetQueuedPromptId(bubble);
    bubble.markApplied();
    this.tui.requestRender();
  }

  /**
   * A terminal `message_undelivered` verdict from the application: the retry
   * budget is exhausted, so the bubble says the text was not delivered. The
   * application only synthesizes this verdict when it really is final. The
   * bubble leaves the host indexes, so no later TurnStarted can promote it
   * into a fake "sent".
   */
  private markUndeliveredPrompt(commandId: string, reason: string): void {
    const bubble = this.queuedPromptById.get(commandId);
    if (bubble === undefined) return;
    this.forgetQueuedPromptId(bubble);
    const index = this.queuedPrompts.indexOf(bubble);
    if (index >= 0) this.queuedPrompts.splice(index, 1);
    bubble.markUndelivered(reason);
    this.tui.requestRender();
  }

  /** Drop every index entry that points at `bubble` (id and receipt keys). */
  private forgetQueuedPromptId(bubble: QueuedUserMessage): void {
    for (const [key, candidate] of this.queuedPromptById) {
      if (candidate === bubble) this.queuedPromptById.delete(key);
    }
  }

  private handleUiRender(eventJson: string): void {
    createUiRenderCallback(
      this.uiRenderHost,
      () => this.noteDegradedEvent("extension ui_render"),
    )(eventJson);
  }

  private handleUiRequest(eventJson: string): Promise<string> {
    let raw: unknown;
    try {
      raw = JSON.parse(eventJson);
    } catch {
      // Unparseable bytes: the guarded generic callback below answers a
      // malformed_request ui_response instead of throwing across the FFI.
      raw = undefined;
    }
    if (
      typeof raw === "object" &&
      raw !== null &&
      !Array.isArray(raw) &&
      (raw as Record<string, unknown>).type === "auth_prompt"
    ) {
      try {
        return this.authPromptOverlay.request(parseAuthPromptRequest(raw));
      } catch {
        // Malformed auth_prompt bytes must not reject the bridge promise;
        // fall through to the guarded generic ui request path.
      }
    }
    // Plan-review asks wait for the user indefinitely — reading a plan is
    // reading a document, not a tool call; Esc remains the explicit cancel.
    // Every other ask keeps the blanket deadlock guard.
    return createUiRequestCallback(
      this.uiRequestBar,
      (request) => (isPlanReviewRequest(request) ? null : 300_000),
      () => this.noteDegradedEvent("extension ui_request"),
    )(eventJson);
  }

  private registerAutocomplete(): void {
    this.uiRegistry.register("cetas.host", {
      component_keys: [],
      autocomplete: [
        {
          trigger: "/",
          kind: "command",
          spanSpaces: true,
          fetch: (prefix, signal) => {
            if (signal.aborted) return [];
            // "cmd arg-prefix" (after the trigger "/"): complete the
            // argument against the command's declared choices instead of
            // the command name list.
            const spaceIndex = prefix.indexOf(" ");
            if (spaceIndex !== -1) {
              return this.commandArgItems(
                prefix.slice(0, spaceIndex),
                prefix.slice(spaceIndex + 1),
              );
            }
            const local = localSlashAutocompleteItems();
            // Local entries win over extension commands with the same id
            // (the router also contributes /model and /login); without this
            // filter the dropdown lists those commands twice.
            const localIds = new Set(local.map((item) => item.label));
            // Invisible defs (pi shortcut-only entries) stay out of the
            // dropdown; they are reachable via their keybinding, not `/id`.
            const extension = this.requireApp().listCommands()
              .filter((descriptor) => descriptor.visible && !localIds.has(`/${descriptor.id}`))
              .map((descriptor) => ({
                label: `/${descriptor.id}`,
                detail: descriptor.description || descriptor.label,
                insert_text: `/${descriptor.id}`,
              }));
            return [...local, ...extension].filter((item) =>
              item.label.slice(1).startsWith(prefix),
            );
          },
        },
        {
          // `$name` skill mention: candidates come from the composed skills
          // catalog (lazy, cached per process). Enter applies the mention
          // without submitting — the turn only starts on the next Enter.
          trigger: "$",
          kind: "custom",
          fetch: async (prefix, signal) => {
            if (signal.aborted) return [];
            const items = await this.loadSkillsAutocompleteItems();
            return items.filter((item) => item.insert_text.slice(1).startsWith(prefix));
          },
        },
        {
          // `@path` file mention: candidates are the bridge's workspace file
          // index (lazy, TTL-cached), ranked locally per keystroke. The path
          // stays plain text in the submitted prompt — the model opens it with
          // the read tool, guided by the system prompt.
          trigger: "@",
          kind: "file",
          fetch: async (prefix, signal) => {
            if (signal.aborted) return [];
            const entries = await this.loadFileIndex(signal);
            if (signal.aborted) return [];
            return rankFileMentionItems(entries, prefix).map((path) => {
              const isDir = path.endsWith("/");
              return {
                label: path,
                detail: isDir ? "directory" : "",
                insert_text: isDir ? `@${path}` : `@${path} `,
              };
            });
          },
        },
      ],
    });
    // The editor reads the provider's trigger characters once, at
    // setAutocompleteProvider time. Registering the `$` source above changed
    // the trigger set, so re-bind the provider or typing `$` never opens the
    // dropdown (only force/Tab completion would work).
    this.editor.setAutocompleteProvider(this.uiRegistry);
  }

  private handleInput(data: string): { consume?: boolean } | undefined {
    if (this.hostFaultStopped) return { consume: true };
    // Input listeners receive kitty-protocol release events unfiltered (the
    // TUI drops them only for the focused component), and matchesKey cannot
    // tell press from release — so one physical keypress would run this
    // handler twice: a single ESC satisfied the double-press rewind window,
    // and ctrl+t/ctrl+o toggled on and instantly back off. Consume releases:
    // a full press-release cycle counts as one key press.
    if (isKeyRelease(data)) {
      return { consume: true };
    }
    if (matchesKey(data, "ctrl+c")) {
      this.requestExitInterrupt();
      return { consume: true };
    }
    // Interactive overlays must receive their own keyboard events; this
    // listener must not close or consume them.
    // uiRequestBar (permission approval ask) takes keyboard focus too —
    // Up/Down/Enter/ESC must reach its inline panel, otherwise the user is
    // stuck while a turn is parked in .wait().
    if (
      this.uiRequestBar.isActive() ||
      this.modelPicker.isActive ||
      this.oauthOverlay.isActive ||
      this.authPromptOverlay.isActive ||
      this.skillsOverlay.isActive ||
      this.sessionsOverlay.isActive ||
      this.rewindOverlay.isActive ||
      this.updateOverlay.isActive ||
      this.selectionDialog.isActive
    ) {
      return undefined;
    }
    if (this.tui.hasOverlay()) {
      this.tui.hideOverlay();
      return { consume: true };
    }
    // ESC interrupts the active operation: a running turn (mailbox abort plus
    // an immediate in-flight request stop) or an in-flight compact (its own
    // abort controller). compactPending also covers the /compact switch's
    // finalize wait. When both settle, ESC falls through to the idle gesture.
    if (
      matchesKey(data, "escape") &&
      this.app?.interruptActiveTurn() === true
    ) {
      return { consume: true };
    }
    // Idle double-ESC (Gemini semantics): the first press clears a non-empty
    // editor, the second within the window opens the rewind picker. This sits
    // below every overlay check, so an overlay can never race it here.
    if (!this.operationBusy && !this.commandBusy && matchesKey(data, "escape")) {
      const now = Date.now();
      if (this.editor.getText().length > 0) {
        this.editor.setText("");
        this.lastEscapeAt = now;
      } else if (shouldOpenRewindOnEscape(this.lastEscapeAt, now)) {
        this.lastEscapeAt = undefined;
        this.openRewindPicker();
      } else {
        this.lastEscapeAt = now;
      }
      return { consume: true };
    }
    // Global collapse toggles (pi keymap parity): usable in and out of turns,
    // but only after overlays had their chance above. Neither key is bound
    // in pi-tui's editor defaults, so interception shadows no editor behavior.
    if (matchesKey(data, "ctrl+t")) {
      this.toggleThinkingCollapsed();
      return { consume: true };
    }
    if (matchesKey(data, "ctrl+o")) {
      this.toggleToolOutputExpanded();
      return { consume: true };
    }
    // Typing during a turn stays live — keys flow to the focused editor so
    // Enter can queue follow-ups and /permission can switch modes. Only
    // Other commands retain modal occupancy. A Board operation leaves the
    // editor available for its narrow, non-prompting control lane only.
    if (this.commandBusy && !this.workflowCommandActive) return { consume: true };
    // Extension-declared command shortcuts (e.g. shift+tab → /plan).
    if (!this.operationBusy) {
      for (const binding of this.commandShortcuts) {
        if (matchesKey(data, binding.keyId)) {
          void this.invokeCommand(binding.command, "");
          return { consume: true };
        }
      }
    }
    return undefined;
  }

  /** ctrl+t — collapse/expand every finalized thinking block. */
  private toggleThinkingCollapsed(): void {
    for (const child of this.transcript.children) {
      if (child instanceof ThinkingComponent) child.toggleCollapsed();
    }
    this.tui.requestRender();
  }

  /** ctrl+o — collapse/expand every tool row; the state persists. */
  private toggleToolOutputExpanded(): void {
    this.toolOutputExpanded = !this.toolOutputExpanded;
    for (const child of this.transcript.children) {
      if (child instanceof ToolRow) child.setExpanded(this.toolOutputExpanded);
    }
    this.tui.requestRender();
  }

  private async dispatchSlash(input: string): Promise<void> {
    if (input === "/find-next" || input === "/find-prev") {
      this.navigateTranscriptSearch(input === "/find-prev");
      return;
    }
    if (input.startsWith("/find ")) {
      this.findTranscript(input.slice(6));
      return;
    }
    if (input.startsWith("/copyhistory ")) {
      await this.copyTranscriptRange(input.slice(13));
      return;
    }
    const spaceIndex = input.indexOf(" ");
    const command = spaceIndex === -1 ? input : input.slice(0, spaceIndex);
    const rawArgs = spaceIndex === -1 ? "" : input.slice(spaceIndex + 1).trim();

    if (command === "/language") {
      if (!rawArgs) { this.addTranscriptChild(systemNotice(tf("notice.language_current", { locale: getLocale() }))); return; }
      const locale = normalizeLocale(rawArgs);
      if (locale === undefined || rawArgs.split(/\s+/).length !== 1) { this.addTranscriptChild(errorNotice(t("notice.language_invalid"))); return; }
      try { saveLocalePreference(this.home, locale); this.addTranscriptChild(systemNotice(t("notice.language_saved"))); }
      catch (error) { this.addTranscriptChild(errorNotice(tf("notice.language_save_failed", { error: errorMessage(error) }))); }
      return;
    }
    const route = matchLocalSlash(command);
    if (route === undefined) {
      await this.invokeCommand(command, rawArgs);
      return;
    }
    await this.slashHandlers[route.id]?.(rawArgs);
  }

  /**
   * Per-route behavior for the local slash commands, keyed by route id.
   * The arg-empty checks for /model and /skills live here, not in the
   * matcher: "/model <args>" keeps its extension-command path through
   * invokeCommand.
   */
  /**
   * `/answer [@qN] [text]` and `/questions` — answer a parked non-blocking
   * question.
   *
   * No addressable text: open the reply panel above the editor (the same
   * region plan review uses) — one question goes straight there, several
   * first pick through a dialog (Esc leaves them all pending). `@qN` skips
   * the picker. `@qN text` / bare text answers inline without a panel; text
   * that cannot map to the question kind falls back to the panel. The
   * question itself never blocks the turn — it waits in the header until
   * the user chooses to deal with it.
   */
  private async runAnswerCommand(rawArgs: string): Promise<void> {
    const pending = this.questions.pendingFor(this.sessionId);
    if (pending.length === 0) {
      this.addTranscriptChild(systemNotice("no questions are waiting for an answer — /questions lists what the agent asked"));
      return;
    }
    if (this.uiRequestBar.isActive()) {
      this.addTranscriptChild(
        systemNotice("another ask is on screen — answer or cancel it (Esc) first"),
      );
      return;
    }
    let target = pending[0]!;
    let freeText = rawArgs;
    const addressed = parseAnswerArgument(rawArgs);
    if (addressed !== undefined) {
      const match = pending.find((question) => question.id === addressed.questionId);
      if (match === undefined) {
        this.addTranscriptChild(
          errorNotice(`${addressed.questionId.replace("question-", "@q")} matches no pending question — /questions lists them`),
        );
        return;
      }
      target = match;
      freeText = addressed.text;
    } else if (pending.length > 1) {
      const options = pending.map((question, index) => ({
        value: String(index),
        label: `${question.short_id || question.id}  ${oneLineBound(question.text)}`,
        description: describeChoices(question),
      }));
      const picked = await this.selectionDialog.choose<string>({
        title: `pending questions (${pending.length}) — Enter answers, Esc leaves all pending`,
        items: options,
      });
      if (picked === undefined) return;
      target = pending[Number(picked)] ?? target;
    }
    if (freeText.length > 0) {
      const response = answerFromText(target.kind, freeText, target.options);
      if (response !== undefined) {
        await this.answerQuestion(
          target.id,
          response,
          `${target.short_id || target.id}: ${displayAnswer(response, target)}`,
        );
        return;
      }
      this.addTranscriptChild(
        systemNotice(
          `${target.short_id || target.id} wants ${answerShapeHint(target.kind, target.options)}`,
        ),
      );
    }
    await this.openAnswerPanel(target);
  }

  /**
   * Reply box for one parked question, mounted where blocking asks live
   * (directly above the editor). Reuses AskPanel through a synthetic
   * UiRequest: input kinds get a text field, confirm gets Yes/No, select
   * gets the option list — Enter submits, Esc (or a superseding ask)
   * keeps the question pending.
   */
  private async openAnswerPanel(question: PendingQuestion): Promise<void> {
    if (question.kind === "select" && question.options.length === 0) {
      this.addTranscriptChild(
        systemNotice(
          `${question.short_id || question.id} has no options to choose from — reply with /answer ${question.short_id || question.id} <text>`,
        ),
      );
      return;
    }
    const response = await this.uiRequestBar.request(answerRequestFor(question));
    const answer = panelResponseToAnswer(response, question);
    if (answer === undefined) return;
    if (answer === "empty") {
      this.addTranscriptChild(
        systemNotice(
          `empty reply — ${question.short_id || question.id} stays pending`,
        ),
      );
      return;
    }
    await this.answerQuestion(
      question.id,
      answer,
      `${question.short_id || question.id}: ${displayAnswer(answer, question)}`,
    );
  }

  /** Document-source search does not mount offscreen Markdown or tool rows. */  private findTranscript(query: string): void {
    if (!(this.tui instanceof TuiAltScreen) || !this.virtualTranscript) return;
    const matches = this.transcriptSearch.search(this.transcript.children, query);
    this.activeSearchHit = -1;
    this.virtualTranscript.setSearchHighlight(this.transcriptSearch, -1);
    if (!matches.length) {
      this.addTranscriptChild(systemNotice(`No transcript matches for: ${query}`));
      return;
    }
    this.navigateTranscriptSearch(false);
  }

  private navigateTranscriptSearch(reverse: boolean): void {
    if (!this.virtualTranscript) return;
    const next = this.transcriptSearch.next(this.activeSearchHit, reverse);
    if (next < 0) return;
    this.activeSearchHit = next;
    this.virtualTranscript.setSearchHighlight(this.transcriptSearch, next);
    const hit = this.transcriptSearch.matches[next]!;
    this.virtualTranscript.scrollToItem(hit.index);
    this.tui.requestRender();
  }

  /** Copy original transcript blocks; never paint all rows for a clipboard request. */
  private async copyTranscriptRange(raw: string): Promise<void> {
    const match = /^(\d+)(?:\s+(\d+))?$/.exec(raw.trim());
    if (!match) {
      this.addTranscriptChild(systemNotice("Usage: /copyhistory <first> [last] (1-based)"));
      return;
    }
    const first = Number(match[1]) - 1;
    const last = Number(match[2] ?? match[1]) - 1;
    try {
      const text = transcriptTextRange(this.transcript.children, first, last);
      const result = await copyTextToClipboard(text);
      if (result === "unavailable") {
        this.addTranscriptChild(errorNotice(t("ui.clipboard_unavailable")));
        return;
      }
      const action = result === "terminal" ? "Sent to terminal clipboard" : "Copied";
      this.addTranscriptChild(systemNotice(
        `${action} transcript entries ${first + 1}–${last + 1}`,
      ));
    } catch (error) {
      this.addTranscriptChild(errorNotice(`/copyhistory failed: ${String(error)}`));
    }
  }

  private readonly slashHandlers: Readonly<
    Record<string, (rawArgs: string) => Promise<void> | void>
  > = {
    new: () => this.startNewSession(),
    questions: () => this.runAnswerCommand(""),
    answer: (rawArgs) => this.runAnswerCommand(rawArgs),
    sessions: () => this.openSessionsPicker(),
    rewind: () => this.openRewindPicker(),
    resume: () => this.runResumeCommand(),
    exit: () => {
      this.clearExitConfirm();
      this.requestShutdown(0);
    },
    update: () => this.runUpdateCommand(),
    compact: (rawArgs) => this.runCompactCommand(rawArgs),
    manager: () => this.openManagerPicker(),
    ptc: async (rawArgs) => {
      if (rawArgs.length === 0) {
        await this.openPtcPicker();
      } else {
        await this.invokeCommand("/ptc", rawArgs);
      }
    },
    model: async (rawArgs) => {
      if (rawArgs.length === 0) {
        await this.openModelPicker();
        return;
      }
      if (rawArgs.trim() === "quick-pick") {
        await this.openModelPicker("quota");
        return;
      }
      await this.invokeCommand("/model", rawArgs);
    },
    skills: async (rawArgs) => {
      if (rawArgs.length === 0) {
        await this.openSkillsPicker();
        return;
      }
      await this.invokeCommand("/skills", rawArgs);
    },
    login: (rawArgs) => this.openLogin(rawArgs),
    quota: (args) => this.openQuotaOverlay(args),
    status: (rawArgs) => this.runStatusCommand(rawArgs),
    pi: (rawArgs) => this.runPiCommand(rawArgs),
    experimental: () => this.openExperimentalPicker(),
    peer: (rawArgs) => this.runPeerCommand(rawArgs),
    board: (rawArgs) => this.runBoardEntrance(rawArgs),
    "board.stop": () => this.runBoardStop(),
  };

  /** Stable product commands even when the optional extension is disabled. */
  private async ensureWorkflows(): Promise<boolean> {
    if (await workflowsEnabled(this.home)) return true;
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice("Finish the current operation before enabling workflows."));
      return false;
    }
    const choice = await this.authPromptOverlay.request({
      type: "select", message: "Workflows are disabled. Enable the local Board workflow feature?",
      options: [
        { id: "enable", label: "Enable workflows", description: "Keeps provider settings; does not authorize execution" },
        { id: "cancel", label: "Not now", description: "No settings change" },
      ],
    });
    if (choice !== "enable") return false;
    await enableCetasWorkflows(this.home);
    const status = await this.requireApp().refreshSetup();
    if (status.state !== "ready") {
      this.addTranscriptChild(errorNotice("Workflows enabled; configure a provider with /model or restart to compose."));
      return false;
    }
    return true;
  }

  private async runBoardEntrance(rawArgs: string): Promise<void> {
    const action = rawArgs.trim();
    if (action === "stop" || action === "close") {
      await this.runBoardStop();
      return;
    }
    try {
      if (!(await this.ensureWorkflows())) return;
      const app = this.requireApp();
      const address = await openWorkflowBoard(app, {
        onOpen: (url) => this.openBoardUrl?.(url),
        onTicketActivity: (text) => {
          this.addTranscriptChild(systemNotice("Board · " + text));
          this.tui.requestRender();
        },
        onTicketState: (state) => {
          if (this.boardActivities.update(state)) {
            this.refreshSwarmLine();
            this.ensureSwarmTicker();
          }
        },
      });
      // One-time provenance note: it rides the next admitted prompt only, so
      // reopening the Board before that turn cannot duplicate it.
      app.noteBoardActivated();
      this.addTranscriptChild(systemNotice("Board opened: " + address));
      this.addTranscriptChild(systemNotice(
        "Board mode: I can now coordinate your questions and requirements as your Product Owner.",
      ));
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice("/board: " + errorMessage(error)));
    }
  }

  /**
   * Stop every in-process Board presentation. The workflow dashboard is owned
   * by this host; the native BoardExtension, when composed by another product,
   * owns its own listener and is closed through its canonical command.
   */
  private async runBoardStop(): Promise<void> {
    try {
      await closeWorkflowBoards();
      if (this.boardActivities.clear()) {
        this.refreshSwarmLine();
        this.ensureSwarmTicker();
      }
      const app = this.app;
      if (app !== undefined && app.listCommands().some(cmd => cmd.id === "board.close")) {
        await app.invokeCommand("board.close").catch(() => undefined);
      }
      this.addTranscriptChild(systemNotice("All local Board servers stopped."));
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice("/board.stop: " + errorMessage(error)));
    }
  }

  /**
   * /peer — held cross-session mail that only the local human may release.
   *
   * The model's `peer_*` tools have no release operation, so this local
   * command is the only path from the hold queue into the session.
   */
  private async runPeerCommand(rawArgs: string): Promise<void> {
    const [action = "", messageId = ""] = rawArgs.trim().split(/\s+/, 2);
    try {
      const app = this.requireApp();
      if (action === "" || action === "list") {
        const held = await app.heldPeerMail();
        if (held.length === 0) {
          this.addTranscriptChild(systemNotice("No peer mail is held."));
          return;
        }
        const lines = held.map((entry) => {
          const preview = entry.text.replace(/\s+/g, " ").trim();
          return `${entry.messageId} · ${entry.fromName} (${entry.fromSurface})` +
            ` · ${new Date(entry.heldAtMs).toISOString()} · ${entry.reason}\n  ${preview}`;
        });
        this.addTranscriptChild(systemNotice(
          `${held.length} peer message(s) held for release:\n${lines.join("\n")}\n` +
          "Release one with /peer release <id>, or drop it with /peer discard <id>.",
        ));
        return;
      }
      if (messageId === "" || (action !== "release" && action !== "discard")) {
        this.addTranscriptChild(systemNotice("Usage: /peer [list] | /peer release <id> | /peer discard <id>"));
        return;
      }
      this.commandLock.acquire(`peer ${action}`);
      try {
        const acted = action === "release"
          ? await app.releasePeerHeld(messageId)
          : await app.discardPeerHeld(messageId);
        if (!acted) {
          this.addTranscriptChild(errorNotice(
            action === "release"
              ? `No held peer message ${messageId} was released; it is gone or the session refused it.`
              : `No held peer message ${messageId} was discarded.`,
          ));
          return;
        }
        this.addTranscriptChild(systemNotice(
          action === "release"
            ? `Released peer message ${messageId} into this session.`
            : `Discarded held peer message ${messageId}.`,
        ));
      } finally {
        this.commandLock.release();
      }
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/peer: ${errorMessage(error)}`));
    }
  }

  /** /pi — pi package surface management (install/remove/list) via PiCommands. */
  private async runPiCommand(rawArgs: string): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.pi_busy")));
      return;
    }
    this.commandLock.acquire("managing pi packages");
    try {
      const outcome = await this.piCommands.run(rawArgs);
      const text = outcome.lines.join("\n");
      this.addTranscriptChild(outcome.ok ? systemNotice(text) : errorNotice(text));
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/pi failed: ${errorMessage(error)}`));
    } finally {
      this.commandLock.release();
    }
  }

  private async startNewSession(): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.new_busy")));
      return;
    }
    const nextSession = newSessionId();
    this.requireApp().setSession(nextSession);
    this.sessionId = nextSession;
    this.transcript.clear();
      this.virtualTranscript?.reset();
    this.welcomeHeader.compact = false;
    this.tui.terminal.clearScreen();
    this.tui.requestRender(true);
  }

  /**
   * /compact — the app boundary's first-class operation. Mid-turn it is the
   * switch: interrupt the running operation, show the finalize wait, then
   * compact and stay idle. Start/finish/finalize render from the wire
   * operation events; the typed command outcome renders only when the bundle
   * emitted no finalize event for this compact (version-skew fallback).
   */
  private async runResumeCommand(): Promise<void> {
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice("/resume cannot run while another command is active"));
      return;
    }
    if (this.operationBusy) {
      this.addTranscriptChild(
        errorNotice("/resume needs an idle session — wait for the running operation to finish"),
      );
      return;
    }
    this.commandLock.acquire("resuming interrupted turn");
    try {
      await this.requireApp().resumeTurn();
      this.addTranscriptChild(systemNotice("resumed interrupted turn"));
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/resume failed: ${errorMessage(error)}`));
    } finally {
      this.commandLock.release();
    }
  }

  private async runCompactCommand(rawArgs: string): Promise<void> {
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice("/compact cannot run while another command is active"));
      return;
    }
    if (this.operationBusy) {
      this.addTranscriptChild(
        systemNotice("⏸ /compact — waiting for the running operation to finish cleanup"),
      );
    }
    const finalizeBefore = this.finalizedOperations;
    const terminationBefore = this.terminationNotices;
    this.commandLock.acquire("compacting context");
    try {
      const outcome = parseCommandOutcome(
        await this.requireApp().invokeCommand(
          "compact",
          positionalArgsFor("/compact", rawArgs, this.requireApp().listCommands()),
        ),
      );
      if (this.finalizedOperations === finalizeBefore) {
        this.renderCompactOutcome(outcome, terminationBefore);
      }
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/compact failed: ${errorMessage(error)}`));
    } finally {
      this.commandLock.release();
    }
  }

  /** Fallback rendering when no operation_finalized wire event was observed. */
  private renderCompactOutcome(outcome: CommandOutcome, terminationBefore: number): void {
    if (outcome.type === "success") {
      const structured = (outcome.structured ?? {}) as Record<string, unknown>;
      const messages = structured.messages_after;
      const count = typeof messages === "number" ? `${messages}` : "?";
      const mode = typeof structured.mode === "string" ? structured.mode : "?";
      this.addTranscriptChild(systemNotice(`context compacted (${mode}, ${count} messages)`));
      return;
    }
    if (outcome.type === "failure") {
      const structured = (outcome.structured ?? {}) as Record<string, unknown>;
      if (structured.error_kind === "cancelled") {
        if (this.terminationNotices === terminationBefore) {
          this.terminationNotices += 1;
          this.addTranscriptChild(systemNotice("⏹ compact interrupted"));
        }
        return;
      }
      this.addTranscriptChild(errorNotice(`/compact failed: ${outcome.reason ?? "failed"}`));
      return;
    }
    this.addTranscriptChild(systemNotice(`/compact needs input: ${outcome.prompt ?? ""}`));
  }

  /** No-argument /ptc picker; all writes go through the same CommandPort as /ptc on/off. */
  private async openPtcPicker(): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice("/ptc requires an idle application"));
      return;
    }
    const lease = this.commandLock.lease("selecting PTC mode");
    try {
      const status = parseCommandOutcome(
        await this.requireApp().invokeCommand("ptc", JSON.stringify({ action: "status" })),
      );
      if (status.type !== "success") {
        this.renderOutcome(status, "/ptc");
        lease.release();
        return;
      }
      const value = status.structured;
      const current = value !== null && typeof value === "object" && !Array.isArray(value)
        ? (value as Record<string, unknown>).mode
        : undefined;
      const options = [
        { value: "on", label: "PTC Only", description: "Use run_code for scoped native tools" },
        { value: "hybrid", label: "Hybrid", description: "Native tools and run_code (default)" },
        { value: "off", label: "Direct", description: "Use native tools without run_code" },
      ];
      // SelectionDialog starts on its first entry. Put the current mode first
      // so Enter is a harmless no-op until the user actively chooses another.
      const items = [
        ...options.filter(item => item.value === current),
        ...options.filter(item => item.value !== current),
      ];
      this.selectionDialog.open({
        title: "Select PTC mode",
        items,
        onCancel: () => lease.release(),
        onSelect: (selected) => {
          void (async () => {
            try {
              const outcome = parseCommandOutcome(
                await this.requireApp().invokeCommand("ptc", JSON.stringify({ action: selected })),
              );
              this.renderOutcome(outcome, "/ptc");
            } catch (error: unknown) {
              this.addTranscriptChild(errorNotice("/ptc failed: " + errorMessage(error)));
            } finally {
              lease.release();
            }
          })();
        },
      });
    } catch (error: unknown) {
      lease.release();
      this.addTranscriptChild(errorNotice("/ptc failed: " + errorMessage(error)));
    }
  }

  private async openManagerPicker(): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice("/manager requires an idle application"));
      return;
    }
    const lease = this.commandLock.lease("selecting model manager");
    try {
      this.selectionDialog.open<"providers" | "magpie">({
        title: "Select model manager",
        items: [
          { value: "providers", label: "Providers", description: "Built-in model providers" },
          { value: "magpie", label: "Magpie", description: "Magpie Gateway model manager" },
        ],
        maxHeight: "50%",
        onCancel: () => lease.release(),
        onSelect: (manager) => {
          void (async () => {
            try {
              const boardWasOpen = hasOpenWorkflowBoards();
              const snapshot = await this.requireApp().switchModelManager(manager);
              this.handleSnapshot(snapshot);
              if (boardWasOpen) {
                await this.runBoardStop();
                this.addTranscriptChild(systemNotice(
                  `Board service stopped because the model manager switched to ${manager}. Reopen it with /board.`,
                ));
              } else {
                this.addTranscriptChild(systemNotice(`model manager: ${manager}`));
              }
            } catch (error: unknown) {
              this.addTranscriptChild(errorNotice(`/manager failed: ${errorMessage(error)}`));
              if (this.app !== undefined) this.handleSnapshot(this.app.snapshot());
            } finally {
              lease.release();
            }
          })();
        },
      });
    } catch (error: unknown) {
      lease.release();
      this.addTranscriptChild(errorNotice(`/manager failed: ${errorMessage(error)}`));
    }
  }

  private async openExperimentalPicker(): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice("/experimental requires an idle application"));
      return;
    }
    const supported = isFuwaboxPlatformSupported();
    const enabled = await readExperimentalSandboxEnabled(this.home);
    const lease = this.commandLock.lease("configuring experimental features");
    try {
      const items = !supported
        ? [
            {
              value: "unsupported" as const,
              label: "Fuwabox Sandbox (Unsupported on Windows)",
              description: "Windows skips local Fuwabox sandboxing",
            },
          ]
        : [
            {
              value: enabled ? ("disable" as const) : ("enable" as const),
              label: enabled
                ? "Disable Fuwabox Sandbox (Currently ON)"
                : "Enable Fuwabox Sandbox (Currently OFF)",
              description: "Saved to ~/.cetas/experimental.json",
            },
          ];
      this.selectionDialog.open<"enable" | "disable" | "unsupported">({
        title: "Experimental features",
        items,
        maxHeight: "50%",
        onCancel: () => lease.release(),
        onSelect: (choice) => {
          void (async () => {
            try {
              if (choice === "unsupported") {
                this.addTranscriptChild(
                  systemNotice("Fuwabox Sandbox is not yet supported on Windows; skipped."),
                );
                return;
              }
              const nextEnabled = choice === "enable";
              await setExperimentalSandboxEnabled(this.home, nextEnabled);
              await this.requireApp().refreshSetup();
              const envOverride = process.env.CETAS_SANDBOX?.trim();
              const suffix = envOverride
                ? ` (note: CETAS_SANDBOX=${envOverride} currently overrides this setting)`
                : "";
              this.addTranscriptChild(
                systemNotice(
                  `Fuwabox Sandbox ${nextEnabled ? "enabled" : "disabled"}${suffix}.`,
                ),
              );
            } catch (error: unknown) {
              this.addTranscriptChild(
                errorNotice(`/experimental failed: ${errorMessage(error)}`),
              );
            } finally {
              lease.release();
            }
          })();
        },
      });
    } catch (error: unknown) {
      lease.release();
      this.addTranscriptChild(errorNotice(`/experimental failed: ${errorMessage(error)}`));
    }
  }

  private async openQuotaOverlay(rawArgs = ""): Promise<void> {
    if (rawArgs.trim() !== "" && rawArgs.trim() !== "refresh") {
      this.addTranscriptChild(errorNotice("/quota accepts only the refresh argument"));
      return;
    }
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice("/quota requires an idle application"));
      return;
    }
    try {
      await this.commands.run("loading quotas", async signal => {
        const outcome = parseCommandOutcome(await this.requireApp().invokeCommand(
          "quota", JSON.stringify({ refresh: rawArgs.trim() === "refresh" }),
        ));
        if (signal.aborted) return;
        if (outcome.type !== "success") { this.renderOutcome(outcome, "/quota"); return; }
        const data = outcome.structured;
        let models: readonly ModelCatalogEntry[] | undefined;
        if (typeof data === "object" && data !== null && !Array.isArray(data) &&
            (data as Record<string, unknown>).manager === "providers") {
          const result = parseModelPickerOutcome(await this.requireApp().invokeCommand("model", "{}"));
          if (result.type === "success") models = result.entries;
        }
        if (signal.aborted) return;
        await this.messageDialog.show(formatQuotaLines(data, models).join("\n"), signal);
      });
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/quota failed: ${errorMessage(error)}`));
    }
  }

  /**
   * /status — protocol-first: the model manager extension owns status facts
   * (ext-llm's provider/quota report; Magpie's gateway status). The shell
   * answers directly only when no extension claims status.
   */
  private async runStatusCommand(rawArgs: string): Promise<void> {
    const target = statusRouteTarget(this.requireApp().listCommands());
    if (target === "extension-status") {
      await this.invokeCommand("/status", rawArgs);
      return;
    }
    if (target === "extension-magpie-status") {
      await this.invokeCommand("/magpie_status", "");
      return;
    }
    const setup = this.requireApp().snapshot();
    const current = setup.setup.providers.find((entry) => entry.id === setup.setup.activeModelId)
      ?? setup.setup.providers.find((entry) => entry.active);
    this.addTranscriptChild(systemNotice(
      `status: ${setup.state}; session ${setup.sessionId}; model ${current?.label ?? setup.setup.activeModelId ?? "unselected"}`,
    ));
  }

  private async openModelPicker(mode: "tabs" | "quota" = "tabs"): Promise<void> {
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.model_busy")));
      return;
    }
    try {
      await this.commands.run("loading model catalog", async signal => {
        const args = mode === "quota" ? { slot: "quick-pick" } : {};
        const outcome = parseModelPickerOutcome(
          await this.requireApp().invokeCommand("model", JSON.stringify(args)),
        );
        if (signal.aborted) return;
        if (outcome.type !== "success") { this.renderOutcome(outcome, "/model"); return; }
        if (outcome.entries.length === 0) {
          this.addTranscriptChild(errorNotice(t("ui.model_empty")));
          return;
        }
        const selection = await this.modelPicker.choose(outcome.entries, signal, mode);
        if (selection === undefined || signal.aborted) return;
        this.setCommandStatus(`switching to ${selection.slot}`);
        const selectionArgs = {
          slot: selection.slot, ...(selection.effort === undefined ? {} : { effort: selection.effort }),
        };
        const selected = parseModelPickerOutcome(
          await this.requireApp().invokeCommand("model", JSON.stringify(selectionArgs)),
        );
        if (!signal.aborted) this.renderOutcome(selected, "/model");
      });
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/model failed: ${errorMessage(error)}`));
    }
  }

  /**
   * `$name [task…]` — user-invoked skill activation. The core explicit-mention
   * hook injects the SKILL.md envelope before the model runs; this path only
   * validates the name up front and shows the activation row in the live
   * transcript.
   */
  private async submitSkillMention(input: string): Promise<void> {
    const match = /^\$(\S+)(?:\s+([\s\S]*))?$/.exec(input);
    if (match === null) {
      this.addTranscriptChild(errorNotice("$ needs a skill name — type $ to browse skills, then $name to activate"));
      return;
    }
    const name = match[1] as string;
    if (this.operationBusy) {
      this.addTranscriptChild(errorNotice(`$${name} waits until the running turn ends`));
      return;
    }
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice(`$${name} cannot run while another command is active`));
      return;
    }
    this.commandLock.acquire(`activating skill ${name}`);
    let activated = false;
    try {
      const outcome = parseSkillActivation(
        await this.requireApp().invokeCommand("skills", JSON.stringify({ action: "activate", name })),
      );
      if (outcome.type !== "success") {
        this.addTranscriptChild(errorNotice(`$${name}: ${outcome.reason}`));
        return;
      }
      activated = true;
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`$${name} failed: ${errorMessage(error)}`));
      return;
    } finally {
      this.commandLock.release();
    }
    if (!activated) return;
    await this.submitApplicationInput(
      this.requireApp(),
      input,
      input,
      new UserMessage(input),
      [],
      [this.activatedSkillRow(name)],
    );
  }

  private activatedSkillRow(name: string, error?: string): ToolRow {
    const row = new ToolRow(
      "activate_skill",
      `skill:${name}`,
      { name },
      this.cwd,
      () => this.tui.requestRender(),
      "activate_skill",
    );
    row.setResult(error ?? "", error !== undefined, { summary: name });
    return row;
  }

  /** Display-only skills browser: catalog metadata + discovery scope. */
  private async openSkillsPicker(): Promise<void> {
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.skills_busy")));
      return;
    }
    this.commandLock.acquire("loading skills catalog");
    try {
      const outcome = parseSkillsOutcome(await this.requireApp().invokeCommand("skills", "{}"));
      if (outcome.type !== "success") {
        this.addTranscriptChild(
          errorNotice(`/skills: ${outcome.type === "failure" ? outcome.reason : outcome.prompt}`),
        );
        this.commandLock.release();
        return;
      }
      this.skillsOverlay.open(outcome.entries, () => this.commandLock.release());
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/skills failed: ${errorMessage(error)}`));
      this.commandLock.release();
    }
  }

  /**
   * `/sessions` — list session transcripts and resume one. The picker opens
   * on `Current Folder` (this project's bucket, unchanged behavior); `tab`
   * switches to `All`, which mixes every project's sessions newest-first with
   * the owning folder on each row. Titles and folders come from the bridge;
   * a bridge without the catalog degrades to the current folder only.
   *
   * Picking a session in the current folder repoints the application at it
   * (the /new switch in reverse). Picking one from another folder first swaps
   * in an application composed for that directory, then resumes. Prior
   * history is not replayed into the model — the session store feeds it on
   * the next turn; the view is replayed from the target transcript.
   */
  private async openSessionsPicker(): Promise<void> {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.sessions_busy")));
      return;
    }
    this.commandLock.acquire("");
    try {
      const app = this.requireApp();
      // The cross-project catalog is best-effort: without it the picker still
      // lists this project exactly as before.
      let catalog: readonly SessionCatalogEntry[] | undefined;
      try {
        const sessionCatalog = app.sessionCatalog;
        if (sessionCatalog !== undefined) {
          catalog = await sessionCatalog.call(app, this.home);
        }
      } catch {
        catalog = undefined;
      }
      const entries = await this.sessionPickerEntries(catalog);
      this.sessionsOverlay.open(
        entries,
        (entry) => this.pickSessionEntry(entry),
        () => this.commandLock.release(),
      );
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/sessions failed: ${errorMessage(error)}`));
      this.commandLock.release();
    }
  }

  /**
   * Picker rows: the catalog mixes folders, while a missing/unsupported
   * catalog falls back to this project's stat listing decorated with the
   * bridge titles (the pre-`All` behavior, verbatim).
   */
  private async sessionPickerEntries(
    catalog: readonly SessionCatalogEntry[] | undefined,
  ): Promise<SessionEntry[]> {
    const currentFolder = listSessionEntries(this.sessionsDir, this.sessionId);
    if (catalog !== undefined) {
      return mergeSessionCatalog(currentFolder, catalog, {
        sessionsDir: this.sessionsDir,
        currentId: this.sessionId,
      });
    }
    // Titles are best-effort decoration; never let them block the picker.
    let titles: readonly SessionTitle[] = [];
    try {
      titles = await this.requireApp().sessionTitles(this.sessionsDir);
    } catch {
      // keep id-based labels
    }
    return applySessionTitles(currentFolder, titles).map((entry) => ({
      ...entry,
      folder: this.cwd,
      inCurrentFolder: true,
    }));
  }

  /** Enter on a row: same-folder rows resume in place, foreign ones switch. */
  private pickSessionEntry(entry: SessionEntry): void {
    void this.chooseSessionEntry(entry);
  }

  private async chooseSessionEntry(entry: SessionEntry): Promise<void> {
    if (entry.inCurrentFolder !== false) {
      this.resumeSession(entry.id);
      return;
    }
    await this.resumeSessionFromOtherFolder(entry);
  }

  /**
   * Resume a session that lives in another project's bucket. The directory
   * must be known (legacy transcripts record none) and must still exist;
   * otherwise the picker explains why nothing happened and the current
   * session stays exactly as it was. On success the application is rebuilt
   * against that directory — tools, workspace anchor and session store follow
   * — and `setSession` keeps its usual busy/lock guards.
   */
  private async resumeSessionFromOtherFolder(entry: SessionEntry): Promise<void> {
    this.commandLock.acquire("switching project");
    try {
      const folder = recordCwd(entry.cwd);
      if (!isResumableHere(entry) || folder === undefined) {
        this.addTranscriptChild(
          errorNotice(
            `/sessions: "${entry.title ?? entry.id}" has no recorded folder — resume it from its own project directory (run cetas there and use /sessions)`,
          ),
        );
        return;
      }
      let stat;
      try {
        stat = statSync(folder);
      } catch {
        stat = undefined;
      }
      if (stat === undefined || !stat.isDirectory()) {
        this.addTranscriptChild(
          errorNotice(
            `/sessions: folder ${folder} no longer exists — kept the current session (was "${this.sessionId}")`,
          ),
        );
        return;
      }
      const switchProject = this.switchProject;
      if (switchProject === undefined) {
        this.addTranscriptChild(
          errorNotice(
            `/sessions: this host cannot switch project directories, so ${folder} sessions cannot be resumed from here`,
          ),
        );
        return;
      }
      const previous = this.requireApp();
      let next: ProjectSwitch;
      try {
        next = await switchProject(folder);
      } catch (error: unknown) {
        this.addTranscriptChild(
          errorNotice(`/sessions: could not switch to ${folder}: ${errorMessage(error)}`),
        );
        return;
      }
      // The old project's agent (and its MCP connections) must not outlive the
      // switch; shutdown failures are reported, never silently dropped.
      try {
        await previous.shutdown();
      } catch (error: unknown) {
        this.addTranscriptChild(
          errorNotice(`/sessions: previous project did not shut down cleanly: ${errorMessage(error)}`),
        );
      }
      this.activateApplication(next.app);
      this.cwd = folder;
      this.sessionsDir = next.sessionsDir;
      this.cachedGitBranch = undefined;
      this.handleSnapshot(next.app.snapshot());
      // resumeSession clears the transcript, so the switch notice lands after
      // it to survive the replay of the resumed history.
      this.resumeSession(entry.id, { fromOtherFolder: true });
      this.addTranscriptChild(systemNotice(`switched to ${folder}`));
    } finally {
      this.commandLock.release();
    }
  }

  /** Host owns process handoff; update workflow owns the picker and command lease. */
  private runUpdateCommand(): Promise<void> {
    return this.updateWorkflow.run();
  }

  private beginUpdateHandoff(installCommand: string): void {
    const argv = process.argv;
    this.pendingUpdateHandoff = () => {
      const finish = (code: number): void => {
        if (code !== 0) {
          console.error(`cetas: update failed — run manually: ${installCommand}`);
        }
        this.exit(code);
      };
      // POSIX: install then exec back into cetas through the original argv.
      // Windows: the running process cannot be re-exec'd; ask for a restart.
      const child =
        process.platform === "win32"
          ? spawn(installCommand, { shell: true, stdio: "inherit" })
          : spawn("sh", ["-c", updateHandoffCommand(installCommand, argv)], {
              stdio: "inherit",
            });
      child.on("error", () => finish(1));
      child.on("close", (code) => {
        if (process.platform === "win32" && (code === 0 || code === null)) {
          console.error("cetas: update complete — restart cetas");
        }
        finish(code ?? 1);
      });
    };
  }

  /**
   * `/rewind` and the idle double-ESC gesture — list the current session's
   * user messages and truncate the transcript back to the chosen one. The
   * command lock covers the picker and the rewind itself, keeping submits
   * and other command flows out of the window.
   */
  private openRewindPicker(): void {
    if (this.operationBusy || this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.rewind_busy")));
      return;
    }
    const path = sessionFilePath(this.sessionsDir, this.sessionId);
    if (!existsSync(path)) {
      this.addTranscriptChild(
        systemNotice("nothing to rewind — this session has no transcript yet"),
      );
      return;
    }
    let jsonl: string;
    try {
      jsonl = readFileSync(path, "utf8");
    } catch (error: unknown) {
      this.addTranscriptChild(
        errorNotice(`/rewind: could not read the session transcript: ${errorMessage(error)}`),
      );
      return;
    }
    this.commandLock.acquire("");
    try {
      const points = listRewindPoints(jsonl);
      if (points.length === 0) {
        this.addTranscriptChild(
          systemNotice("nothing to rewind — no user messages in this session yet"),
        );
        this.commandLock.release();
        return;
      }
      this.rewindOverlay.open(
        points,
        (point) =>
          void this.applyRewind(
            // Capture the full prompt before the rewind deletes it; the lock
            // held across the picker window keeps the file frozen meanwhile.
            point,
            jsonl,
          ),
        () => this.commandLock.release(),
      );
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/rewind failed: ${errorMessage(error)}`));
      this.commandLock.release();
    }
  }

  private async applyRewind(point: RewindPoint, snapshot: string): Promise<void> {
    try {
      const index = rewindMessageIndex(snapshot, point.messageIndex);
      if (index === null) throw new Error("invalid rewind address");
      const prompt = readUserMessage(snapshot, point.messageIndex) ?? "";
      await this.requireApp().rewind(this.sessionId, index);
      this.transcript.clear();
      this.virtualTranscript?.reset();
      this.addTranscriptChild(
        systemNotice(
          `rewound to message #${point.messageIndex} — the original prompt is back in the editor`,
        ),
      );
      // Replay the truncated history so the screen matches what the model
      // will see (resumeSession's path); read errors render the notice only.
      let jsonl = "";
      try {
        jsonl = readFileSync(sessionFilePath(this.sessionsDir, this.sessionId), "utf8");
      } catch (error: unknown) {
        this.addTranscriptChild(
          errorNotice(`could not replay session history: ${errorMessage(error)}`),
        );
      }
      for (const component of this.replayForViewport(parseSessionReplay(jsonl))) {
        this.addTranscriptChild(component);
      }
      // Refill the editor with the rewound-away prompt so it can be edited
      // and resubmitted; captured before the truncate deleted it.
      this.editor.setText(prompt);
      this.tui.terminal.clearScreen();
      this.tui.requestRender(true);
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`/rewind failed: ${errorMessage(error)}`));
    } finally {
      this.commandLock.release();
    }
  }

  /**
   * Repoint the application at `sessionId` and replay its persisted history.
   * `fromOtherFolder` marks a session that arrived with a project switch, so
   * an id collision with the previous project's active session can never be
   * mistaken for "already here".
   */
  private resumeSession(
    sessionId: string,
    options?: { fromOtherFolder?: boolean },
  ): void {
    // The overlay already closed before this callback runs; a throw here
    // would reach pi-tui's unguarded input dispatch and kill the process.
    try {
      if (sessionId === this.sessionId && options?.fromOtherFolder !== true) {
        this.addTranscriptChild(systemNotice("already in this session"));
        return;
      }
      this.requireApp().setSession(sessionId);
      this.sessionId = sessionId;
      this.transcript.clear();
      this.virtualTranscript?.reset();
      this.welcomeHeader.compact = true;
      for (const component of banner("cetas-js", `resumed session ${sessionId}`)) {
        this.transcript.addChild(component);
      }
      this.addTranscriptChild(
        systemNotice("if this session ended mid-turn, /resume continues it"),
      );
      // Replay the persisted history into the view. The session store already
      // fed it to the model through setSession; this makes the screen match
      // what the model sees. Read errors and empty sessions render the banner
      // only — resume must not fail because a transcript is unreadable.
      try {
        const path = sessionFilePath(this.sessionsDir, sessionId);
        if (existsSync(path)) {
          const items = parseSessionReplay(readFileSync(path, "utf8"));
          for (const component of this.replayForViewport(items)) {
            this.addTranscriptChild(component);
          }
        }
      } catch (error: unknown) {
        this.addTranscriptChild(
          errorNotice(`could not replay session history: ${errorMessage(error)}`),
        );
      }
      this.tui.terminal.clearScreen();
      this.tui.requestRender(true);
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`resume failed: ${errorMessage(error)}`));
    }
  }

  /** AltScreen replay keeps data descriptors; components mount only on view. */
  private replayForViewport(items: readonly ReplayItem[]): Component[] {
    if (!(this.tui instanceof TuiAltScreen)) return this.replayComponents(items);
    const result: Component[] = [];
    const pending = new Map<string, { content: string; isError: boolean } | undefined>();
    const toolComponents = new Map<string, { setResult(content: string, isError: boolean): void }>();
    for (const item of items) {
      switch (item.kind) {
        case "user":
          result.push(new DeferredTranscriptComponent(() => new UserMessage(
            (item.text.length === 0 ? "(image attachment)" : item.text) + (item.hasImage ? " 🖼" : ""),
          ), item.text));
          break;
        case "wakeup":
          result.push(new DeferredTranscriptComponent(() => systemNotice(`◌ wakeup envelope · ${item.text}`), item.text));
          break;
        case "skill_activation":
          result.push(new DeferredTranscriptComponent(
            () => this.activatedSkillRow(item.name, item.error),
            () => ["activate_skill", item.name, item.error ?? ""].join("\n"),
          ));
          break;
        case "reasoning":
          result.push(new DeferredTranscriptComponent(() => new ThinkingComponent(item.text, "finalized"), item.text));
          break;
        case "assistant":
          result.push(new DeferredTranscriptComponent(() => new AssistantMessage(item.text), item.text));
          break;
        case "tool_call": {
          const state = { content: "", isError: false };
          pending.set(item.toolCallId, state);
          const deferred = new DeferredTranscriptComponent(() => {
            const row = new ToolRow(
              item.toolName, item.toolCallId, item.args, this.cwd,
              () => this.tui.requestRender(), toolDisplayLabel(undefined, item.toolName),
            );
            const outcome = pending.get(item.toolCallId);
            if (outcome !== undefined && outcome.content !== "") row.setResult(outcome.content, outcome.isError, undefined);
            toolComponents.set(item.toolCallId, row);
            return row;
          }, () => [item.toolName, JSON.stringify(item.args ?? ""), state.content].join("\n"));
          result.push(deferred);
          break;
        }
        case "tool_result": {
          const recorded = pending.get(item.toolCallId);
          if (recorded !== undefined) {
            recorded.content = item.content;
            recorded.isError = item.isError;
            toolComponents.get(item.toolCallId)?.setResult(item.content, item.isError);
          } else {
            result.push(new DeferredTranscriptComponent(() => systemNotice(`[result] ${item.content}`), item.content));
          }
          break;
        }
      }
    }
    return result;
  }

  /** Turn replay items into the same components live turns render with. */
  private replayComponents(items: readonly ReplayItem[]): Component[] {
    const components: Component[] = [];
    for (const item of items) {
      switch (item.kind) {
        case "user": {
          const suffix = item.hasImage ? " 🖼" : "";
          const text = item.text.length === 0 ? "(image attachment)" : item.text;
          components.push(new UserMessage(text + suffix));
          break;
        }
        case "wakeup":
          // Restored environment signal — visually distinct from a user
          // message so a replayed wakeup turn never looks hand-typed.
          components.push(systemNotice(`◌ wakeup envelope · ${item.text}`));
          break;
        case "skill_activation":
          components.push(this.activatedSkillRow(item.name, item.error));
          break;
        case "reasoning":
          components.push(new ThinkingComponent(item.text, "finalized"));
          break;
        case "assistant":
          components.push(new AssistantMessage(item.text));
          break;
        case "tool_call": {
          const row = new ToolRow(
            item.toolName,
            item.toolCallId,
            item.args,
            this.cwd,
            () => this.tui.requestRender(),
            toolDisplayLabel(undefined, item.toolName),
          );
          this.replayedToolRows.set(item.toolCallId, row);
          components.push(row);
          break;
        }
        case "tool_result": {
          // Results attach to their call's row when possible so output
          // collapses into the same line as the call; stray results (call in
          // an unreadable earlier record) stand alone.
          const row = this.replayedToolRows.get(item.toolCallId);
          if (row !== undefined) {
            row.setResult(item.content, item.isError, undefined);
            this.replayedToolRows.delete(item.toolCallId);
          } else {
            components.push(systemNotice(`[result] ${item.content}`));
          }
          break;
        }
      }
    }
    return components;
  }

  /**
   * `$`-mention autocomplete items. The catalog is discovery metadata
   * snapshotted at agent composition, so one successful fetch per process is
   * enough; failures are not cached so a later keystroke can retry.
   */
  private async loadSkillsAutocompleteItems(): Promise<
    ReadonlyArray<{ label: string; detail: string; insert_text: string }>
  > {
    if (this.skillsAutocompleteItems !== undefined) return this.skillsAutocompleteItems;
    try {
      const outcome = parseSkillsOutcome(await this.requireApp().listSkillsCatalog());
      if (outcome.type !== "success") return [];
      const items = outcome.entries.map((entry) => ({
        label: `$${entry.name}`,
        detail: `[${entry.scope}] ${entry.description}`,
        insert_text: `$${entry.name}`,
      }));
      this.skillsAutocompleteItems = items;
      return items;
    } catch {
      return [];
    }
  }

  /**
   * `@`-mention candidate index. One bridge walk is cached for
   * `FILE_INDEX_TTL_MS`; a failed refresh (missing bridge support, walk
   * failure) keeps the previous snapshot so mid-keystroke dropdowns stay
   * stable instead of blinking empty.
   */
  private async loadFileIndex(signal: AbortSignal): Promise<readonly string[]> {
    const now = Date.now();
    if (
      this.fileIndexItems !== undefined &&
      now - this.fileIndexLoadedAt < FILE_INDEX_TTL_MS
    ) {
      return this.fileIndexItems;
    }
    try {
      const items = await this.requireApp().listWorkspaceFiles();
      if (signal.aborted) return this.fileIndexItems ?? [];
      this.fileIndexItems = items;
      this.fileIndexLoadedAt = now;
      return items;
    } catch {
      return this.fileIndexItems ?? [];
    }
  }

  private async configureMagpieLogin(): Promise<void> {
    if (this.commandBusy || this.operationBusy) {
      this.addTranscriptChild(errorNotice("/login magpie requires an idle application"));
      return;
    }
    this.commandLock.acquire("configuring Magpie");
    try {
      const mode = await this.authPromptOverlay.request({
        type: "select",
        message: "Magpie Gateway",
        options: [
          { id: "local", label: "Local Gateway", description: "http://127.0.0.1:3425" },
          { id: "remote", label: "Remote Gateway", description: "HTTPS with Gateway Key" },
        ],
      });
      let url = "http://127.0.0.1:3425";
      let key = "";
      if (mode === "remote") {
        url = await this.authPromptOverlay.request({
          type: "text",
          message: "Gateway HTTPS origin",
        });
        key = await this.authPromptOverlay.request({
          type: "secret",
          message: "Gateway Key (input hidden)",
        });
      }
      await this.requireApp().configureMagpie(url, key);
      this.addTranscriptChild(systemNotice("Magpie Gateway verified and configured"));
      this.handleSnapshot(this.requireApp().snapshot());
    } catch (_error: unknown) {
      this.addTranscriptChild(errorNotice("/login magpie cancelled, unavailable or invalid"));
    } finally {
      this.commandLock.release();
    }
  }

  private async openLogin(rawProvider: string): Promise<void> {
    if (rawProvider.trim() === "magpie") return this.configureMagpieLogin();
    if (this.commandBusy) {
      this.addTranscriptChild(errorNotice(t("ui.login_busy")));
      return;
    }
    const tokens = rawProvider.trim().length === 0 ? [] : rawProvider.trim().split(/\s+/);
    if (tokens.length > 2) {
      this.addTranscriptChild(errorNotice("/login accepts <provider> [method]"));
      return;
    }
    const capabilities = this.loginCapabilities();
    if (capabilities.length === 0) {
      // An empty capability snapshot means setup discovery has not completed
      // — precisely the state /login exists to recover from. An explicit
      // provider is validated by the bridge against the registered provider
      // factories, so it must not be gated on local capability data.
      if (tokens.length === 0) {
        this.addTranscriptChild(errorNotice("/login <provider> [method]: provider capabilities are unavailable until setup completes"));
        return;
      }
      await this.runLogin(tokens[0]!, tokens[1]);
      return;
    }
    if (tokens.length === 0) {
      if (capabilities.length === 1) {
        await this.chooseLoginMethod(capabilities[0]!);
      } else {
        this.showProviderPicker(capabilities);
      }
      return;
    }
    const provider = tokens[0]!;
    const capability = capabilities.find((entry) => entry.id === provider);
    if (capability === undefined) {
      this.addTranscriptChild(errorNotice(`/login: unknown authentication provider ${provider}`));
      return;
    }
    const method = tokens[1];
    if (method !== undefined) {
      if (!capability.methods.includes(method)) {
        this.addTranscriptChild(errorNotice(`/login: unsupported authentication method ${method} for ${provider}`));
        return;
      }
      await this.runLogin(provider, method);
    } else {
      await this.chooseLoginMethod(capability);
    }
  }

  /**
   * Argument completion after "/cmd ". Generic path completes the first
   * parameter that declares `choices` (e.g. /permission's action); `/login`
   * has no static choices and instead lists live providers, then the chosen
   * provider's methods.
   */
  private commandArgItems(
    command: string,
    argPrefix: string,
  ): Array<{ label: string; detail: string; insert_text: string }> {
    if (command === "login") return this.loginArgItems(argPrefix);
    if (command === "pi") return piCommandArgItems(this.piCommands.home, argPrefix);
    if (command === "quota") {
      return "refresh".startsWith(argPrefix)
        ? [{ label: "refresh", detail: "Refresh Magpie Gateway quota snapshots", insert_text: "/quota refresh" }]
        : [];
    }
    const descriptor = this.requireApp()
      .listCommands()
      .find(
        (candidate) =>
          candidate.id === command || candidate.aliases.includes(command),
      );
    if (descriptor === undefined) return [];
    const param = descriptor.params.find(
      (candidate) => candidate.choices !== undefined,
    );
    if (param === undefined || param.choices === undefined) return [];
    return param.choices
      .filter((choice) => choice.startsWith(argPrefix))
      .map((choice) => ({
        label: choice,
        detail: `${descriptor.id} ${param.name} — ${param.description}`,
        insert_text: `/${descriptor.id} ${choice}`,
      }));
  }

  /** "/login [provider] [method]": provider ids first, then that provider's methods. */
  private loginArgItems(
    argPrefix: string,
  ): Array<{ label: string; detail: string; insert_text: string }> {
    const parts = argPrefix.split(/\s+/);
    if (parts.length <= 1) {
      const providerPrefix = parts[0] ?? "";
      return this.loginCapabilities()
        .filter((capability) => capability.id.startsWith(providerPrefix))
        .map((capability) => ({
          label: capability.id,
          detail: capability.methods.map(authMethodLabel).join(" / "),
          insert_text: `/login ${capability.id}`,
        }));
    }
    const providerId = parts[0] ?? "";
    const methodPrefix = parts[parts.length - 1] ?? "";
    const capability = this.loginCapabilities().find(
      (candidate) => candidate.id === providerId,
    );
    if (capability === undefined) return [];
    return capability.methods
      .filter((method) => method.startsWith(methodPrefix))
      .map((method) => ({
        label: method,
        detail: authMethodLabel(method),
        insert_text: `/login ${providerId} ${method}`,
      }));
  }

  private loginCapabilities(): readonly ProviderAuthCapability[] {
    const setup = this.requireApp().snapshot().setup;
    if (setup.authProviders !== undefined && setup.authProviders.length > 0) {
      return [...setup.authProviders.filter((item) => item.id !== "magpie"), {
        id: "magpie", methods: ["gateway"],
      }];
    }
    const fromModels = new Map<string, Set<string>>();
    for (const model of setup.providers) {
      const methods = model.authMethods ?? (model.oauth ? ["oauth"] : []);
      const existing = fromModels.get(model.provider) ?? new Set<string>();
      for (const method of methods) existing.add(method);
      fromModels.set(model.provider, existing);
    }
    if (fromModels.size > 0) {
      return [
        ...[...fromModels.entries()].filter(([id]) => id !== "magpie")
          .map(([id, methods]) => ({ id, methods: [...methods] })),
        { id: "magpie", methods: ["gateway"] },
      ];
    }
    return [...setup.oauthProviders.filter((id) => id !== "magpie").map((id) => ({ id, methods: ["oauth"] })),
      { id: "magpie", methods: ["gateway"] }];
  }

  private async chooseLoginMethod(capability: ProviderAuthCapability): Promise<void> {
    if (capability.id === "magpie") return this.configureMagpieLogin();
    if (capability.methods.length === 0) {
      throw new Error(`authentication provider ${capability.id} advertises no methods`);
    }
    if (capability.methods.length === 1) {
      await this.runLogin(capability.id, capability.methods[0]!);
      return;
    }
    this.showAuthMethodPicker(capability);
  }

  private showProviderPicker(capabilities: readonly ProviderAuthCapability[]): void {
    const lease = this.commandLock.lease("");
    try {
      this.selectionDialog.open({
        title: "Select authentication provider",
        items: capabilities.map((capability) => ({
          value: capability.id,
          label: capability.id,
          description: capability.methods.map(authMethodLabel).join(" / "),
        })),
        onCancel: () => lease.release(),
        onSelect: (id) => {
          lease.release();
          const capability = capabilities.find((entry) => entry.id === id);
          if (capability === undefined) {
            this.addTranscriptChild(errorNotice(`/login: unknown authentication provider ${id}`));
            return;
          }
          void this.chooseLoginMethod(capability).catch((error: unknown) => {
            this.addTranscriptChild(errorNotice(`/login failed: ${errorMessage(error)}`));
          });
        },
      });
    } catch (error: unknown) {
      lease.release();
      this.addTranscriptChild(errorNotice(`/login failed: ${errorMessage(error)}`));
    }
  }

  private showAuthMethodPicker(capability: ProviderAuthCapability): void {
    const lease = this.commandLock.lease("");
    try {
      this.selectionDialog.open({
        title: `Select login method · ${capability.id}`,
        items: capability.methods.map((method) => ({
          value: method,
          label: authMethodLabel(method),
          description: method,
        })),
        width: "62%",
        onCancel: () => lease.release(),
        onSelect: (method) => {
          lease.release();
          void this.runLogin(capability.id, method).catch((error: unknown) => {
            this.addTranscriptChild(errorNotice(`/login failed: ${errorMessage(error)}`));
          });
        },
      });
    } catch (error: unknown) {
      lease.release();
      this.addTranscriptChild(errorNotice(`/login failed: ${errorMessage(error)}`));
    }
  }

  private async runLogin(provider: string, method?: string): Promise<void> {
    if (provider === "magpie") return this.configureMagpieLogin();
    this.commandLock.acquire(`authenticating ${provider}`);
    try {
      if (method === "oauth") this.oauthOverlay.show(provider);
      const raw = await this.requireApp().invokeCommand(
        "login",
        JSON.stringify({ provider, ...(method === undefined ? {} : { method }) }),
      );
      const outcome = parseCommandOutcome(raw);
      if (method === "oauth") {
        if (outcome.type === "success") {
          this.oauthOverlay.result(outcome.feedback ?? "login succeeded", false);
        } else if (outcome.type === "failure") {
          this.oauthOverlay.result(outcome.reason ?? "login failed", true);
        } else {
          this.oauthOverlay.result(outcome.prompt ?? "login needs input", true);
        }
      }
      this.renderOutcome(outcome, "/login");
    } catch (error: unknown) {
      const message = errorMessage(error);
      if (method === "oauth") this.oauthOverlay.result(message, true);
      this.addTranscriptChild(errorNotice(`/login failed: ${message}`));
    } finally {
      this.commandLock.release();
    }
  }

  private async invokeCommand(command: string, rawArgs: string): Promise<void> {
    if (command.length < 2 || !command.startsWith("/")) return;
    // Board workflow sync controls (/board.workflow.status|preview|pause|stop|
    // cancel) stay reachable while another command or a wave occupies the
    // runner: they are prompt-free reads and admission flags on the Board
    // CommandPort, so they neither wait for the command lock nor take it —
    // releasing or re-acquiring here would corrupt the running command's
    // flow. Every other command keeps the exclusive path below.
    const boardControl = isBoardWorkflowControl(command.slice(1));
    if (this.commandBusy && !boardControl) {
      this.addTranscriptChild(errorNotice(`${command} cannot run while another command is active`));
      return;
    }
    if (!boardControl) {
      this.workflowCommandActive = command.startsWith("/board.workflow");
      this.commandLock.acquire(`running ${command}`);
      if (this.workflowCommandActive) this.editor.disableSubmit = false;
    }
    try {
      const outcome = parseCommandOutcome(
        await this.requireApp().invokeCommand(
          command.slice(1),
          positionalArgsFor(command, rawArgs, this.requireApp().listCommands()),
        ),
      );
      this.renderOutcome(outcome, command);
    } catch (error: unknown) {
      this.addTranscriptChild(errorNotice(`${command} failed: ${errorMessage(error)}`));
    } finally {
      if (!boardControl) this.commandLock.release();
    }
  }

  private renderOutcome(outcome: CommandOutcome, command: string): void {
    switch (outcome.type) {
      case "success":
        if (outcome.feedback !== undefined && outcome.feedback.length > 0) {
          this.addTranscriptChild(systemNotice(`${command}: ${outcome.feedback}`));
        }
        // `/model <provider> pick` announces its switch in the feedback;
        // runner-up candidates are explicit notice content, not a dump.
        if (
          outcome.structured !== null &&
          typeof outcome.structured === "object" &&
          Array.isArray((outcome.structured as Record<string, unknown>).candidates)
        ) {
          for (const line of formatPickCandidateNotices(outcome.structured)) {
            this.addTranscriptChild(systemNotice(line));
          }
        }
        // /model and /effort return structured data for pickers (slot
        // catalog, effort levels); the status bar already reflects the
        // choice, so don't dump it. /statusbar is an informational provider
        // listing — its output should be shown.
        if (
          outcome.structured !== undefined &&
          !["/model", "/effort", "/ptc"].includes(command)
        ) {
          this.addTranscriptChild(systemNotice(formatStructuredOutcome(outcome.structured)));
        }
        break;
      case "failure":
        this.addTranscriptChild(errorNotice(`${command}: ${outcome.reason ?? "failed"}`));
        break;
      case "needs_input":
        this.addTranscriptChild(systemNotice(`${command} needs input: ${outcome.prompt ?? ""}`));
        break;
    }
    this.tui.requestRender();
  }

  private finishCommand(): void {
    this.commandBusy = false;
    this.workflowCommandActive = false;
    this.editor.disableSubmit = false;
    this.clearCommandStatus();
  }
}

/** How long one workspace walk serves `@`-mention queries before refresh. */
const FILE_INDEX_TTL_MS = 30_000;
const MAX_FILE_MENTION_ITEMS = 50;

/**
 * Rank `@`-mention candidates against the typed query (kimi-code-inspired):
 * basename exact > basename prefix > basename contains > full-path contains;
 * directories get +10 with a non-empty query; an empty query ranks by depth.
 * Non-matching entries drop out; ties break dirs-first, then path order.
 */
export function rankFileMentionItems(
  entries: readonly string[],
  query: string,
): string[] {
  const lowerQuery = query.toLowerCase();
  const scored: Array<{ path: string; score: number; isDir: boolean }> = [];
  for (const entry of entries) {
    const isDir = entry.endsWith("/");
    const clean = isDir ? entry.slice(0, -1) : entry;
    const base = clean.slice(clean.lastIndexOf("/") + 1).toLowerCase();
    const full = clean.toLowerCase();
    let score: number;
    if (lowerQuery.length === 0) {
      score = (isDir ? 120 : 100) - (clean.split("/").length - 1);
    } else if (base === lowerQuery) {
      score = 100;
    } else if (base.startsWith(lowerQuery)) {
      score = 80;
    } else if (base.includes(lowerQuery)) {
      score = 50;
    } else if (full.includes(lowerQuery)) {
      score = 30;
    } else {
      continue;
    }
    if (isDir && lowerQuery.length > 0) score += 10;
    scored.push({ path: entry, score, isDir });
  }
  scored.sort(
    (a, b) =>
      b.score - a.score ||
      Number(a.isDir) - Number(b.isDir) ||
      (a.path < b.path ? -1 : a.path > b.path ? 1 : 0),
  );
  return scored.slice(0, MAX_FILE_MENTION_ITEMS).map((item) => item.path);
}

/** A slash command the shell handles locally instead of via extensions. */
export interface SlashRoute {
  id: string;
  description: string;
  aliases?: readonly string[];
}

// One registry drives both command dispatch and slash autocomplete. Local
// commands must remain discoverable even if no Agent/manager is configured.
const LOCAL_SLASH_ROUTES: readonly SlashRoute[] = [
  { id: "new", description: "Start a new session" },
  { id: "questions", description: "Review pending questions and answer one" },
  {
    id: "answer",
    description: "Answer a pending question (/answer [@qN] [reply])",
  },
  { id: "sessions", description: "Browse and resume past sessions" },
  { id: "rewind", description: "Rewind to an earlier message of this session" },
  { id: "resume", description: "Resume this session's interrupted turn" },
  { id: "compact", description: "Compact this session's context on the server" },
  { id: "model", description: "Select a model and effort in the active manager" },
  { id: "manager", description: "Switch between Providers and Magpie" },
  { id: "ptc", description: "Select programmatic tool calling mode" },
  { id: "skills", description: "Browse discovered agent skills by scope" },
  { id: "update", description: "Check for updates and install" },
  { id: "pi", description: "Manage pi packages (install/remove/list)" },
  { id: "experimental", description: "Manage experimental features" },
  { id: "peer", description: "Review and release held peer mail" },
  { id: "board", description: "Open the live localhost Kanban dashboard" },
  { id: "board.stop", description: "Stop all local Board servers" },
  { id: "login", description: "Authenticate with a provider or configure Magpie Gateway" },
  { id: "quota", description: "Show available quota information for the active manager" },
  { id: "status", description: "Show Agent, session, model and manager status" },
  { id: "exit", description: "Quit cetas-js", aliases: ["quit"] },
  { id: "language", description: "Change interface language" },
];

export function localSlashAutocompleteItems(): Array<{
  label: string;
  detail: string;
  insert_text: string;
}> {
  return LOCAL_SLASH_ROUTES.map(({ id, description }) => ({
    label: `/${id}`,
    detail: tOr("command.js." + id, description),
    insert_text: `/${id}`,
  }));
}

/**
 * Match a parsed command token ("/model") against the local slash routes.
 * Pure and case-sensitive ("/QUIT" stays unknown and reaches the extension
 * fallback); sees only the token, so argument logic stays in the handlers.
 */
export function matchLocalSlash(command: string): SlashRoute | undefined {
  return LOCAL_SLASH_ROUTES.find(
    (route) =>
      command === `/${route.id}` ||
      (route.aliases ?? []).some((alias) => command === `/${alias}`),
  );
}

/** Where /status answers: an extension-owned status command, or the shell. */
export type StatusRouteTarget = "extension-status" | "extension-magpie-status" | "local";

export function statusRouteTarget(commands: readonly { id: string }[]): StatusRouteTarget {
  if (commands.some((cmd) => cmd.id === "status")) return "extension-status";
  if (commands.some((cmd) => cmd.id === "magpie_status")) return "extension-magpie-status";
  return "local";
}

export function parsePositionalArgs(raw: string, command = ""): string {
  const trimmed = raw.trim();
  if (trimmed.length === 0) return "{}";
  if (command === "/model") {
    const parts = trimmed.split(/\s+/);
    if (parts.length === 1) return JSON.stringify({ slot: parts[0] });
    return JSON.stringify({ slot: parts[0], effort: parts.slice(1).join(" ") });
  }
  if (command === "/login") {
    const parts = trimmed.split(/\s+/);
    return JSON.stringify({
      provider: parts[0],
      ...(parts[1] === undefined ? {} : { method: parts[1] }),
    });
  }
  // Strict integer literal only — Number() would also accept "0x10"/"1e3",
  // which no session list ever produces as an index.
  if (/^-?\d+$/.test(trimmed)) {
    return JSON.stringify({ index: Number(trimmed) });
  }
  return JSON.stringify({ _positional: trimmed });
}

/**
 * Map the raw slash remainder onto the command's declared arguments. A
 * command that declares exactly one positional parameter (e.g. `/name`'s
 * `value`) receives the remainder under that name; commands without one —
 * or with several — keep the generic `_positional` convention. `/model` and
 * `/login` keep their dedicated shapes from parsePositionalArgs.
 */
export function positionalArgsFor(
  command: string,
  rawArgs: string,
  descriptors: readonly CommandDescriptor[],
): string {
  const generic = parsePositionalArgs(rawArgs, command);
  if (!generic.startsWith("{\"_positional\":")) return generic;
  const id = command.slice(1);
  const positional = descriptors
    .find((d) => d.id === id || d.aliases.includes(id))
    ?.params.filter((p) => p.positional);
  if (positional === undefined || positional.length !== 1) return generic;
  const name = positional[0].name;
  if (name === undefined || name.length === 0) return generic;
  return JSON.stringify({ [name]: rawArgs.trim() });
}

/** Double-press window for the idle ESC → rewind gesture, in ms. */
const REWIND_ESCAPE_WINDOW_MS = 500;

/**
 * Whether a second idle ESC opens the rewind picker: a previous ESC must be
 * recorded and `now` must fall inside the window after it (Gemini CLI's
 * useRepeatedKeyPress semantics). A backwards gap never counts. `now` is a
 * plain parameter so tests pin the clock.
 */
export function shouldOpenRewindOnEscape(
  lastEscapeAt: number | undefined,
  now: number,
  windowMs = REWIND_ESCAPE_WINDOW_MS,
): boolean {
  if (lastEscapeAt === undefined) return false;
  const elapsed = now - lastEscapeAt;
  return elapsed >= 0 && elapsed < windowMs;
}

function parseCommandOutcome(raw: string): CommandOutcome {
  const value: unknown = JSON.parse(raw);
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("command outcome must be an object");
  }
  const outcome = value as Record<string, unknown>;
  if (
    outcome.type !== "success" &&
    outcome.type !== "failure" &&
    outcome.type !== "needs_input"
  ) {
    throw new Error(`command outcome.type is unsupported: ${String(outcome.type)}`);
  }
  const result: CommandOutcome = { type: outcome.type };
  for (const key of ["feedback", "reason", "prompt", "ui_hint"] as const) {
    const item = outcome[key];
    if (item !== undefined) {
      if (typeof item !== "string") throw new Error(`command outcome.${key} must be a string`);
      result[key] = item;
    }
  }
  if ("structured" in outcome) result.structured = outcome.structured;
  return result;
}

function formatStructuredOutcome(value: unknown): string {
  if (Array.isArray(value)) {
    return value
      .map((entry) => {
        if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
          return `  ${JSON.stringify(entry)}`;
        }
        const record = entry as Record<string, unknown>;
        const marker = record.active === true ? "*" : " ";
        const label = typeof record.label === "string" ? record.label : String(record.id ?? "entry");
        const model = typeof record.model === "string" ? ` (${record.model})` : "";
        const efforts = Array.isArray(record.thinking_efforts)
          ? ` [effort: ${record.thinking_efforts.map(String).join(", ")}]`
          : "";
        return ` ${marker} ${label}${model}${efforts}`;
      })
      .join("\n");
  }
  return JSON.stringify(value);
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** Bound free-form bridge payloads for console logs (~200 chars). */
function boundedJson(value: string, max = 200): string {
  return value.length <= max ? value : `${value.slice(0, max)}…`;
}

/** Single-line, bounded rendering of a core envelope payload. */
function oneLineBound(text: string, max = 200): string {
  const line = text.replace(/\s+/g, " ").trim();
  return line.length <= max ? line : `${line.slice(0, max)}…`;
}

/** One-line description of what a parked question expects back. */
function describeChoices(question: PendingQuestion): string {
  return answerShapeHint(question.kind, question.options);
}

/** Human-facing shape hint for an answer (`yes/no`, `a | b`, free text). */
function answerShapeHint(
  kind: "input" | "confirm" | "select",
  options: readonly string[],
): string {
  if (kind === "confirm") return "yes/no";
  if (kind === "select") {
    return options.length > 0 ? options.join(" | ") : "one of the offered options";
  }
  return "free text";
}

/**
 * How the accepted answer will read in the transcript echo. The model gets
 * the canonical value from the extension's envelope; this is the human view.
 */
function displayAnswer(
  response: QuestionAnswerResponse,
  question: PendingQuestion,
): string {
  if ("confirm" in response) return response.confirm ? "yes" : "no";
  if ("index" in response) return question.options[response.index] ?? `option ${response.index}`;
  return response.text;
}

/**
 * The reply-box ask for one parked question, shaped for AskPanel: the
 * question (id-tagged) is the bold prompt; input kinds get a text field,
 * confirm gets Yes/No, select gets the option list.
 */
export function answerRequestFor(question: PendingQuestion): UiRequest {
  const label = question.short_id || question.id;
  const prompt = `${label} ${question.text}`.trim();
  if (question.kind === "confirm") {
    return { type: "confirm", prompt, default_yes: true };
  }
  if (question.kind === "select") {
    return { type: "select", title: prompt, options: [...question.options] };
  }
  return {
    type: "input",
    prompt,
    placeholder: "type your reply · ⏎ submit · esc keeps the question pending",
  };
}

/**
 * Map an AskPanel settlement onto the answer shape the parked question
 * expects. `undefined` = cancelled (question stays pending); `"empty"` =
 * Enter on an empty reply (stays pending); otherwise the response mirrors
 * the extension's `answer_async` payload.
 */
export function panelResponseToAnswer(
  response: UiResponse,
  question: PendingQuestion,
): QuestionAnswerResponse | "empty" | undefined {
  switch (response.type) {
    case "yes":
      return { confirm: true };
    case "no":
      return { confirm: false };
    case "selected":
      return { index: response.index };
    case "cancelled":
      return undefined;
    case "text": {
      const text = response.text.trim();
      return text.length === 0 ? "empty" : { text };
    }
  }
}

/** The wire `type` tag of a parsed payload, bounded for short skip reasons. */
function eventTypeTag(parsed: unknown): string {
  if (typeof parsed === "object" && parsed !== null && !Array.isArray(parsed)) {
    const type = (parsed as Record<string, unknown>).type;
    if (typeof type === "string") return boundedJson(type, 80);
  }
  return "(no type)";
}

/**
 * FFI-safe event parse: never throws. JSON.parse failures, malformed known
 * types, and unknown type tags (TS/MoonBit version skew) all come back as a
 * short `skipped` reason so the observer callback can degrade visibly
 * instead of killing the turn.
 */
export function parseCetasEventLenient(
  rawJson: string,
): { event: CetasEvent } | { skipped: string } {
  return parseObserverEventLenient(parseObserverJson(rawJson));
}

function parseObserverEventLenient(parsed: unknown): { event: CetasEvent } | { skipped: string } {
  if (parsed === undefined) return { skipped: "unparseable json" };
  try {
    const event = parseCetasEvent(parsed);
    if (event === null) {
      return { skipped: `unknown type ${eventTypeTag(parsed)}` };
    }
    return { event };
  } catch (error: unknown) {
    // Keep the real reason (bounded) — "malformed X" alone hides which
    // field/inner event failed validation.
    const message = error instanceof Error ? error.message : String(error);
    return {
      skipped: `malformed ${eventTypeTag(parsed)}: ${message.slice(0, 80)}`,
    };
  }
}

/**
 * Stable cancellation markers for the three interrupt channels that can win
 * the abort race: the provider classifies stream cancellation into the
 * AgentError text (`category=cancelled`), the Agent surfaces a typed
 * `AgentError::Cancelled(...)` string, and a JS-signal coroutine cancel
 * rejects with an AbortError.
 */
const CANCELLED_MARKER = "category=cancelled";
const CANCELLED_ERROR_PREFIX = "AgentError::Cancelled";

export function isAbortError(error: unknown): boolean {
  if (error instanceof Error) {
    return (
      error.name === "AbortError" ||
      error.message.includes(CANCELLED_MARKER) ||
      error.message.includes(CANCELLED_ERROR_PREFIX)
    );
  }
  return (
    typeof error === "string" &&
    (error.includes(CANCELLED_MARKER) ||
      error.includes(CANCELLED_ERROR_PREFIX))
  );
}

function authMethodLabel(method: string): string {
  switch (method) {
    case "api_key":
      return "API key";
    case "oauth":
      return "OAuth";
    default:
      return method;
  }
}
