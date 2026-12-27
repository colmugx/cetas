/**
 * terminal-shell.test.ts — exported pure helpers, plus the global key dispatch
 * (handleInput) exercised headlessly: a real TUI over a stub terminal object
 * never touches stdin/stdout, so the shell can be constructed and driven with
 * raw key sequences.
 */

import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TUI, TuiMainScreen, TuiAltScreen } from "@earendil-works/pi-tui";
import {
  formatFarewell,
  isAbortError,
  localSlashAutocompleteItems,
  matchLocalSlash,
  parseCetasEventLenient,
  parsePositionalArgs,
  positionalArgsFor,
  shouldOpenRewindOnEscape,
  statusRouteTarget,
  TerminalShell,
} from "./terminal-shell.ts";
import { t } from "../src/i18n/index.ts";
import { closeWorkflowBoard } from "./workflow-board-server.ts";
import {
  BOARD_ACTIVATION_NOTE,
  CetasApplication,
} from "../src/app/application.ts";
import type { CommandDescriptor } from "../src/app/index.ts";

/** Swap console.warn for a recorder; call restore() when done. */
function captureWarn(): { warns: string[]; restore(): void } {
  const warns: string[] = [];
  const original = console.warn;
  console.warn = (...args: unknown[]) => {
    warns.push(args.map((item) => String(item)).join(" "));
  };
  return {
    warns,
    restore: () => {
      console.warn = original;
    },
  };
}

/** Shell + headless TUI pair; the session transcript has one rewind point. */
function makeShell(prompt = "hello", home?: string): {
  shell: TerminalShell;
  tui: TUI;
  sessionsDir: string;
} {
  const terminal = {
    write: () => {},
    hideCursor: () => {},
    showCursor: () => {},
    clearScreen: () => {},
    cursorTo: () => {},
    getRows: () => 40,
    getColumns: () => 120,
  };
  const tui = new TuiMainScreen(terminal as never);
  const sessionsDir = mkdtempSync(join(tmpdir(), "cetas-shell-test-"));
  const sessionId = "2026-09-01T00-00-00-000Z_deadbeef";
  writeFileSync(
    join(sessionsDir, `${sessionId}.jsonl`),
    [
      JSON.stringify({ version: 1 }),
      JSON.stringify({
        role: "user",
        content: [{ type: "text", text: prompt }],
      }),
    ].join("\n") + "\n",
  );
  const shell = new TerminalShell({
    tui,
    cwd: "/tmp",
    sessionsDir,
    maxToolRounds: 8,
    initialSessionId: sessionId,
    ...(home === undefined ? {} : { home }),
  });
  return { shell, tui, sessionsDir };
}

describe("parsePositionalArgs", () => {
  test("bare integer literals map to a list index", () => {
    expect(parsePositionalArgs("3")).toBe(JSON.stringify({ index: 3 }));
    expect(parsePositionalArgs("  12  ")).toBe(JSON.stringify({ index: 12 }));
    expect(parsePositionalArgs("-2")).toBe(JSON.stringify({ index: -2 }));
  });

  test("hex and exponent literals fall through to positional strings", () => {
    expect(parsePositionalArgs("0x10")).toBe(
      JSON.stringify({ _positional: "0x10" }),
    );
    expect(parsePositionalArgs("1e3")).toBe(
      JSON.stringify({ _positional: "1e3" }),
    );
  });

  test("empty input produces an empty args object", () => {
    expect(parsePositionalArgs("")).toBe("{}");
    expect(parsePositionalArgs("   ")).toBe("{}");
  });
});

describe("local slash autocomplete", () => {
  test("every locally routed command is discoverable, including quota and status", () => {
    const items = localSlashAutocompleteItems();
    const labels = items.map((item) => item.label);
    expect(labels).toContain("/quota");
    expect(labels).toContain("/status");
    expect(labels).toContain("/ptc");
    expect(new Set(labels).size).toBe(labels.length);
    for (const item of items) {
      expect(matchLocalSlash(item.label)).toBeDefined();
      expect(item.detail.length).toBeGreaterThan(0);
      expect(item.insert_text).toBe(item.label);
    }
  });

  test("/ptc choices are completed from the extension's declared action choices", () => {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [{
        id: "ptc",
        label: "PTC Mode",
        description: "Select PTC mode",
        category: "ptc",
        ctype: "select",
        params: [{
          name: "action", label: "Mode", description: "PTC mode",
          ptype: "str", required: false, positional: true,
          choices: ["on", "hybrid", "off", "status"],
        }],
        aliases: [], visible: true,
      }],
    } as never);
    expect((shell as any).commandArgItems("ptc", "o").map((item: { label: string }) => item.label))
      .toEqual(["on", "off"]);
    expect((shell as any).commandArgItems("ptc", "hy")).toEqual([
      { label: "hybrid", detail: "ptc action — PTC mode", insert_text: "/ptc hybrid" },
    ]);
  });

  test("quota refresh is offered without relying on extension commands", () => {
    const { shell } = makeShell();
    expect((shell as any).commandArgItems("quota", "re")).toEqual([
      { label: "refresh", detail: "Refresh Magpie Gateway quota snapshots", insert_text: "/quota refresh" },
    ]);
    expect((shell as any).commandArgItems("quota", "unknown")).toEqual([]);
  });
});

describe("matchLocalSlash", () => {
  test("/quit routes to the exit route via alias", () => {
    expect(matchLocalSlash("/quit")?.id).toBe("exit");
    expect(matchLocalSlash("/exit")?.id).toBe("exit");
  });

  test("/model is a local route; arg logic stays in the handler", () => {
    expect(matchLocalSlash("/model")?.id).toBe("model");
    expect(matchLocalSlash("/manager")?.id).toBe("manager");
    expect(matchLocalSlash("/ptc")?.id).toBe("ptc");
    expect(matchLocalSlash("/quota")?.id).toBe("quota");
    expect(matchLocalSlash("/status")?.id).toBe("status");
    expect(matchLocalSlash("/skills")?.id).toBe("skills");
  });

  test("/peer is local: releasing held mail never rides a model-callable command", () => {
    expect(matchLocalSlash("/peer")?.id).toBe("peer");
  });

  test("/name is unknown locally and falls through to the extension fallback", () => {
    expect(matchLocalSlash("/name")).toBeUndefined();
  });

  test("/handoff is unknown and falls through to the extension fallback", () => {
    expect(matchLocalSlash("/handoff")).toBeUndefined();
  });

  test("matching is case-sensitive", () => {
    expect(matchLocalSlash("/QUIT")).toBeUndefined();
    expect(matchLocalSlash("/Model")).toBeUndefined();
  });
});

describe("statusRouteTarget", () => {
  const descriptor = (id: string): CommandDescriptor => ({
    id,
    label: id,
    description: id,
    category: "model",
    ctype: "action",
    params: [],
    aliases: [],
    visible: true,
  });

  test("extension-owned status wins over the shell one-liner", () => {
    expect(statusRouteTarget([descriptor("model"), descriptor("status")])).toBe("extension-status");
  });

  test("magpie_status is the delegation target in Magpie manager mode", () => {
    expect(statusRouteTarget([descriptor("magpie_model"), descriptor("magpie_status")])).toBe(
      "extension-magpie-status",
    );
  });

  test("no status command in the catalog keeps the local shell answer", () => {
    expect(statusRouteTarget([descriptor("model"), descriptor("login")])).toBe("local");
    expect(statusRouteTarget([])).toBe("local");
  });

  test("when both exist, plain status takes precedence", () => {
    expect(statusRouteTarget([descriptor("magpie_status"), descriptor("status")])).toBe(
      "extension-status",
    );
  });
});

