import { homedir } from "node:os";
import { join } from "node:path";

import type { CetasHostConfig } from "./types.ts";

/** Fields an entry point may override; everything else keeps the defaults. */
export interface CetasHostConfigOverrides {
  cwd?: string;
  home?: string;
  maxToolRounds?: number;
  permissionMode?: CetasHostConfig["permissionMode"];
  /**
   * Explicit sessions directory for hosts that choose their own layout; when
   * omitted the MoonBit config resolves the per-project bucket itself (see
   * `resolvedSessionsDir` for the resolved path).
   */
  sessionsDir?: string;
  /** Host /help note; see `CetasHostConfig.hostHelpNote`. */
  hostHelpNote?: string;
  /** Host version/distribution line; see `CetasHostConfig.versionNote`. */
  versionNote?: string;
}

export const CETAS_JS_USAGE = `Cetas JS agent

Usage:
  cetas-js [flags] [prompt...]       start the terminal UI (optionally with an initial prompt)
  cetas-js tui [flags] [prompt...]   same, spelled out
  cetas-js -p "<prompt>"             start the terminal UI and submit <prompt> on startup
  cetas-js -s <id> [prompt...]       resume session <id> in the terminal UI
  cetas-js --version                 print the version
  cetas-js --help                    this help

Flags:
  -p, --prompt <text>                initial message to submit automatically once ready
  -s, --session <id>                 session ID to resume on startup
  --lang <en-US|zh-CN|auto>          UI language override

Inside the UI: /help`;

export type ParsedCetasJsCli =
  | { readonly kind: "version" }
  | { readonly kind: "help" }
  | {
      readonly kind: "tui";
      readonly initialPrompt?: string;
      readonly initialSessionId?: string;
    };

/**
 * Pure CLI parser for cetas-js: supports `-p`/`--prompt`, `-s`/`--session`,
 * `--lang`, `--`, and positional prompt words while rejecting unknown flags
 * and ambiguous combinations.
 */
export function parseCetasJsCli(argv: readonly string[]): ParsedCetasJsCli {
  let args = [...argv];
  while (args.length > 0 && args[0] === "tui") {
    args = args.slice(1);
  }
  if (args.length > 0) {
    if (args[0] === "--version" || args[0] === "-version" || args[0] === "-v") {
      return { kind: "version" };
    }
    if (
      args[0] === "--help" ||
      args[0] === "-h" ||
      args[0] === "-help" ||
      args[0] === "help"
    ) {
      return { kind: "help" };
    }
  }

  let promptFlag: string | undefined;
  let sessionId: string | undefined;
  const positional: string[] = [];
  let afterDoubleDash = false;

  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!;
    if (afterDoubleDash) {
      positional.push(arg);
      continue;
    }
    if (arg === "--") {
      afterDoubleDash = true;
      continue;
    }
    if (arg === "--version" || arg === "-version" || arg === "-v") {
      return { kind: "version" };
    }
    if (arg === "--help" || arg === "-h" || arg === "-help") {
      return { kind: "help" };
    }
    if (arg === "--lang") {
      if (i + 1 >= args.length || args[i + 1] === "--") {
        throw new Error("--lang requires en-US or zh-CN");
      }
      i += 1;
      continue;
    }
    if (arg.startsWith("--lang=")) {
      continue;
    }
    if (arg === "-p" || arg === "--prompt") {
      if (i + 1 >= args.length || args[i + 1] === "--") {
        throw new Error(`${arg} requires a value (<prompt>)`);
      }
      i += 1;
      promptFlag = args[i]!;
      continue;
    }
    if (arg.startsWith("--prompt=")) {
      promptFlag = arg.slice("--prompt=".length);
      continue;
    }
    if (arg === "-s" || arg === "--session") {
      if (i + 1 >= args.length || args[i + 1] === "--") {
        throw new Error(`${arg} requires a value (<session id>)`);
      }
      i += 1;
      sessionId = args[i]!;
      continue;
    }
    if (arg.startsWith("--session=")) {
      sessionId = arg.slice("--session=".length);
      continue;
    }
    if (arg.startsWith("-")) {
      throw new Error(`unknown flag "${arg}"`);
    }
    positional.push(arg);
  }

  const positionalPrompt = positional.join(" ").trim();
  if (promptFlag !== undefined && positionalPrompt.length > 0) {
    throw new Error("--prompt (-p) and positional prompt arguments cannot be combined");
  }
  const initialPrompt = (promptFlag !== undefined ? promptFlag : positionalPrompt).trim();
  const initialSessionId = sessionId?.trim();
  return {
    kind: "tui",
    ...(initialPrompt.length > 0 ? { initialPrompt } : {}),
    ...(initialSessionId !== undefined && initialSessionId.length > 0
      ? { initialSessionId }
      : {}),
  };
}

export interface InitialLaunchTarget {
  submit(prompt: string): Promise<void>;
  surfaceNotice?(message: string): void;
  resumeSession?(sessionId: string): void;
  editor?: { setText(text: string): void };
  tui?: { requestRender(): void };
}

/**
 * Drive CLI-supplied `--session <id>` resume and initial prompt submission
 * once `TerminalShell.start()` has settled. When `snapshot?.state === "ready"`,
 * the prompt is submitted automatically as Turn 1; when provider setup is
 * required (`needs_setup`), the prompt is parked in the editor so it is not
 * lost.
 */
export function dispatchInitialCetasJsLaunch(
  shell: InitialLaunchTarget,
  cli: Extract<ParsedCetasJsCli, { readonly kind: "tui" }>,
  snapshot?: { readonly state?: string },
): void {
  if (cli.initialSessionId !== undefined && typeof shell.resumeSession === "function") {
    shell.resumeSession(cli.initialSessionId);
  }
  if (cli.initialPrompt !== undefined && cli.initialPrompt.length > 0) {
    if (snapshot?.state === "ready") {
      void shell.submit(cli.initialPrompt).catch((error: unknown) => {
        const message = error instanceof Error ? error.message : String(error);
        shell.surfaceNotice?.(`initial prompt failed: ${message}`);
      });
    } else {
      shell.editor?.setText(cli.initialPrompt);
      shell.tui?.requestRender();
    }
  }
}

/**
 * Shared host-config assembly for the cetas-js entry points (host.ts,
 * smoke.ts): process working directory, user home, and permission posture.
 * The sessions layout is left to the MoonBit side unless explicitly set.
 */
export function buildCetasHostConfig(
  overrides: CetasHostConfigOverrides = {},
): CetasHostConfig {
  const cwd = overrides.cwd ?? process.cwd();
  const home = overrides.home ?? homedir();
  process.env.PI_CODING_AGENT_DIR ??= join(home, ".cetas");
  return {
    cwd,
    // 0 = unbounded: the loop ends when the model stops calling tools or the
    // user aborts; the kernel budget is opt-in safety.
    maxToolRounds: overrides.maxToolRounds ?? 0,
    home,
    ...(overrides.permissionMode === undefined
      ? {}
      : { permissionMode: overrides.permissionMode }),
    ...(overrides.sessionsDir === undefined
      ? {}
      : { sessionsDir: overrides.sessionsDir }),
    ...(overrides.hostHelpNote === undefined || overrides.hostHelpNote === ""
      ? {}
      : { hostHelpNote: overrides.hostHelpNote }),
    ...(overrides.versionNote === undefined || overrides.versionNote === ""
      ? {}
      : { versionNote: overrides.versionNote }),
  };
}
