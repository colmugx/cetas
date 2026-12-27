///|
/// cetas-run — run exactly ONE cetas user turn per invocation.
///
/// The task comes from `-- "<task>"` argv, or — when absent — from exactly
/// one line read on stdin (EOF or an empty task is a usage error). `--version`
/// prints the version and exits. Absent
/// `--session <id>` mints a fresh session; the id is printed as a
/// `session: <id>` line on STDERR before the turn (or carried by the
/// `turn_started` event under `--jsonl`) so drivers can continue the
/// conversation by re-invoking with `--session`. In text modes stdout carries
/// ONLY the answer — one block
/// by default, text deltas under `--stream`; the marker line
/// (`[cetas-run] turn 1 done`, also for failed turns), the failure
/// line, warnings, and approval/tty prompts all ride stderr.
/// `--verbose` routes the jsonl-shaped process event log to stderr;
/// `--show-thinking` routes reasoning to stderr. Approval prompts and
/// interactive UI requests bypass stdin via /dev/tty; degraded (no tty) they
/// deny with a hint on stderr. `--yolo` is the unattended master switch.
/// `CETAS_HOME` overrides the cetas home directory (default: platform home —
/// `USERPROFILE` on Windows, `HOME` elsewhere). A model
/// provider must be configured — startup fails loudly with exit code 2.
/// So does a `--model` that names no configured slot (the message lists the
/// valid `provider/model` slot ids) or an `--effort` the active slot
/// rejects (the message lists that slot's supported efforts): a one-shot
/// run must never silently fall back to the settings.json selection.
/// Startup/usage failures (exit 2) also print the
/// `[cetas-run] turn failed: ...` line first, so pane-based drivers can
/// wait on it.
/// Exit codes: 0 the turn completed; 1 the turn failed; 2 startup/usage.

///|
/// Release train version — kept in lockstep with the cetas VERSION file by
/// `scripts/release.py` (the moon.mod of this package carries the same value).
const CETAS_RUN_VERSION = "0.15.0"

///|
#cfg(target="native")
fn native_login_available() -> Bool {
  true
}

///|
#cfg(target="wasm")
fn native_login_available() -> Bool {
  false
}

///|
async fn startup_failure(message : String, usage~ : Bool = false) -> Unit {
  @stdio.stderr.write(
    @utf8.encode(@lib.turn_failed_line("startup: " + message) + "\n")[:],
  )
  @stdio.stderr.write(@utf8.encode("cetas-run: \{message}\n")[:])
  if usage {
    @stdio.stderr.write(@utf8.encode(@lib.run_usage())[:])
  }
  exit(2)
  abort("cetas-run: unreachable after exit")
}