describe("positionalArgsFor", () => {
  function descriptor(partial: {
    id: string;
    params?: CommandDescriptor["params"];
    aliases?: readonly string[];
  }): CommandDescriptor {
    return {
      id: partial.id,
      label: partial.id,
      description: "",
      category: "session",
      ctype: "input",
      params: partial.params ?? [],
      aliases: partial.aliases ?? [],
      visible: true,
    };
  }

  const catalog = [
    descriptor({
      id: "name",
      params: [
        {
          name: "value",
          label: "Title",
          description: "",
          ptype: "str",
          required: true,
          positional: true,
        },
      ],
    }),
    descriptor({
      id: "wrap",
      params: [
        {
          name: "action",
          label: "Action",
          description: "",
          ptype: "str",
          required: true,
          positional: true,
        },
        {
          name: "name",
          label: "Name",
          description: "",
          ptype: "str",
          required: false,
          positional: true,
        },
      ],
    }),
  ];

  test("a single declared positional param receives the raw remainder", () => {
    expect(positionalArgsFor("/name", "my title", catalog)).toBe(
      JSON.stringify({ value: "my title" }),
    );
    expect(positionalArgsFor("/name", "  spaced  ", catalog)).toBe(
      JSON.stringify({ value: "spaced" }),
    );
  });

  test("several declared positional params keep the generic _positional", () => {
    expect(positionalArgsFor("/wrap", "load coding-fast", catalog)).toBe(
      JSON.stringify({ _positional: "load coding-fast" }),
    );
  });

  test("empty args and dedicated shapers pass through untouched", () => {
    expect(positionalArgsFor("/name", "", catalog)).toBe("{}");
    expect(positionalArgsFor("/model", "kimi high", catalog)).toBe(
      JSON.stringify({ slot: "kimi", effort: "high" }),
    );
    expect(positionalArgsFor("/login", "prov oauth", catalog)).toBe(
      JSON.stringify({ provider: "prov", method: "oauth" }),
    );
  });
});

describe("shouldOpenRewindOnEscape", () => {
  test("a second press inside the 500ms window opens rewind", () => {
    expect(shouldOpenRewindOnEscape(1000, 1000)).toBe(true);
    expect(shouldOpenRewindOnEscape(1000, 1499)).toBe(true);
  });

  test("outside the window it stays a single escape", () => {
    expect(shouldOpenRewindOnEscape(1000, 1500)).toBe(false);
    expect(shouldOpenRewindOnEscape(1000, 9999)).toBe(false);
  });

  test("a backwards gap (clock skew) does not count as a double press", () => {
    expect(shouldOpenRewindOnEscape(2000, 1500)).toBe(false);
  });
});

describe("rewind editor refill", () => {
  test("picking a point refills the editor with the full rewound-away prompt", async () => {
    // Multi-line on purpose: the picker preview flattens whitespace, so an
    // exact editor match proves the refill came from the full record.
    const prompt = "line one\nline two long enough that the preview flattens it";
    const { shell, sessionsDir } = makeShell(prompt);
    (shell as any).attachApplication({
      listCommands: () => [],
      // Mirror SessionStore::truncate: drop [fromIndex, ...) from the file.
      rewind: (id: string, fromIndex: number) => {
        const path = join(sessionsDir, `${id}.jsonl`);
        const lines = readFileSync(path, "utf8").split("\n");
        writeFileSync(path, lines.slice(0, fromIndex + 1).join("\n") + "\n");
        return Promise.resolve();
      },
    });
    (shell as any).openRewindPicker();
    const panel = (shell as any).rewindOverlay.panel;
    expect(panel).toBeDefined();
    panel.list.onSelect({ value: "0" });
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect((shell as any).editor.getText()).toBe(prompt);
    expect((shell as any).rewindOverlay.isActive).toBe(false);
  });
});

describe("parseCetasEventLenient", () => {
  test("garbage json is skipped, never throws", () => {
    const outcome = parseCetasEventLenient("{not json at all");
    expect(outcome).toEqual({ skipped: "unparseable json" });
    expect(() => parseCetasEventLenient("{not json at all")).not.toThrow();
  });

  test("an unknown type from a newer MoonBit bundle is skipped", () => {
    expect(parseCetasEventLenient('{"type":"definitely_new_thing"}')).toEqual({
      skipped: "unknown type definitely_new_thing",
    });
    expect(() =>
      parseCetasEventLenient('{"type":"definitely_new_thing"}'),
    ).not.toThrow();
  });

  test("a bunraku_call envelope parses as a known nested-call fact", () => {
    const outcome = parseCetasEventLenient(
      JSON.stringify({
        type: "bunraku_call",
        parent_call: "call_9",
        ev: {
          request_id: 3,
          name: "bash",
          arguments: { cmd: "ls" },
          outcome: { kind: "success", content: "ok" },
        },
      }),
    );
    expect(outcome).toEqual({
      event: {
        type: "bunraku_call",
        parent_call: "call_9",
        ev: {
          request_id: 3,
          name: "bash",
          arguments: { cmd: "ls" },
          outcome: { kind: "success", content: "ok" },
        },
      },
    });
  });

  test("a malformed known type is skipped, never throws", () => {
    // turn_failed without its required fields; the real reason rides along.
    const outcome = parseCetasEventLenient('{"type":"turn_failed"}');
    expect(outcome).toEqual({
      skipped: "malformed turn_failed: turn_failed.error_message must be a string",
    });
    expect(() =>
      parseCetasEventLenient('{"type":"turn_failed"}'),
    ).not.toThrow();
    expect(parseCetasEventLenient('"just a string"')).toEqual({
      skipped: "malformed (no type): cetas event must be an object",
    });
  });

  test("an unknown inner type degrades with the subagent envelope named", () => {
    // A skewed bridge wrapping a child tag the union does not know yet: the
    // skip reason names the inner tag instead of the misleading outer one.
    const outcome = parseCetasEventLenient(
      JSON.stringify({
        type: "subagent_event",
        child_session: "subagent-1",
        kind: "coder",
        parent_call: "call_9",
        ev: { type: "context_state" },
      }),
    );
    expect(outcome).toEqual({
      skipped:
        "malformed subagent_event: subagent_event.ev has unknown type context_state",
    });
    expect(() =>
      parseCetasEventLenient(
        JSON.stringify({
          type: "subagent_event",
          child_session: "subagent-1",
          kind: "coder",
          parent_call: "call_9",
          ev: { type: "context_state" },
        }),
      ),
    ).not.toThrow();
  });
});

/** Drive one raw sequence through the real TUI → shell dispatch path. */
function sendKey(tui: TUI, data: string): void {
  // pi-tui's terminal-data entry is handleTerminalInput; it runs the full
  // listener → overlay → focused-component dispatch.
  (tui as any).handleTerminalInput(data);
}

describe("handleInput key-release filtering", () => {
  // Kitty-protocol terminals report event types, so one physical keypress
  // arrives as a press sequence plus a release sequence (~0ms apart). The
  // TUI filters releases only for the focused component — input listeners
  // get both, so handleInput itself must treat a release as "not a press".

  test("one physical ESC press does not open the rewind picker", () => {
    const { shell, tui } = makeShell();
    sendKey(tui, "\x1b[27;1u"); // press
    sendKey(tui, "\x1b[27;1:3u"); // release
    expect((shell as any).rewindOverlay.isActive).toBe(false);
  });

  test("two independent ESC presses open the rewind picker", () => {
    const { shell, tui } = makeShell();
    sendKey(tui, "\x1b[27;1u");
    sendKey(tui, "\x1b[27;1:3u");
    sendKey(tui, "\x1b[27;1u");
    sendKey(tui, "\x1b[27;1:3u");
    expect((shell as any).rewindOverlay.isActive).toBe(true);
  });

  test("one physical ctrl+o press toggles tool output exactly once", () => {
    const { shell, tui } = makeShell();
    sendKey(tui, "\x1b[116;5u"); // ctrl+t press — must not touch tool state
    sendKey(tui, "\x1b[116;5:3u"); // ctrl+t release
    expect((shell as any).toolOutputExpanded).toBe(false);
    sendKey(tui, "\x1b[111;5u"); // ctrl+o press
    sendKey(tui, "\x1b[111;5:3u"); // ctrl+o release
    expect((shell as any).toolOutputExpanded).toBe(true);
  });

  test("legacy terminals without event types still toggle once per byte", () => {
    const { shell, tui } = makeShell();
    sendKey(tui, "\x14"); // raw ctrl+t
    sendKey(tui, "\x0f"); // raw ctrl+o
    expect((shell as any).toolOutputExpanded).toBe(true);
  });
});

