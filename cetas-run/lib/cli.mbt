///|
/// cli.mbt — the command surface:
///
///   cetas-run [--model <id>] [--effort <level>] [--session <id>]
///                  [--yolo | --permission <readonly|workspace_write|interactive|auto>]
///                  [--stream] [--verbose] [--show-thinking] [--jsonl]
///                  [(-p | --prompt) "<task>" | -- "<task>"]
///
/// One invocation = one user turn: `--yolo` and `--permission` are mutually
/// exclusive; `--` ends the flags — every argv after it is THE task (or
/// `-p`/`--prompt <task>` before `--`; when absent, one line is read on
/// stdin). Text modes keep stdout answer-only — `--stream` delivers the
/// answer as live text deltas, `--verbose` routes the jsonl-shaped event log
/// to stderr, `--show-thinking` routes reasoning to stderr. `--jsonl` wins
/// stdout over all three (the event stream is its machine contract);
/// `--stream` and `--verbose` may coexist. Parsing is pure so the flag table
/// and rejection rules stay unit-testable.

///|
/// Parsed run invocation. Zero values ("") mean "not given".
/// Top-level help/version/login dispatch is handled by parse_invocation;
/// parse_run_cli remains the compatible, pure run-only parser.
pub(all) struct RunCli {
  /// Run-scoped model override (`provider/model` slot id); never persisted.
  model : String
  /// Run-scoped reasoning effort override; never persisted.
  effort : String
  /// Existing session id to resume; "" mints a fresh session id. An explicit
  /// `--session ""` (empty string) is equivalent to omitting the flag — both
  /// mint a fresh session id.
  session_id : String
  /// Unattended master switch: Yolo mode AND no terminal UI.
  yolo : Bool
  /// Structured face: stdout carries the pure JSONL event stream instead of
  /// the answer; prompts stay on stderr/tty regardless. Wins stdout over
  /// `--stream` / `--verbose` / `--show-thinking`.
  jsonl : Bool
  /// Full process event log on stderr (the frozen jsonl event machinery
  /// routed to the stderr sink); stdout keeps its face. Off by default.
  verbose : Bool
  /// Answer deltas stream to stdout live in text modes (raw, one trailing
  /// newline at end); with `--jsonl`, adds the delta telemetry events to the
  /// event stream. Off by default; independent of `--verbose`.
  stream : Bool
  /// Reasoning to stderr: deltas as they arrive under `--stream`, else the
  /// final message's committed reasoning block before the answer. Off by
  /// default.
  show_thinking : Bool
  /// Explicit permission mode; None falls back to the default posture.
  permission_mode : @permission.PermissionMode?
  /// THE task (from `-p`/`--prompt` or argv after `--`, joined with spaces);
  /// "" = read one line from stdin instead.
  task : String
}

///|
/// Parse a `--permission` value. Yolo is intentionally unreachable here —
/// unattended runs are expressed with `--yolo` only. `auto` needs a
/// composed DecisionPort; without one the composition fails instead of
/// silently running a dead posture.
pub fn parse_permission_mode_str(raw : String) -> @permission.PermissionMode? {
  match raw {
    "readonly" => Some(@permission.ReadOnly)
    "workspace_write" => Some(@permission.WorkspaceWrite)
    "interactive" => Some(@permission.Interactive)
    "auto" => Some(@permission.Auto)
    _ => None
  }
}

///|
pub fn parse_run_cli(argv : Array[String]) -> Result[RunCli, String] {
  let mut model = ""
  let mut effort = ""
  let mut session_id = ""
  let mut yolo = false
  let mut jsonl = false
  let mut verbose = false
  let mut stream = false
  let mut show_thinking = false
  let mut permission_mode : @permission.PermissionMode? = None
  let mut prompt_flag_task : String? = None
  let mut task = ""
  let mut i = 0
  let mut after_task_marker = false
  while i < argv.length() {
    let arg = argv[i]
    if after_task_marker {
      task = if task == "" { arg } else { task + " " + arg }
    } else if arg == "--" {
      after_task_marker = true
    } else if arg == "-p" || arg == "--prompt" {
      i += 1
      if i >= argv.length() {
        return Err("\{arg} requires a value (<task>)")
      }
      if argv[i] == "--" {
        return Err(
          "\{arg} requires a value (<task>); '--' starts the task — put the value before it",
        )
      }
      prompt_flag_task = Some(argv[i])
    } else if arg == "--model" {
      i += 1
      if i >= argv.length() {
        return Err("--model requires a value (<provider/model>)")
      }
      if argv[i] == "--" {
        return Err(
          "--model requires a value (<provider/model>); '--' starts the task — put the value before it",
        )
      }
      model = argv[i]
    } else if arg == "--effort" {
      i += 1
      if i >= argv.length() {
        return Err("--effort requires a value (<low|medium|high|...>)")
      }
      if argv[i] == "--" {
        return Err(
          "--effort requires a value (<low|medium|high|...>); '--' starts the task — put the value before it",
        )
      }
      effort = argv[i]
    } else if arg == "--session" {
      i += 1
      if i >= argv.length() {
        return Err("--session requires a value (<session id>)")
      }
      if argv[i] == "--" {
        return Err(
          "--session requires a value (<session id>); '--' starts the task — put the value before it",
        )
      }
      session_id = argv[i]
    } else if arg == "--yolo" {
      yolo = true
    } else if arg == "--jsonl" {
      jsonl = true
    } else if arg == "--verbose" {
      verbose = true
    } else if arg == "--stream" {
      stream = true
    } else if arg == "--show-thinking" {
      show_thinking = true
    } else if arg == "--permission" {
      i += 1
      if i >= argv.length() {
        return Err(
          "--permission requires a value: readonly|workspace_write|interactive|auto",
        )
      }
      if argv[i] == "--" {
        return Err(
          "--permission requires a value (readonly|workspace_write|interactive|auto); '--' starts the task — put the value before it",
        )
      }
      match parse_permission_mode_str(argv[i]) {
        Some(mode) => permission_mode = Some(mode)
        None =>
          return Err(
            "unknown permission mode '\{argv[i]}': expected readonly|workspace_write|interactive|auto",
          )
      }
    } else if arg.has_prefix("-") {
      return Err("unknown flag: \{arg}")
    } else {
      return Err(
        "unexpected argument '\{arg}' — use -- to pass the initial task",
      )
    }
    i += 1
  }
  if yolo && permission_mode is Some(_) {
    return Err("--yolo and --permission are mutually exclusive")
  }
  match prompt_flag_task {
    Some(p) => {
      if after_task_marker && task != "" {
        return Err("--prompt (-p) and '-- <task>' are mutually exclusive")
      }
      task = p
    }
    None => ()
  }
  Ok({
    model,
    effort,
    session_id,
    yolo,
    jsonl,
    verbose,
    stream,
    show_thinking,
    permission_mode,
    task,
  })
}

///|
/// The startup posture: an explicit `--permission` wins; `--yolo` is Yolo;
/// the default is the interactive WorkspaceWrite + terminal approval shape.
pub fn resolve_permission_mode(cli : RunCli) -> @permission.PermissionMode {
  match cli.permission_mode {
    Some(mode) => mode
    None => if cli.yolo { @permission.Yolo } else { @permission.WorkspaceWrite }
  }
}

///|
/// Whether the terminal UI surface (approval bypass, ask_question) is wired.
/// `--yolo` is the unattended master switch: no UI, approvals never asked.
pub fn wants_terminal_ui(cli : RunCli) -> Bool {
  !cli.yolo
}