///|
async fn main {
  let args = @env.args()
  if maybe_dispatch_fuwabox(args) {
    return
  }
  let argv : Array[String] = []
  for i = 1; i < args.length(); i = i + 1 {
    argv.push(args[i])
  }
  let home = @cetas_core.cetas_home()
  let stderr_note = async fn(text : String) noraise {
    @stdio.stderr.write(@utf8.encode(text)[:]) catch {
      _ => ()
    }
  }
  let action = @lib.prepare_invocation(
    argv,
    home~,
    native=native_login_available(),
    note=stderr_note,
  ) catch {
    error => {
      startup_failure("settings bootstrap failed: " + error.to_string())
      abort("cetas-run: unreachable after exit")
    }
  }
  let cli = match action {
    Ok(@lib.Help) => {
      @stdio.stdout.write(@utf8.encode(@lib.invocation_help())[:])
      return
    }
    Ok(@lib.Version) => {
      println("cetas-run \{CETAS_RUN_VERSION}")
      return
    }
    Ok(@lib.Login(provider)) => {
      @lib.run_login(home~, provider~, note=stderr_note) catch {
        error => startup_failure("login failed: " + error.to_string())
      }
      return
    }
    Ok(@lib.Run(cli)) => cli
    Err(message) => {
      startup_failure(message, usage=true)
      abort("cetas-run: unreachable after exit")
    }
  }
  let cwd = match @env.current_dir() {
    Some(dir) => dir
    None => "."
  }
  // The terminal bypass: one channel shared by approval prompts and UI
  // requests. Absent under --yolo, or when no controlling terminal exists —
  // then the approval source degrades to deny-with-hint on stderr and the
  // UI port is simply not attached (ask_question falls back on its own).
  let tty : @lib.TtyChannel? = if @lib.wants_terminal_ui(cli) {
    @lib.open_tty_channel()
  } else {
    None
  }
  if tty is None && @lib.wants_terminal_ui(cli) {
    stderr_note(
      "cetas-run: no controlling terminal — approvals deny automatically (unattended, use --yolo)\n",
    )
  }
  let approval : &@permission.ApprovalSource? = if @lib.wants_terminal_ui(cli) {
    Some(
      @lib.TerminalApprovalSource::TerminalApprovalSource(
        tty~,
        notice=stderr_note,
      )
      as &@permission.ApprovalSource,
    )
  } else {
    None
  }
  let ui : &@posoco.UiPort? = match tty {
    Some(tty) =>
      Some(
        @lib.TerminalUiPort::TerminalUiPort(tty=Some(tty)) as &@posoco.UiPort,
      )
    None => None
  }
  // THE task: an argv task wins; otherwise exactly one line is read on
  // stdin (pane send-text injection, `echo "task" | cetas-run`). EOF
  // or an empty task is a usage error — there is no line loop to wait in.
  let argv_task : String? = if cli.task == "" { None } else { Some(cli.task) }
  let read_line = async fn() noraise {
    let line = @stdio.stdin.read_until(b"\n") catch { _ => None }
    match line {
      Some(bytes) => Some(@utf8.decode_lossy(bytes))
      None => None
    }
  }
  let task = match @lib.resolve_task(argv_task, read_line~) {
    Some(task) => task
    None => {
      @stdio.stderr.write(
        @utf8.encode(
          @lib.turn_failed_line(
            "startup: no task given — pass -- \"<task>\" or pipe one line on stdin",
          ) +
          "\n",
        )[:],
      )
      @stdio.stderr.write(
        @utf8.encode(
          "cetas-run: no task given — pass -- \"<task>\" or pipe one line on stdin\n",
        )[:],
      )
      @stdio.stderr.write(@utf8.encode(@lib.run_usage())[:])
      exit(2)
      abort("cetas-run: unreachable after exit")
    }
  }
  let write_out = async fn(text : String) noraise {
    @stdio.stdout.write(@utf8.encode(text)[:]) catch {
      _ => ()
    }
  }
  let write_err = async fn(text : String) noraise {
    @stdio.stderr.write(@utf8.encode(text)[:]) catch {
      _ => ()
    }
  }
  // Output faces. `--jsonl` keeps its frozen stdout contract and wins
  // stdout over the text faces. Text modes get a StreamPrinter (answer
  // deltas / thinking routing via tail_exts) and — for `--verbose` — a
  // second JsonlObserver whose frozen event log is pumped to stderr while
  // stdout stays answer-only. The single-turn runner wires each face to a
  // live pump so every unit is written the moment it completes.
  let observer : @lib.JsonlObserver? = if cli.jsonl {
    Some(@lib.JsonlObserver::JsonlObserver(stream=cli.stream))
  } else {
    None
  }
  let streamer : @lib.StreamPrinter? = if cli.jsonl {
    None
  } else {
    Some(
      @lib.StreamPrinter::StreamPrinter(
        stream=cli.stream,
        show_thinking=cli.show_thinking,
      ),
    )
  }
  let verbose : @lib.JsonlObserver? = if cli.verbose && !cli.jsonl {
    Some(@lib.JsonlObserver::JsonlObserver(id="cetas_run_verbose"))
  } else {
    None
  }
  let tail_exts : Array[&@posoco.Extension] = []
  match observer {
    Some(obs) => tail_exts.push(obs as &@posoco.Extension)
    None => ()
  }
  match streamer {
    Some(printer) => tail_exts.push(printer as &@posoco.Extension)
    None => ()
  }
  match verbose {
    Some(log) => tail_exts.push(log as &@posoco.Extension)
    None => ()
  }
  // Compose, announce the session, run the single turn, shut down, exit by
  // outcome. The task group is the composition's lifecycle scope; extensions
  // that attached to it stop with the scope.
  @async.with_task_group(async fn(lifetime_group) {
    @async.with_task_group(group => {
      let host = @lib.CetasRunHost(
        version=CETAS_RUN_VERSION,
        home~,
        cwd~,
        mode=@lib.resolve_permission_mode(cli),
        approval~,
        ui~,
        model_override=cli.model,
        effort_override=cli.effort,
        session_id=cli.session_id,
        tail_exts~,
        // Every remaining composition warn reaches stderr — nothing degrades
        // silently in a one-shot run.
        warn=write_err,
        mcp_group=Some(group),
        lifetime_group=Some(lifetime_group),
      ) catch {
        @posoco.CompositionError::ManifestSchemaError(manifest_id~, detail~) if manifest_id.has_suffix(
            ".model_override",
          ) => {
          @stdio.stderr.write(
            @utf8.encode(@lib.turn_failed_line("startup: " + detail) + "\n")[:],
          )
          @stdio.stderr.write(@utf8.encode("cetas-run: \{detail}\n")[:])
          exit(2)
          abort("cetas-run: unreachable after exit")
        }
        error => {
          @stdio.stderr.write(
            @utf8.encode(
              @lib.turn_failed_line(
                "startup: agent composition failed: " + error.to_string(),
              ) +
              "\n",
            )[:],
          )
          @stdio.stderr.write(
            @utf8.encode(
              "cetas-run: agent composition failed: \{error.to_string()}\n",
            )[:],
          )
          exit(2)
          abort("cetas-run: unreachable after exit")
        }
      }
      let failed = @lib.run_one_turn(
        agent=host.agent,
        session_id=host.session_id,
        task~,
        jsonl=observer,
        streamer~,
        verbose~,
        write_out~,
        write_err~,
      )
      host.agent.shutdown()
      // Exit codes: 0 the turn completed, 1 the turn failed; startup/usage
      // failures above keep exit 2.
      if failed {
        exit(1)
      }
    })
  })
}