describe("handleObserverEvent FFI degrade path", () => {
  test("skipped events never touch the console; one notice per turn window", () => {
    const { shell } = makeShell();
    const { warns, restore } = captureWarn();
    try {
      (shell as any).handleObserverEvent("{broken");
      (shell as any).handleObserverEvent('{"type":"definitely_new_thing"}');
      // Raw console output corrupts the TUI frame — strictly forbidden.
      expect(warns).toHaveLength(0);
      const transcript = () => (shell as any).transcript.render(200).join("\n");
      const notices = () =>
        transcript().match(/degraded UI event/g) ?? [];
      expect(notices()).toHaveLength(1);
      expect(transcript()).toContain("(last: unparseable json)");

      // turn_started resets the window: the next skip may notice again.
      (shell as any).handleObserverEvent('{"type":"turn_started"}');
      (shell as any).handleObserverEvent('{"type":"also_unknown"}');
      expect(notices()).toHaveLength(2);
    } finally {
      restore();
    }
  });

  test("never throws, even on garbage bytes", () => {
    const { shell } = makeShell();
    const { restore } = captureWarn();
    try {
      expect(() =>
        (shell as any).handleObserverEvent("not json"),
      ).not.toThrow();
      expect(() => (shell as any).handleObserverEvent("[]")).not.toThrow();
    } finally {
      restore();
    }
  });
});

describe("handleCatalogRefresh transcript policy", () => {
  test("refreshed entries are silent; failures keep one warning line", () => {
    const { shell } = makeShell();
    (shell as any).handleCatalogRefresh({
      results: [
        { provider: "deepseek", status: "refreshed", slots: 42 },
        {
          provider: "openai",
          status: "failed",
          reason: "catalog endpoint unavailable",
        },
      ],
    });
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).not.toContain("model catalog refreshed");
    expect(transcript).toContain(
      "⚠ openai catalog refresh failed: catalog endpoint unavailable — keeping current slots",
    );
  });
});

describe("handleUiRequest FFI degrade path", () => {
  test("answers unparseable bytes with a malformed_request ui_response", async () => {
    const { shell } = makeShell();
    const { restore } = captureWarn();
    try {
      await expect((shell as any).handleUiRequest("{broken")).resolves.toBe(
        JSON.stringify({
          type: "ui_response",
          request_id: "unknown",
          error: { code: "malformed_request" },
        }),
      );
    } finally {
      restore();
    }
  });

  test("a malformed auth_prompt falls through to the guarded generic path", async () => {
    const { shell } = makeShell();
    const { restore } = captureWarn();
    try {
      await expect(
        (shell as any).handleUiRequest(
          JSON.stringify({ type: "auth_prompt", request: { type: "secret" } }),
        ),
      ).resolves.toBe(
        JSON.stringify({
          type: "ui_response",
          request_id: "unknown",
          error: { code: "malformed_request" },
        }),
      );
    } finally {
      restore();
    }
  });
});

describe("isAbortError", () => {
  test("AbortError name marks an interrupt", () => {
    const error = new Error("signal is aborted without reason");
    error.name = "AbortError";
    expect(isAbortError(error)).toBe(true);
  });

  test("the provider's stable category=cancelled marker marks an interrupt", () => {
    expect(
      isAbortError(
        new Error(
          "AgentError::Model(model transport: OpenAI transport failure (stage=read_stream, category=cancelled))",
        ),
      ),
    ).toBe(true);
    expect(
      isAbortError(
        "AgentError::Model(model transport: OpenAI transport failure (stage=wait_headers, category=cancelled))",
      ),
    ).toBe(true);
  });

  test("the Agent's typed AgentError::Cancelled string marks an interrupt", () => {
    expect(isAbortError("AgentError::Cancelled(turn cancelled)")).toBe(true);
    expect(isAbortError(new Error("AgentError::Cancelled(compact cancelled)"))).toBe(true);
    expect(isAbortError(new Error("AgentError::Runtime(...)"))).toBe(false);
  });

  test("a bare Cancelled message is a real failure, not an interrupt", () => {
    expect(
      isAbortError(new Error("AgentError::Model(provider fetch failed: Cancelled)")),
    ).toBe(false);
    expect(isAbortError(new Error("task Cancelled by user"))).toBe(false);
    expect(isAbortError(new Error("Cancelled"))).toBe(false);
    expect(isAbortError("Cancelled")).toBe(false);
  });
});


describe("operation lifecycle wire events", () => {
  function transcriptOf(shell: TerminalShell): string {
    return (shell as any).transcript.render(200).join("\n");
  }

  test("compact started/finished and completed finalize render without skip notices", () => {
    const { shell } = makeShell();
    const { warns, restore } = captureWarn();
    try {
      (shell as any).handleObserverEvent(
        JSON.stringify({ type: "compact_started", trigger: "manual" }),
      );
      (shell as any).handleObserverEvent(
        JSON.stringify({
          type: "compact_finished",
          trigger: "manual",
          mode: "Replace",
          final_session_id: "s1",
          messages_after: 3,
        }),
      );
      (shell as any).handleObserverEvent(
        JSON.stringify({ type: "operation_finalized", operation: "compact", outcome: "completed", detail: "" }),
      );
      const transcript = transcriptOf(shell);
      expect(transcript).toContain("context compacted (Replace, 3 messages)");
      expect(transcript).not.toContain("unrecognized bridge event");
      expect(warns).toHaveLength(0);
    } finally {
      restore();
    }
  });

  test("a cancelled finalize renders the interrupt exactly once", () => {
    const { shell } = makeShell();
    (shell as any).handleObserverEvent(
      JSON.stringify({ type: "operation_finalized", operation: "compact", outcome: "cancelled", detail: "compact cancelled" }),
    );
    const transcript = transcriptOf(shell);
    expect(transcript).toContain("⏹ compact interrupted");
    expect(transcript.match(/⏹ compact interrupted/g)).toHaveLength(1);
    expect((shell as any).terminationNotices).toBe(1);
  });

  test("a failed finalize renders operation and reason, not a bare label", () => {
    const { shell } = makeShell();
    (shell as any).handleObserverEvent(
      JSON.stringify({
        type: "operation_finalized",
        operation: "compact",
        outcome: "failed",
        detail: "puppet rejected the compact: stage=output, category=missing_output",
      }),
    );
    const transcript = transcriptOf(shell);
    expect(transcript).toContain("compact failed: puppet rejected the compact: stage=output, category=missing_output");
  });

  test("context_state is consumed silently — the statusbar owns its display", () => {
    const { shell } = makeShell();
    const { warns, restore } = captureWarn();
    try {
      expect(
        (shell as any).handleObserverEvent(
          JSON.stringify({ type: "context_state", state: { session_id: "s1" } }),
        ),
      ).toBeUndefined();
      expect(warns).toHaveLength(0);
      expect(transcriptOf(shell)).not.toContain("unrecognized bridge event");
    } finally {
      restore();
    }
  });

  test("a cancelling application operation turns turn_failed into a single ⏹ interrupted notice", () => {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: true,
        phase: "cancelling",
        id: 1,
        kind: "turn",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });
    (shell as any).handleObserverEvent(
      JSON.stringify({ type: "turn_failed", error_message: "turn failed: AgentError::Model", error_kind: "Model" }),
    );
    const transcript = transcriptOf(shell);
    expect(transcript).toContain("⏹ interrupted");
    expect(transcript.match(/⏹/g)).toHaveLength(1);
    expect(transcript).not.toContain("turn failed: AgentError::Model");
  });

  test("an unrequested turn_failed still renders the router's error notice", () => {
    const { shell } = makeShell();
    (shell as any).handleObserverEvent(
      JSON.stringify({ type: "turn_failed", error_message: "turn failed: AgentError::Session", error_kind: "Session" }),
    );
    const transcript = transcriptOf(shell);
    expect(transcript).toContain("turn failed: AgentError::Session");
    expect(transcript).not.toContain("⏹");
  });
});

