import { describe, expect, test } from "bun:test";
import {
  dispatchInitialCetasJsLaunch,
  parseCetasJsCli,
} from "./host-config.ts";

describe("parseCetasJsCli and dispatchInitialCetasJsLaunch", () => {
  test("parses positional prompt, -p/--prompt, -s/--session, and rejects invalid combinations", () => {
    expect(parseCetasJsCli([])).toEqual({ kind: "tui" });
    expect(parseCetasJsCli(["tui", "fix", "the", "bug"])).toEqual({
      kind: "tui",
      initialPrompt: "fix the bug",
    });
    expect(parseCetasJsCli(["-s", "cetas-42", "-p", "audit auth"])).toEqual({
      kind: "tui",
      initialSessionId: "cetas-42",
      initialPrompt: "audit auth",
    });
    expect(parseCetasJsCli(["--session=cetas-99", "--prompt=run tests", "--lang=zh-CN"])).toEqual({
      kind: "tui",
      initialSessionId: "cetas-99",
      initialPrompt: "run tests",
    });
    expect(parseCetasJsCli(["--", "--version", "literal"])).toEqual({
      kind: "tui",
      initialPrompt: "--version literal",
    });
    expect(parseCetasJsCli(["--version"])).toEqual({ kind: "version" });
    expect(parseCetasJsCli(["--help"])).toEqual({ kind: "help" });
    expect(() => parseCetasJsCli(["-p", "one", "two"])).toThrow(/cannot be combined/);
    expect(() => parseCetasJsCli(["--bogus"])).toThrow(/unknown flag/);
    expect(() => parseCetasJsCli(["-p"])).toThrow(/requires a value/);
    expect(() => parseCetasJsCli(["--session", "--", "task"])).toThrow(/requires a value/);
  });

  test("dispatchInitialCetasJsLaunch resumes initialSessionId and auto-submits initialPrompt when ready", async () => {
    const resumed: string[] = [];
    const submitted: string[] = [];
    const shell = {
      resumeSession: (id: string) => resumed.push(id),
      submit: async (prompt: string) => {
        submitted.push(prompt);
      },
    };
    dispatchInitialCetasJsLaunch(
      shell,
      {
        kind: "tui",
        initialSessionId: "cetas-42",
        initialPrompt: "audit auth concurrency",
      },
      { state: "ready" },
    );
    expect(resumed).toEqual(["cetas-42"]);
    expect(submitted).toEqual(["audit auth concurrency"]);
  });

  test("dispatchInitialCetasJsLaunch parks initialPrompt in editor when setup is required", () => {
    let editorText = "";
    let rendered = false;
    const submitted: string[] = [];
    const shell = {
      submit: async (prompt: string) => {
        submitted.push(prompt);
      },
      editor: {
        setText: (text: string) => {
          editorText = text;
        },
      },
      tui: {
        requestRender: () => {
          rendered = true;
        },
      },
    };
    dispatchInitialCetasJsLaunch(
      shell,
      {
        kind: "tui",
        initialPrompt: "parked prompt during setup",
      },
      { state: "needs_setup" },
    );
    expect(submitted).toEqual([]);
    expect(editorText).toBe("parked prompt during setup");
    expect(rendered).toBe(true);
  });
});