describe("/compact command rendering", () => {
  function makeCompactShell(
    invoke: (id: string, args: string) => Promise<string>,
    busy = false,
  ): TerminalShell {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [],
      invokeCommand: invoke,
      operationSnapshot: {
        busy,
        phase: busy ? "running" : "idle",
        ...(busy ? { id: 1, kind: "turn" } : {}),
        interruptible: busy,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });
    return shell;
  }

  function transcriptOf(shell: TerminalShell): string {
    return (shell as any).transcript.render(200).join("\n");
  }

  test("success renders the typed summary when no wire finalize fired", async () => {
    const shell = makeCompactShell(async () =>
      JSON.stringify({ type: "success", structured: { ok: true, mode: "Replace", messages_after: 3 } }),
    );
    await (shell as any).runCompactCommand("");
    expect(transcriptOf(shell)).toContain("context compacted (Replace, 3 messages)");
  });

  test("a cancelled compact renders the interrupt from the typed outcome", async () => {
    const shell = makeCompactShell(async () =>
      JSON.stringify({ type: "failure", reason: "compact cancelled", structured: { error_kind: "cancelled" } }),
    );
    await (shell as any).runCompactCommand("");
    const transcript = transcriptOf(shell);
    expect(transcript).toContain("⏹ compact interrupted");
    expect(transcript).not.toContain("/compact failed");
  });

  test("a wire finalize during the command suppresses the outcome display", async () => {
    const shell = makeCompactShell(async () => {
      (shell as any).finalizedOperations += 1;
      return JSON.stringify({ type: "failure", reason: "compact cancelled", structured: { error_kind: "cancelled" } });
    });
    await (shell as any).runCompactCommand("");
    const transcript = transcriptOf(shell);
    expect(transcript).not.toContain("⏹ compact interrupted");
    expect(transcript).not.toContain("/compact failed");
  });

  test("a failing compact surfaces the reason when no finalize event fired", async () => {
    const shell = makeCompactShell(async () =>
      JSON.stringify({ type: "failure", reason: "provider rejected the compact window", structured: { error_kind: "error" } }),
    );
    await (shell as any).runCompactCommand("");
    expect(transcriptOf(shell)).toContain("/compact failed: provider rejected the compact window");
  });

  test("mid-turn compact shows the finalize wait from application operation state", async () => {
    const shell = makeCompactShell(
      async () =>
        JSON.stringify({ type: "success", structured: { ok: true, mode: "Replace", messages_after: 1 } }),
      true,
    );
    await (shell as any).runCompactCommand("");
    expect(transcriptOf(shell)).toContain(
      "⏸ /compact — waiting for the running operation to finish cleanup",
    );
  });
});

describe("submit-path pending spinner", () => {
  const snapshot = (state: "ready" | "running") => ({
    state,
    setup: { providers: [], oauthProviders: [] },
    sessionId: "session-1",
  });

  /** Stub application whose started submission parks until the test settles it. */
  function makeTurnStub(): {
    shell: TerminalShell;
    resolveTurn: (value: string) => void;
    rejectTurn: (error: unknown) => void;
  } {
    const { shell } = makeShell();
    let resolveTurn: (value: string) => void = () => {};
    let rejectTurn: (error: unknown) => void = () => {};
    let operation = {
      busy: false,
      phase: "idle",
      interruptible: false,
      followUpsQueued: 0,
      compactPending: false,
      shuttingDown: false,
    } as any;
    const turn = new Promise<string>((resolve, reject) => {
      resolveTurn = resolve;
      rejectTurn = reject;
    });
    const settleReady = () => {
      operation = {
        busy: false,
        phase: "idle",
        interruptible: false,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      };
      (shell as any).handleSnapshot(snapshot("ready"));
    };
    const completion = turn.then(
      (value) => {
        settleReady();
        return value;
      },
      (error) => {
        settleReady();
        throw error;
      },
    );
    (shell as any).attachApplication({
      listCommands: () => [],
      get operationSnapshot() {
        return operation;
      },
      submitUserInput: async () => {
        operation = {
          busy: true,
          phase: "running",
          id: 1,
          kind: "turn",
          interruptible: true,
          followUpsQueued: 0,
          compactPending: false,
          shuttingDown: false,
        };
        (shell as any).handleSnapshot(snapshot("running"));
        return { kind: "started", completion };
      },
    });
    (shell as any).handleSnapshot(snapshot("ready"));
    return { shell, resolveTurn, rejectTurn };
  }

  /** Let submit's awaits reach the application submission boundary. */
  async function flushMicrotasks(ticks = 5): Promise<void> {
    for (let i = 0; i < ticks; i += 1) await Promise.resolve();
  }

  function statusOf(shell: TerminalShell): { count: number; rendered: string } {
    const wrapper = (shell as any).statusWrapper;
    return {
      count: (wrapper.children as unknown[]).length,
      rendered: wrapper.render(80).join("\n"),
    };
  }

  test("the working spinner follows application running state before any wire event", async () => {
    const { shell, resolveTurn } = makeTurnStub();
    const done = shell.submit("hello");
    try {
      await flushMicrotasks();
      expect((shell as any).operationBusy).toBe(true);
      expect(statusOf(shell).count).toBe(1);
      expect(statusOf(shell).rendered).toContain("starting");
    } finally {
      resolveTurn("done");
      await done;
    }
    expect((shell as any).operationBusy).toBe(false);
    expect(statusOf(shell).count).toBe(0);
    expect((shell as any).statusLoader.intervalId).toBeNull();
  });

  test("turn_started swaps the application pending state for thinking without duplicating the status node", async () => {
    const { shell, resolveTurn } = makeTurnStub();
    const done = shell.submit("hello");
    try {
      await flushMicrotasks();
      expect(statusOf(shell).rendered).toContain("starting");
      (shell as any).handleObserverEvent('{"type":"turn_started"}');
      const status = statusOf(shell);
      expect(status.count).toBe(1);
      expect(status.rendered).toContain("thinking");
      expect(status.rendered).not.toContain("starting");
    } finally {
      (shell as any).handleObserverEvent('{"type":"turn_completed"}');
      resolveTurn("done");
      await done;
    }
    expect(statusOf(shell).count).toBe(0);
    expect((shell as any).statusLoader.intervalId).toBeNull();
  });

  test("a bridge rejection clears starting from the application ready transition without a wire failure dependency", async () => {
    const { shell, rejectTurn } = makeTurnStub();
    const done = shell.submit("hello");
    await flushMicrotasks();
    expect(statusOf(shell).count).toBe(1);
    rejectTurn(new Error("bridge exploded"));
    await done;
    expect((shell as any).operationBusy).toBe(false);
    expect(statusOf(shell).count).toBe(0);
    expect((shell as any).statusLoader.intervalId).toBeNull();
    expect((shell as any).transcript.render(200).join("\n")).toContain(
      "bridge exploded",
    );
  });

  test("a host preflight rejection never creates a synthetic starting state", async () => {
    const { shell } = makeShell();
    const loaderBefore = (shell as any).statusLoader.intervalId;
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: true,
        phase: "running",
        id: 7,
        kind: "turn",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
      submitUserInput: async () => {
        throw new Error("a turn is already running");
      },
    });
    await shell.submit("hello");
    expect(statusOf(shell).count).toBe(0);
    // The rejection must not create a new loader lifecycle. Loader's own
    // construction policy is an implementation detail of pi-tui.
    expect((shell as any).statusLoader.intervalId).toBe(loaderBefore);
    expect((shell as any).transcript.render(200).join("\n")).toContain(
      "a turn is already running",
    );
  });

  test("ESC delegates to application cancellation even when no shell-local turn flag exists", () => {
    const { shell } = makeShell();
    let interrupts = 0;
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: true,
        phase: "running",
        id: 9,
        kind: "turn",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
      interruptActiveTurn: () => {
        interrupts += 1;
        return true;
      },
    });
    expect((shell as any).handleInput("\u001b")).toEqual({ consume: true });
    expect(interrupts).toBe(1);
  });
});

describe("queued input delivery (serial)", () => {
  const transcriptText = (shell: TerminalShell): string =>
    (shell as any).transcript.render(200).join("\n");
  const echo = { render: () => [], invalidate: () => {} } as never;

  /** Stub application whose submission is queued under a host-local id. */
  const queueApp = (id: string) => ({
    submitUserInput: async () => ({ kind: "queued", id }),
  });

  async function queueOne(
    shell: TerminalShell,
    id: string,
    prompt = "follow up",
  ): Promise<void> {
    await (shell as any).submitApplicationInput(
      queueApp(id),
      prompt,
      prompt,
      echo,
    );
  }

  test("a queued bubble is promoted by the TurnStarted of its own turn", async () => {
    const { shell } = makeShell();
    await queueOne(shell, "input_1");
    expect(transcriptText(shell)).toContain("· queued");

    // Serial delivery: the application starts the queued input as a fresh
    // turn, so that turn's TurnStarted is the only promotion anchor.
    (shell as any).handleObserverEvent('{"type":"turn_started"}');

    const text = transcriptText(shell);
    expect(text).not.toContain("· queued");
    expect(text).not.toContain("未送达");
    expect(text).toContain("> follow up");
    expect((shell as any).queuedPrompts).toHaveLength(0);
    expect((shell as any).queuedPromptById.size).toBe(0);
  });

  test("queued bubbles are promoted oldest-first, one per TurnStarted", async () => {
    const { shell } = makeShell();
    await queueOne(shell, "input_1", "first queued");
    await queueOne(shell, "input_2", "second queued");
    expect(transcriptText(shell).match(/· queued/g) ?? []).toHaveLength(2);

    (shell as any).handleObserverEvent('{"type":"turn_started"}');
    let text = transcriptText(shell);
    expect(text.match(/· queued/g) ?? []).toHaveLength(1);
    expect(text).toContain("> first queued");
    expect(text).toContain("> second queued · queued");

    (shell as any).handleObserverEvent('{"type":"turn_started"}');
    text = transcriptText(shell);
    expect(text).not.toContain("· queued");
    expect(text).toContain("> first queued");
    expect(text).toContain("> second queued");
    expect((shell as any).queuedPrompts).toHaveLength(0);
    expect((shell as any).queuedPromptById.size).toBe(0);
  });

  test("an applied receipt naming an Agent command id never settles a host-local bubble", async () => {
    const { shell } = makeShell();
    await queueOne(shell, "input_1");
    // cetas never enqueues a follow-up, so no queued bubble is keyed by an
    // Agent command id: an applied turn/step receipt must leave it pending.
    for (const delivery of ["turn", "step"] as const) {
      (shell as any).handleObserverEvent(
        JSON.stringify({
          type: "message_applied",
          command_id: "follow_up_1",
          delivery,
        }),
      );
    }
    expect(transcriptText(shell)).toContain("· queued");
    expect((shell as any).queuedPrompts).toHaveLength(1);

    // Its own turn is still the promotion anchor.
    (shell as any).handleObserverEvent('{"type":"turn_started"}');
    expect(transcriptText(shell)).not.toContain("· queued");
    expect((shell as any).queuedPrompts).toHaveLength(0);
  });

  test("message_undelivered warns and is never promoted by a later turn_started", async () => {
    const { shell } = makeShell();
    await queueOne(shell, "input_4");
    (shell as any).handleObserverEvent(
      JSON.stringify({
        type: "message_undelivered",
        command_id: "input_4",
        delivery: "turn",
        reason: "delivery attempts exhausted",
      }),
    );

    const warned = transcriptText(shell);
    expect(warned).toContain("未送达：delivery attempts exhausted");
    expect(warned).not.toContain("· queued");
    // The bubble left both host indexes, so nothing can promote it later.
    expect((shell as any).queuedPrompts).toHaveLength(0);
    expect((shell as any).queuedPromptById.size).toBe(0);

    (shell as any).handleObserverEvent('{"type":"turn_started"}');
    const afterPromote = transcriptText(shell);
    expect(afterPromote).toContain("未送达：delivery attempts exhausted");
  });

  test("a turn that ends leaves the queued bubbles pending: the host retries them", async () => {
    const { shell } = makeShell();
    await queueOne(shell, "input_5", "retry me");
    expect(transcriptText(shell)).toContain("· queued");

    // The parent turn settles (rejects). The application owns the pending
    // queue now and re-delivers those inputs one at a time, so a turn ending
    // is NOT an undelivered verdict and must not settle the bubble terminally.
    await (shell as any).submitApplicationInput(
      {
        submitUserInput: async () => ({
          kind: "started",
          completion: Promise.reject(new Error("turn failed")),
        }),
      },
      "parent",
      "parent",
      echo,
    );

    const text = transcriptText(shell);
    expect(text).toContain("· queued");
    expect(text).not.toContain("未送达");
    expect((shell as any).queuedPrompts).toHaveLength(1);

    // The re-delivered input's own turn promotes it through the normal anchor.
    (shell as any).handleObserverEvent('{"type":"turn_started"}');
    const promoted = transcriptText(shell);
    expect(promoted).not.toContain("· queued");
    expect(promoted).toContain("> retry me");
    expect((shell as any).queuedPrompts).toHaveLength(0);
  });

  test("a terminal verdict keyed by the host-local id settles the bubble", async () => {
    const { shell } = makeShell();
    // Serial delivery never produces an Agent receipt, so only the
    // host-local queue id can settle a terminal verdict.
    await queueOne(shell, "input_9");
    (shell as any).handleObserverEvent(
      JSON.stringify({
        type: "message_undelivered",
        command_id: "input_9",
        delivery: "turn",
        reason: "delivery attempts exhausted",
      }),
    );

    const text = transcriptText(shell);
    expect(text).toContain("未送达：delivery attempts exhausted");
    expect(text).not.toContain("· queued");
    expect((shell as any).queuedPrompts).toHaveLength(0);
    expect((shell as any).queuedPromptById.size).toBe(0);
  });
});

describe("command status restore on finish", () => {
  const statusText = (shell: TerminalShell): string =>
    (shell as unknown as { statusLoader: { render(width: number): string[] } }).statusLoader
      .render(80)
      .join("\n");

  test("a finished command restores the turn status while the operation is busy", () => {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: true,
        phase: "running",
        id: 1,
        kind: "turn",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });
    (shell as any).setTurnStatus("working", "thinking");
    (shell as any).setCommandStatus("running /permission");
    (shell as any).clearCommandStatus();
    const rendered = statusText(shell);
    expect(rendered).toContain("thinking");
    expect(rendered).not.toContain("running /permission");
  });

  test("a finished command clears the status once the app is settled", () => {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: false,
        phase: "idle",
        interruptible: false,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });
    (shell as any).setTurnStatus("working", "thinking");
    (shell as any).setCommandStatus("running /permission");
    (shell as any).clearCommandStatus();
    expect(
      (shell as unknown as { statusWrapper: { children: unknown[] } }).statusWrapper.children,
    ).toHaveLength(0);
  });

  test("a busy operation without a recorded turn status falls back to working", () => {
    const { shell } = makeShell();
    (shell as any).attachApplication({
      listCommands: () => [],
      operationSnapshot: {
        busy: true,
        phase: "running",
        id: 1,
        kind: "turn",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });
    (shell as any).setCommandStatus("running /permission");
    (shell as any).clearCommandStatus();
    expect(statusText(shell)).toContain("working");
    expect(statusText(shell)).not.toContain("running /permission");
  });
});

describe("stopForHostFault", () => {
  test("stops animation and ignores late callbacks without repainting", async () => {
    const { shell, tui } = makeShell();
    let renders = 0;
    tui.requestRender = () => { renders += 1; };
    shell.stopForHostFault(true);
    shell.callbacks.observerCallback(JSON.stringify({ type: "turn_started" }));
    shell.surfaceNotice("late update");
    await new Promise((resolve) => setTimeout(resolve, 120));
    expect(renders).toBe(0);
  });

  test("a pending graceful drain cannot repaint after fatal teardown", async () => {
    const { shell, tui } = makeShell();
    let finish!: () => void;
    const drain = new Promise<void>((resolve) => { finish = resolve; });
    shell.attachApplication({ listCommands: () => [], cancelCurrentOperation: () => {}, shutdown: () => drain } as any);
    const shutdown = shell.shutdown();
    shell.stopForHostFault(true);
    let renders = 0;
    tui.requestRender = () => { renders += 1; };
    finish();
    await shutdown;
    expect(renders).toBe(0);
  });
});

describe("requestShutdown escalation", () => {
  /** Shell whose attached app never finishes shutting down. */
  function makeHangingShell(forceExitDelayMs: number): {
    shell: TerminalShell;
    exits: number[];
  } {
    const terminal = {
      write: () => {},
      hideCursor: () => {},
      showCursor: () => {},
      clearScreen: () => {},
      cursorTo: () => {},
      getRows: () => 40,
      getColumns: () => 120,
    };
    const tui = new TuiMainScreen(terminal as never);
    const sessionsDir = mkdtempSync(join(tmpdir(), "cetas-shell-test-"));
    const exits: number[] = [];
    const shell = new TerminalShell({
      tui,
      cwd: "/tmp",
      sessionsDir,
      maxToolRounds: 8,
      initialSessionId: "2026-09-01T00-00-00-000Z_deadbeef",
      onExit: (code) => exits.push(code),
      forceExitDelayMs,
    });
    (shell as any).attachApplication({
      listCommands: () => [],
      cancelCurrentOperation: () => {},
      shutdown: () => new Promise<void>(() => {}),
    });
    return { shell, exits };
  }

  /** Swap console.error for a recorder; call restore() when done. */
  function captureError(): { errors: string[]; restore(): void } {
    const errors: string[] = [];
    const original = console.error;
    console.error = (...args: unknown[]) => {
      errors.push(args.map((item) => String(item)).join(" "));
    };
    return {
      errors,
      restore: () => {
        console.error = original;
      },
    };
  }

  test("a second request while the drain is pending forces the exit", () => {
    const { shell, exits } = makeHangingShell(60_000);
    const captured = captureError();
    try {
      shell.requestShutdown(0);
      expect(exits).toEqual([]);
      shell.requestShutdown(0);
      expect(exits).toEqual([0]);
      expect(captured.errors.join("\n")).toContain("forced by repeated interrupt");
    } finally {
      captured.restore();
    }
  });

  test("the watchdog forces the exit when the graceful drain stalls", async () => {
    const { shell, exits } = makeHangingShell(20);
    const captured = captureError();
    try {
      shell.requestShutdown(0);
      expect(exits).toEqual([]);
      await new Promise((resolve) => setTimeout(resolve, 80));
      expect(exits).toEqual([0]);
      expect(captured.errors.join("\n")).toContain("shutdown timed out");
    } finally {
      captured.restore();
    }
  });
});

describe("ctrl+c exit confirmation and farewell", () => {
  function makeExitShell(): { shell: TerminalShell; exits: number[] } {
    const terminal = {
      write: () => {},
      hideCursor: () => {},
      showCursor: () => {},
      clearScreen: () => {},
      cursorTo: () => {},
      getRows: () => 40,
      getColumns: () => 120,
    };
    const tui = new TuiMainScreen(terminal as never);
    const sessionsDir = mkdtempSync(join(tmpdir(), "cetas-shell-test-"));
    const exits: number[] = [];
    const shell = new TerminalShell({
      tui,
      cwd: "/tmp",
      sessionsDir,
      maxToolRounds: 8,
      initialSessionId: "2026-09-01T00-00-00-000Z_deadbeef",
      onExit: (code) => exits.push(code),
    });
    (shell as any).attachApplication({
      listCommands: () => [],
      cancelCurrentOperation: () => {},
      shutdown: async () => {},
    });
    return { shell, exits };
  }

  function captureStdout(): { output: string[]; restore(): void } {
    const output: string[] = [];
    const original = process.stdout.write;
    process.stdout.write = ((chunk: unknown) => {
      output.push(String(chunk));
      return true;
    }) as typeof process.stdout.write;
    return {
      output,
      restore: () => {
        process.stdout.write = original;
      },
    };
  }

  async function waitForExit(exits: number[]): Promise<void> {
    for (let i = 0; i < 100 && exits.length === 0; i++) {
      await new Promise((resolve) => setTimeout(resolve, 5));
    }
  }

  test("ctrl+c needs a second press within the window and prints the session id", async () => {
    const { shell, exits } = makeExitShell();
    const captured = captureStdout();
    try {
      expect((shell as any).handleInput("\x03")).toEqual({ consume: true });
      expect(exits).toEqual([]);
      expect(typeof (shell as any).exitConfirmAt).toBe("number");
      expect((shell as any).handleInput("\x03")).toEqual({ consume: true });
      await waitForExit(exits);
      expect(exits).toEqual([0]);
      expect(captured.output.join("")).toContain("2026-09-01T00-00-00-000Z_deadbeef");
    } finally {
      captured.restore();
      (shell as any).clearExitConfirm();
    }
  });

  test("ctrl+c confirmation expires after its window", () => {
    const { shell, exits } = makeExitShell();
    try {
      (shell as any).handleInput("\x03");
      (shell as any).exitConfirmAt = Date.now() - 2_001;
      (shell as any).handleInput("\x03");
      expect(exits).toEqual([]);
      expect((shell as any).exitConfirmAt).toBeGreaterThan(Date.now() - 2_000);
    } finally {
      (shell as any).clearExitConfirm();
    }
  });

  test("/exit exits immediately and prints the session id", async () => {
    const { shell, exits } = makeExitShell();
    const captured = captureStdout();
    try {
      (shell as any).slashHandlers.exit("");
      await waitForExit(exits);
      expect(exits).toEqual([0]);
      expect(captured.output.join("")).toContain("2026-09-01T00-00-00-000Z_deadbeef");
    } finally {
      captured.restore();
    }
  });

  test("formatFarewell includes the session id or a localized fallback", () => {
    expect(formatFarewell("session-9")).toContain("session-9");
    expect(formatFarewell("")).toContain(t("exit.no_session"));
    expect(formatFarewell("session-9")).not.toContain("{session}");
  });
});

/**
 * Core projection customs (frozen posoco.operation/wakeup/tasks/decision)
 * route to their dedicated surfaces and never fall into the generic
 * `· source/label` transcript notice.
 */
describe("core projection events", () => {
  /** Drive one observer event through the shell's lenient parse. */
  function feed(shell: TerminalShell, event: Record<string, unknown>): void {
    (shell as unknown as {
      handleObserverEvent(eventJson: string): void;
    }).handleObserverEvent(JSON.stringify(event));
  }

  function custom(
    source: string,
    label: string,
    data: Record<string, unknown>,
  ): Record<string, unknown> {
    return { type: "custom", source, label, data };
  }

  test("executing wakeups render as an ambient line, never as a transcript notice", () => {
    const { shell } = makeShell();
    feed(
      shell,
      custom("posoco.wakeup", "wakeup_executing", {
        ticket_id: "t1",
        session: "2026-09-01T00-00-00-000Z_deadbeef",
        tag: "build-watch",
        extension_id: "posoco_ext_subagent",
        ticket_enqueued_at: 1,
        envelope: "[posoco-wakeup tag=build-watch] build failed",
      }),
    );
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).toContain("wakeup envelope — environment signal");
    expect(transcript).toContain("[posoco-wakeup tag=build-watch] build failed");
    expect(transcript).not.toContain("posoco.wakeup/wakeup_executing");
    // The ambient header (state-driven, so it restores after rebuilds).
    const header = (shell as any).liveActivities.render(120).join("\n");
    expect(header).toContain("wakeup build-watch · running (environment)");
    // A repeated executing event neither duplicates the notice nor changes state.
    feed(
      shell,
      custom("posoco.wakeup", "wakeup_executing", {
        ticket_id: "t1",
        session: "2026-09-01T00-00-00-000Z_deadbeef",
        tag: "build-watch",
        extension_id: "posoco_ext_subagent",
        ticket_enqueued_at: 1,
      }),
    );
    const after = (shell as any).transcript.render(200).join("\n");
    expect(after.match(/wakeup envelope — environment signal/g)).toHaveLength(1);
  });

  test("outcome receipts raise the pending-delivery line without transcript noise", () => {
    const { shell } = makeShell();
    feed(
      shell,
      custom("posoco.tasks", "background_outcome_ready", {
        task_id: "task_1",
        session: "2026-09-01T00-00-00-000Z_deadbeef",
        extension_id: "posoco_ext_subagent",
        label: "explore",
        status: "completed",
      }),
    );
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).not.toContain("posoco.tasks/background_outcome_ready");
    const header = (shell as any).liveActivities.render(120).join("\n");
    expect(header).toContain("⧗ 1 background result pending delivery");
  });

  test("only decision failures render, bounded and payload-free", () => {
    const { shell } = makeShell();
    feed(
      shell,
      custom("posoco.decision", "decision_failed", {
        call_id: "d1",
        consumer: "posoco_ext_permission",
        provider: "auto_allow",
        purpose: "tool_gate",
        failure_mode: "fail_closed",
        state: "SECRET-REQUEST-BODY",
      }),
    );
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).toContain("decision failed");
    expect(transcript).toContain("posoco_ext_permission→auto_allow");
    expect(transcript).toContain("purpose tool_gate");
    expect(transcript).not.toContain("SECRET-REQUEST-BODY");
    expect(transcript).not.toContain("posoco.decision/decision_failed");

    const before = (shell as any).transcript.children.length;
    feed(
      shell,
      custom("posoco.decision", "decision_completed", {
        call_id: "d2",
        consumer: "posoco_ext_permission",
      }),
    );
    expect((shell as any).transcript.children.length).toBe(before);
  });

  test("posoco.operation events stay silent — the application layer owns them", () => {
    const { shell } = makeShell();
    const before = (shell as any).transcript.children.length;
    feed(
      shell,
      custom("posoco.operation", "operation_started", {
        operation_id: "agent_wakeup_w1",
        session: "2026-09-01T00-00-00-000Z_deadbeef",
        origin: "wakeup",
      }),
    );
    expect((shell as any).transcript.children.length).toBe(before);
    expect((shell as any).transcript.render(200)).not.toContain("posoco.operation");
  });

  test("a malformed core projection payload degrades visibly instead of guessing", () => {
    const { shell } = makeShell();
    feed(
      shell,
      custom("posoco.wakeup", "wakeup_executing", {
        session: "s1",
        tag: "no-ticket",
        extension_id: "e",
      }),
    );
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).toContain("degraded UI event");
    expect(transcript).toContain("ticket_id");
  });

  test("foreign customs keep the generic notice", () => {
    const { shell } = makeShell();
    feed(shell, custom("posoco.oauth", "progress", { message: "waiting" }));
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).toContain("· posoco.oauth/progress");
  });
});

describe("wakeup envelope restore", () => {
  test("a replayed wakeup turn shows the envelope as an environment signal, not user input", () => {
    const { shell } = makeShell();
    // resumeSession repoints the app; a duck-typed double is enough here.
    (shell as any).attachApplication({
      listCommands: () => [],
      setSession: () => {},
    });
    const target = "2026-09-02T00-00-00-000Z_deadbeef";
    writeFileSync(
      join(
        (shell as unknown as { sessionsDir: string }).sessionsDir,
        `${target}.jsonl`,
      ),
      [
        JSON.stringify({ version: 1 }),
        JSON.stringify({
          role: "user",
          content: [{ type: "text", text: "[posoco-wakeup tag=build-watch] build failed" }],
        }),
        JSON.stringify({
          role: "assistant",
          content: [{ type: "text", text: "rebuilt; tests pass." }],
        }),
      ].join("\n") + "\n",
    );
    (shell as unknown as { resumeSession(id: string): void }).resumeSession(target);
    const transcript = (shell as any).transcript.render(200).join("\n");
    expect(transcript).toContain("◌ wakeup envelope");
    expect(transcript).toContain("[posoco-wakeup tag=build-watch] build failed");
  });
});

describe("welcome screen lifecycle", () => {
  test("initial setup is shown in the header and readiness swaps the guidance", () => {
    const { shell } = makeShell();
    const setup = { providers: [], oauthProviders: [] };
    shell.handleSnapshot({ state: "needs_setup", setup, sessionId: "test" });
    expect((shell as any).welcomeHeader.render(88).join("\n")).toContain("/login");
    expect((shell as any).setupStatus.children).toHaveLength(0);
    expect((shell as any).transcript.children).toHaveLength(0);
    shell.handleSnapshot({ state: "ready", sessionId: "test", setup: {
      ...setup, activeModelId: "test-model", providers: [{
        id: "test-model", label: "Chosen model", provider: "test", model: "model",
        active: true, efforts: [], oauth: false,
      }],
    } });
    // The identity refresh dropped the model row from the welcome card;
    // readiness now swaps the guidance line instead.
    const ready = (shell as any).welcomeHeader.render(88).join("\n");
    expect(ready).toContain("Describe a task to begin.");
    expect(ready).not.toContain("/login");
  });

  test("only accepted prompts collapse the welcome; a new session restores it", async () => {
    const { shell } = makeShell();
    const ui = shell as any;
    const echo = { render: () => [], invalidate: () => {} };
    await ui.submitApplicationInput({ submitUserInput: async () => { throw new Error("not configured"); } }, "hi", "hi", echo);
    expect(ui.welcomeHeader.compact).toBe(false);
    await ui.submitApplicationInput({ submitUserInput: async () => ({ kind: "full" }) }, "hi", "hi", echo);
    expect(ui.welcomeHeader.compact).toBe(false);
    await ui.submitApplicationInput({ submitUserInput: async () => ({ kind: "started", completion: Promise.resolve("") }) }, "hi", "hi", echo);
    expect(ui.welcomeHeader.compact).toBe(true);
    let next = "";
    ui.attachApplication({ listCommands: () => [], setSession: (id: string) => { next = id; } });
    await ui.startNewSession();
    expect(next).not.toBe("");
    expect(ui.transcript.children).toHaveLength(0);
    expect(ui.welcomeHeader.compact).toBe(false);
  });
});


describe("OSC 7501 terminal lifecycle reports", () => {
  test("startup, turn and readiness are coalesced and do not leak turn text", () => {
    const { shell, tui } = makeShell();
    const statuses: Array<{ state: string; message?: string; kind?: string }> = [];
    (tui.terminal as any).setProgramStatus = (status: typeof statuses[number]) => statuses.push(status);
    const snapshot = (state: "ready" | "running") =>
      ({ state, sessionId: "test", setup: { providers: [], oauthProviders: [] } }) as never;
    (shell as any).publishProgramStatus();
    expect(statuses.at(-1)).toMatchObject({state: "working", message: "Starting"});
    shell.handleSnapshot(snapshot("ready"));
    expect(statuses.at(-1)?.state).toBe("idle");
    const writes = statuses.length;
    shell.handleSnapshot(snapshot("ready"));
    expect(statuses.length).toBe(writes);
    (shell as any).setTurnStatus("working", "secret prompt with token sk-private");
    expect(statuses.at(-1)).toMatchObject({state: "working", message: "Working"});
    expect(statuses.at(-1)?.message).not.toContain("secret");
    (shell as any).setTurnStatus("idle");
    expect(statuses.at(-1)?.state).toBe("idle");
  });

  test("concurrent UI requests yield blocked then restore the running state", async () => {
    const { shell, tui } = makeShell();
    const statuses: Array<{ state: string; kind?: string }> = [];
    (tui.terminal as any).setProgramStatus = (status: typeof statuses[number]) => statuses.push(status);
    shell.handleSnapshot({ state:"running", sessionId:"test", setup:{providers:[],oauthProviders:[]} } as never);
    const releases: Array<(value: string) => void> = [];
    (shell as any).handleUiRequest = () => new Promise<string>(resolve => { releases.push(resolve); });
    const question = shell.callbacks.requestCallback!(JSON.stringify({type:"ui_request",request:{type:"confirm"}}));
    expect(statuses.at(-1)).toMatchObject({state:"blocked",kind:"question"});
    const auth = shell.callbacks.requestCallback!(JSON.stringify({type:"auth_prompt"}));
    expect(statuses.at(-1)).toMatchObject({state:"blocked",kind:"auth"});
    releases[1]("{}");
    await auth;
    expect(statuses.at(-1)).toMatchObject({state:"blocked",kind:"question"});
    releases[0]("{}");
    await question;
    expect(statuses.at(-1)?.state).toBe("working");
    await shell.shutdown();
    expect(statuses.at(-1)?.state).toBe("clear");
  });

  test("missing OSC capability is a no-op", () => {
    const { shell } = makeShell();
    expect(() => shell.handleSnapshot({state:"ready",sessionId:"test",setup:{providers:[],oauthProviders:[]}} as never))
      .not.toThrow();
  });
});


describe("Gate 3 full-screen virtual transcript integration", () => {
  test("AltScreen shell installs a virtualized transcript and keeps controls in the layout", () => {
    const terminal = {
      columns: 100, rows: 32, kittyProtocolActive: false,
      write: () => {}, start: () => {}, stop: () => {},
      drainInput: async () => {}, moveBy: () => {},
      hideCursor: () => {}, showCursor: () => {},
      clearScreen: () => {}, clearLine: () => {}, clearFromCursor: () => {},
      setTitle: () => {}, setProgress: () => {}, setProgramStatus: () => {},
    };
    const tui = new TuiAltScreen(terminal as never);
    const shell = new TerminalShell({
      tui, cwd: "/tmp", sessionsDir: "/tmp", maxToolRounds: 8,
      initialSessionId: "test-virtual-session",
    });
    const doc = (shell as any).virtualTranscript;
    expect(doc).toBeDefined();
    const transcript = (shell as any).transcript;
    for (let i = 0; i < 10000; i++) transcript.addChild({
      render: () => [String(i)], invalidate() {},
    });
    doc[Symbol.for("@earendil-works/pi-tui/layout-node")]();
    expect(doc.stats.mountedItems).toBeLessThan(40);
    expect(doc.stats.totalItems).toBe(10000);
    transcript.clear();
    doc.reset();
    doc[Symbol.for("@earendil-works/pi-tui/layout-node")]();
    expect(doc.stats.totalItems).toBe(0);
  });
});

describe("final product command discovery", () => {
  test("/board is visible before Agent composition and /workflow is not a local route", () => {
    const names = localSlashAutocompleteItems().map(entry => entry.label);
    expect(names).toContain("/board");
    expect(names).not.toContain("/workflow");
    expect(matchLocalSlash("/board")?.id).toBe("board");
    expect(matchLocalSlash("/board.stop")?.id).toBe("board.stop");
    // The Board keeps its internal `board.workflow` command; only the
    // user-facing /workflow spelling is gone.
    expect(matchLocalSlash("/workflow")).toBeUndefined();
  });

  test("typing /workflow is an ordinary unknown command, not a second workflow UI", async () => {
    const { shell } = makeShell();
    const invocations: Array<{ command: string; args: string }> = [];
    (shell as any).attachApplication({
      listCommands: () => [],
      invokeCommand: async (command: string, args: string) => {
        invocations.push({ command, args });
        return JSON.stringify({ type: "failure", reason: "unknown_command" });
      },
      operationSnapshot: {
        busy: false,
        phase: "idle",
        interruptible: true,
        followUpsQueued: 0,
        compactPending: false,
        shuttingDown: false,
      },
    });

    await (shell as any).dispatchSlash("/workflow");

    // Ordinary extension fallback: the local shell never opens a workflow UI.
    expect(invocations).toEqual([{ command: "workflow", args: "{}" }]);
  });
});

describe("/board activation note", () => {
  /** A started application whose bridge records the prompts the model sees. */
  function activationApp(home: string, prompts: string[]): CetasApplication {
    return new CetasApplication({
      bridge: {
        describeSetup: async () => ({
          providers: [
            {
              id: "deepseek/chat",
              label: "DeepSeek Chat",
              provider: "deepseek",
              model: "deepseek-chat",
              active: true,
              efforts: [],
              oauth: false,
            },
          ],
          oauthProviders: [],
          activeModelId: "deepseek/chat",
        }),
        createAgent: async () => ({ id: "agent" }),
        runTurn: async (_agent, prompt) => {
          prompts.push(prompt);
          return "reply";
        },
        cancelPendingRateLimit: () => undefined,
        shutdown: async () => undefined,
        listCommands: () => [],
        invokeCommand: async () =>
          JSON.stringify({ type: "success", structured: {} }),
        rewind: async () => undefined,
      },
      config: { cwd: "/tmp", maxToolRounds: 4, home },
      callbacks: {
        observerCallback: () => undefined,
        renderCallback: () => undefined,
        requestCallback: async () => "",
      },
      initialSessionId: "session-board",
    });
  }

  function workflowsHome(): string {
    const home = mkdtempSync(join(tmpdir(), "cetas-board-home-"));
    mkdirSync(join(home, ".cetas"), { recursive: true });
    writeFileSync(
      join(home, ".cetas", "settings.json"),
      JSON.stringify({ workflow: { enabled: true } }),
    );
    return home;
  }

  test("opening the Board arms one note that a reopen does not duplicate", async () => {
    const home = workflowsHome();
    const prompts: string[] = [];
    const app = activationApp(home, prompts);
    const { shell } = makeShell("hello", home);
    await app.start();
    shell.attachApplication(app);
    try {
      await (shell as any).runBoardEntrance("");
      // Reopening the dashboard before the next turn keeps the same pending
      // note: activation is a one-time event for the prompt stream.
      await (shell as any).runBoardEntrance("");

      const submission = await app.submitUserInput("inspect provenance");
      if (submission.kind !== "started") throw new Error("expected a fresh turn");
      await submission.completion;

      expect(prompts).toEqual([`${BOARD_ACTIVATION_NOTE}\n\ninspect provenance`]);
      const activations = prompts[0]!.match(/\[Board activated\]/g) ?? [];
      expect(activations).toHaveLength(1);
    } finally {
      await closeWorkflowBoard(app);
      await app.shutdown();
    }
  });

  test("a Board that never opens does not arm the note", async () => {
    const home = mkdtempSync(join(tmpdir(), "cetas-board-home-off-"));
    const prompts: string[] = [];
    const app = activationApp(home, prompts);
    const { shell } = makeShell("hello", home);
    await app.start();
    shell.attachApplication(app);
    // Workflows stay disabled; the enable prompt is dismissed, so no Board and
    // no note.
    (shell as any).authPromptOverlay = {
      request: async () => "cancel",
    };
    try {
      await (shell as any).runBoardEntrance("");
      const submission = await app.submitUserInput("plain");
      if (submission.kind !== "started") throw new Error("expected a fresh turn");
      await submission.completion;
      expect(prompts).toEqual(["plain"]);
    } finally {
      await app.shutdown();
    }
  });
});

describe("/sessions folder scope and cross-folder resume", () => {
  /** App double whose catalog/titles/setSession calls are recorded. */
  function attachSessionApp(
    shell: TerminalShell,
    options: { catalog?: unknown; titles?: unknown } = {},
  ): { setSessions: string[]; shutdown: number } {
    const setSessions: string[] = [];
    const state = { shutdown: 0 };
    const app = {
      listCommands: () => [],
      state: "ready",
      snapshot: () => ({ state: "ready", setup: { providers: [], warnings: [] } }),
      setSession: (id: string) => setSessions.push(id),
      shutdown: async () => {
        state.shutdown += 1;
      },
      sessionTitles: async () => options.titles ?? [],
      ...(options.catalog === undefined
        ? {}
        : { sessionCatalog: async () => options.catalog }),
    };
    (shell as any).attachApplication(app);
    return {
      setSessions,
      get shutdown() {
        return state.shutdown;
      },
    };
  }

  const transcriptOf = (shell: TerminalShell): string =>
    (shell as any).transcript.render(200).join("\n");

  /** A foreign entry pointing at `cwd` (undefined = legacy, no metadata). */
  function foreign(id: string, cwd?: string) {
    return {
      id,
      modifiedAt: new Date(),
      sizeBytes: 10,
      current: false,
      title: `title ${id}`,
      folder: "other-project",
      inCurrentFolder: false,
      ...(cwd === undefined ? {} : { cwd }),
    };
  }

  test("a bridge without a catalog keeps the previous single-folder listing", async () => {
    const { shell } = makeShell();
    attachSessionApp(shell, { titles: [{ id: "2026-09-01T00-00-00-000Z_deadbeef", title: "Named" }] });
    const entries = await (shell as any).sessionPickerEntries(undefined);
    expect(entries).toHaveLength(1);
    expect(entries[0].title).toBe("Named");
    expect(entries[0].inCurrentFolder).toBe(true);
    expect(entries[0].folder).toBe("/tmp");
  });
});
