
///|
/// Async JS export for setup discovery.  It has no Agent side effects.
pub fn cetas_js_describe_setup(
  config : CetasJsConfig,
) -> @js_async.Promise[String] {
  cetas_js_runtime_describe_setup(CetasJsRuntime(config))
}

///|
#export_name("cetas_js_runtime_describe_setup")
pub fn cetas_js_runtime_describe_setup(
  runtime : CetasJsRuntime,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => { provider_setup_json(runtime) }
}

///|
/// Explicit provider-neutral model catalog refresh. An empty provider selector
/// refreshes all registered providers; a JSON array refreshes only those ids.
/// The process-lifetime cache is updated before setup JSON is returned, so a
/// subsequent `describe_setup` or Agent recomposition only reads cached data.
pub fn cetas_js_refresh_model_catalogs(
  config : CetasJsConfig,
  provider_ids_json : String,
) -> @js_async.Promise[String] {
  cetas_js_runtime_refresh_model_catalogs(
    CetasJsRuntime(config),
    provider_ids_json,
  )
}

///|
#export_name("cetas_js_runtime_refresh_model_catalogs")
pub fn cetas_js_runtime_refresh_model_catalogs(
  runtime : CetasJsRuntime,
  provider_ids_json : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    refresh_model_catalogs(runtime, provider_ids_json)
  }
}

///|
/// Background-safe live model-catalog refresh. Unlike the blocking
/// login-flow refresh above, this never evicts a provider on failure:
/// success updates the process and disk caches and hot-swaps the composed
/// agent's router slots in place (the router preserves the active
/// selection); failure keeps the current slots and records a warning
/// surfaced by `describe_setup`. Every non-cancelled outcome rides the
/// returned summary JSON `{"results":[{"provider","status","slots"?,"reason"?}]}`.
/// The caller's AbortSignal cancels the refresh coroutine — shutdown uses it
/// so a stalled provider fetch cannot outlive the host's exit drain.
#export_name("cetas_js_runtime_refresh_model_lists_live")
pub fn cetas_js_runtime_refresh_model_lists_live(
  runtime : CetasJsRuntime,
  provider_ids_json : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    refresh_model_lists_live(runtime, provider_ids_json)
  }
}

///|
/// Run provider-owned OAuth before composing an Agent. The app state machine
/// invokes this only from NeedsSetup; provider endpoint and credential details
/// stay inside the extension bridge.
pub fn cetas_js_login_provider(
  config : CetasJsConfig,
  provider_id : String,
  observer_callback : JsCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
  http_method : String,
) -> @js_async.Promise[String] {
  cetas_js_runtime_login_provider(
    CetasJsRuntime(config),
    provider_id,
    observer_callback,
    request_callback,
    cancel_check,
    http_method,
  )
}

///|
#export_name("cetas_js_runtime_login_provider")
pub fn cetas_js_runtime_login_provider(
  runtime : CetasJsRuntime,
  provider_id : String,
  observer_callback : JsCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
  http_method : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    login_provider(
      runtime, provider_id, observer_callback, request_callback, cancel_check, http_method,
    )
  }
}

///|
/// Validate Gateway discovery without mutating credentials or settings.
/// Errors deliberately omit URLs, authorization headers and response bodies.
#export_name("cetas_js_runtime_connect_magpie")
pub fn cetas_js_runtime_connect_magpie(
  _runtime : CetasJsRuntime,
  base_url : String,
  key : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let config = @magpie.MagpieConfig::MagpieConfig(
      base_url~,
      credential=if key == "" { None } else { Some(key) },
    ) catch {
      _ =>
        raise @posoco.CommandError::InvalidArgs(
          reason="invalid gateway address",
        )
    }
    let manager = @magpie.MagpieManager::MagpieManager(
      config~,
      transport=@magpie.magpie_http_transport(),
    )
    let _ = manager.refresh() catch {
      _ =>
        raise @posoco.CommandError::ExecutionFailed(
          "gateway connection or authentication failed",
        )
    }
    Json::object({ "connected": Json::boolean(true) }).stringify()
  }
}

///|
/// Stage the key after the host has persisted the new Gateway origin. The
/// previous value stays inside the MoonBit runtime and never reaches JS.
#export_name("cetas_js_runtime_commit_magpie_credential")
pub fn cetas_js_runtime_commit_magpie_credential(
  runtime : CetasJsRuntime,
  key : String,
) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    if runtime.magpie_credential_undo is Some(_) {
      raise @posoco.CommandError::ExecutionFailed(
        "gateway credential transaction is already pending",
      )
    }
    let store = credential_store(runtime)
    let previous = store.read(MAGPIE_PROVIDER_ID) catch {
      _ =>
        raise @posoco.CommandError::ExecutionFailed(
          "previous gateway credential cannot be read",
        )
    }
    runtime.magpie_credential_undo = Some((store, previous))
    errdefer {
      runtime.magpie_credential_undo = None
    }
    if key == "" {
      store.delete(MAGPIE_PROVIDER_ID) catch {
        _ =>
          raise @posoco.CommandError::ExecutionFailed(
            "gateway credential cannot be cleared",
          )
      }
    } else {
      store.write(
        MAGPIE_PROVIDER_ID,
        @oauth.ProviderCredential::ApiKey(
          @oauth.ApiKeyCredential::ApiKeyCredential(secret=key),
        ),
      ) catch {
        _ =>
          raise @posoco.CommandError::ExecutionFailed(
            "gateway credential cannot be saved",
          )
      }
    }
  }
}

///|
/// Finish a successful transaction or restore the previous credential.
/// A failed rollback retains its undo state for a later recovery attempt.
#export_name("cetas_js_runtime_finish_magpie_credential")
pub fn cetas_js_runtime_finish_magpie_credential(
  runtime : CetasJsRuntime,
  rollback : Bool,
) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    if runtime.magpie_credential_undo is Some((store, previous)) {
      if rollback {
        match previous {
          Some(credential) =>
            store.write(MAGPIE_PROVIDER_ID, credential) catch {
              _ =>
                raise @posoco.CommandError::ExecutionFailed(
                  "previous gateway credential could not be restored",
                )
            }
          None =>
            store.delete(MAGPIE_PROVIDER_ID) catch {
              _ =>
                raise @posoco.CommandError::ExecutionFailed(
                  "previous gateway credential could not be cleared",
                )
            }
        }
      }
      runtime.magpie_credential_undo = None
    }
  }
}

///|
extern "js" fn js_signal_on_abort(
  signal : @js_async.AbortSignal,
  cb : () -> Unit,
) -> Unit =
  #| (signal, cb) => {
  #|   if (!signal.aborted) signal.addEventListener("abort", cb, { once: true });
  #| }

///|
extern "js" fn js_signal_remove_abort_listener(
  signal : @js_async.AbortSignal,
  cb : () -> Unit,
) -> Unit =
  #| (signal, cb) => signal.removeEventListener("abort", cb)

///|
fn[T] promise_from_cancellable_async(
  signal : @js_async.AbortSignal,
  f : async () -> T,
) -> @js_async.Promise[T] {
  @js_async.Promise::from_async(abort_signal=signal) <| () => {
    // from_async registers cancellation before running this body, but its
    // listener only marks the coroutine runnable. Pump the scheduler after it.
    fn wake() {
      ignore(@js_async.Promise::from_async(() => ()))
    }
    js_signal_on_abort(signal, wake)
    defer js_signal_remove_abort_listener(signal, wake)
    f()
  }
}

///|
/// Parse the host-supplied image attachment JSON: an array of
/// `{"media_type": "...", "data": "<base64|url>"}` objects. An empty string
/// means no attachments. Malformed entries are skipped, not fatal — the
/// `@path` text mention still reaches the model either way.
fn parse_image_attachments(images_json : String) -> Array[@posoco.Content] {
  let images : Array[@posoco.Content] = []
  if images_json.trim().length() == 0 {
    return images
  }
  let parsed = @json.parse(images_json) catch { _ => return images }
  match parsed {
    Json::Array(items) =>
      for item in items {
        match item {
          Json::Object(fields) => {
            let media_type = match fields.get("media_type") {
              Some(Json::String(value)) => value
              _ => continue
            }
            let data = match fields.get("data") {
              Some(Json::String(value)) => value
              _ => continue
            }
            images.push(@posoco.Content::Image(media_type~, data~))
          }
          _ => ()
        }
      }
    _ => ()
  }
  images
}

///|
/// Whether the active model slot advertises the `image_in` capability. The
/// TS host calls this before attaching `@path` images: a "false" answer
/// means attach nothing and warn (switch model via /model), matching the
/// Codex CLI attach-time gate.
#export_name("cetas_js_active_model_supports_images")
pub fn cetas_js_active_model_supports_images(handle : CetasJsAgent) -> String {
  if handle.manager.manager_supports_images() {
    "true"
  } else {
    "false"
  }
}

///|
/// Discriminated outcome of one Agent turn at the JS boundary. `Busy` carries
/// the incumbent operation identity so a losing caller can wait for that exact
/// operation's settled boundary and re-attempt admission — nothing core
/// already admitted is ever rerun.
priv enum RunTurnOutcome {
  Transcript(String)
  Busy(String, String)
}

///|
/// A Busy admission loss leaves the incumbent operation's pi display intact
/// and reports who holds the agent instead of raising a stringified error.
async fn run_turn_outcome(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
  session_id : String,
) -> RunTurnOutcome {
  let images = parse_image_attachments(images_json)
  handle.plan.set_session_name(session_id)
  // Pi session_start fires once per session id: the first turn that names
  // a session emits it (fire-and-forget, never awaited), later turns skip.
  // pi's reason: a fresh session is "new", a switch away from a previously
  // started session is "resume"; previousSessionFile has no cetas
  // equivalent and stays omitted.
  let pi_new_session = match handle.pi_session {
    Some(id) => id != session_id
    None => true
  }
  if pi_new_session {
    let reason = match handle.pi_session {
      Some(_) => "resume"
      None => "new"
    }
    // Existing journals may also be opened as the process's first session.
    // Fresh sessions have no saved selection and leave the manager unchanged.
    // A session the host already eager-restored at switch time is skipped, so
    // the user's explicit post-resume /model choice is never overridden here.
    if handle.model_restored_for != Some(session_id) {
      ignore(restore_session_model_selection(handle, session_id))
    }
    // Restore persisted pi custom entries before handlers see session_start
    // so package state (e.g. pi-web-access search caches) survives restarts.
    seed_pi_custom_entries(handle, session_id)
    emit_pi_session_start(handle, session_id, reason)
    handle.pi_session = Some(session_id)
  }
  let result : Result[String, Error] = Ok(
    @cetas_core.run_prompt(handle.agent, prompt, session_id, images~),
  ) catch {
    err => Err(err)
  }
  match result {
    Ok(text) => {
      // Persist pi custom entries appended during the turn(s) before the
      // agent boundary (agent_end handlers may still appendEntry; those
      // ride the next turn's save).
      persist_pi_custom_entries(handle, session_id)
      // Pi agent boundary: agent_end/agent_settled fire only when no
      // queued follow-up will continue the run (pi loop-drain semantics).
      if handle.agent.control().pending_follow_ups() == 0 {
        handle.pi.events.emit_agent_boundary()
      }
      Transcript(text)
    }
    // Structured busy boundary: from_async rejects with err.to_string(),
    // which would erase the operation identity. A Busy admission loss is
    // reported to the TS bridge as the incumbent's operation identity, and
    // the in-flight core operation (e.g. a wakeup turn) keeps its own pi
    // display untouched.
    Err(@posoco.AgentError::Busy(operation_id~, session~)) =>
      Busy(operation_id, session)
    Err(err) => {
      handle.pi.events.reset_agent_run()
      raise err
    }
  }
}

///|
/// The envelope distinguishes a transcript from a competing core operation
/// without interpreting the assistant's text.
#export_name("cetas_js_run_turn_result")
pub fn cetas_js_run_turn_result(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    match run_turn_outcome(handle, prompt, images_json, session_id) {
      Transcript(text) =>
        Json::object(
          Map::from_array([
            ("kind", Json::string("transcript")),
            ("transcript", Json::string(text)),
          ]),
        ).stringify()
      Busy(operation_id, session) =>
        Json::object(
          Map::from_array([
            ("kind", Json::string("busy")),
            ("operation_id", Json::string(operation_id)),
            ("session", Json::string(session)),
          ]),
        ).stringify()
    }
  }
}

///|
/// Resume a session's interrupted turn from its persisted transcript. The
/// pi session bookkeeping matches `cetas_js_run_turn_result` (session naming,
/// session_start reason, persisted custom entries); only the Agent entry
/// differs — `resume_turn` instead of a fresh user prompt.
#export_name("cetas_js_resume_turn")
pub fn cetas_js_resume_turn(
  handle : CetasJsAgent,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    handle.plan.set_session_name(session_id)
    let pi_new_session = match handle.pi_session {
      Some(id) => id != session_id
      None => true
    }
    if pi_new_session {
      let reason = match handle.pi_session {
        Some(_) => "resume"
        None => "new"
      }
      // Same guard as the turn path: a session the host already
      // eager-restored at switch time is never force-switched again here.
      if handle.model_restored_for != Some(session_id) {
        ignore(restore_session_model_selection(handle, session_id))
      }
      seed_pi_custom_entries(handle, session_id)
      emit_pi_session_start(handle, session_id, reason)
      handle.pi_session = Some(session_id)
    }
    let result : Result[String, Error] = Ok(
      @cetas_core.run_resume(handle.agent, session_id),
    ) catch {
      err => Err(err)
    }
    match result {
      Ok(text) => {
        persist_pi_custom_entries(handle, session_id)
        if handle.agent.control().pending_follow_ups() == 0 {
          handle.pi.events.emit_agent_boundary()
        }
        text
      }
      Err(err) => {
        handle.pi.events.reset_agent_run()
        raise err
      }
    }
  }
}

///|
/// Permanently invalidate recoveries recorded before a host context change.
#export_name("cetas_js_cancel_pending_ratelimit")
pub fn cetas_js_cancel_pending_ratelimit(handle : CetasJsAgent) -> Unit {
  handle.ratelimit.cancel_pending()
}

///|
/// Give the Agent's own scheduler one round on the JS target.
///
/// The js target runs no background scheduler (the same fact `pi_wait_string`
/// above depends on): a coroutine woken by a `Cond` broadcast is only marked
/// ready, and nothing runs it until some MoonBit async operation reschedules
/// the loop. A host callback that admits core work has to ask for that round
/// itself, or the work waits for unrelated async traffic to tick the loop.
/// `Promise::from_async` reschedules the loop when it is created, which is
/// exactly the round this needs; its result is discarded.
fn js_host_scheduling_round() -> Unit {
  ignore(@js_async.Promise::from_async() <| () => { () })
}

///|
/// Hand one accepted inbound peer envelope to the session's WakeupPort. The
/// Agent's pump runs the turn; this entry point never interrupts a running
/// tool and never mutates the transcript directly.
///
/// Admission only marks the pump coroutine ready, so an accepted envelope also
/// asks for a scheduling round right here: nothing else would run the pump of
/// an idle session on the js target, and the sender would time out with its
/// ticket still pending. The transport keeps its synchronous admission verdict.
#export_name("cetas_js_peer_deliver")
pub fn cetas_js_peer_deliver(
  handle : CetasJsAgent,
  session : String,
  tag : String,
  envelope : String,
) -> Bool {
  let admitted = match handle.peer_host {
    Some(host) => host.deliver(session, tag, envelope)
    None => false
  }
  if admitted {
    js_host_scheduling_round()
  }
  admitted
}

///|
/// Run one bounded, read-only inbound `peer_delegate` task through this
/// session's child composer and resolve the summary envelope
/// (`{"ok":true,"text":…}` or `{"ok":false,"error":…}`). The task runs in its
/// own child session: it never enters the main transcript, never approves
/// anything, and is cancelled when the deadline expires.
#export_name("cetas_js_peer_delegate")
pub fn cetas_js_peer_delegate(
  handle : CetasJsAgent,
  task : String,
  timeout_ms : Int32,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let (ok, text) = match handle.peer_delegate {
      Some(delegate) =>
        match delegate.run(task, timeout_ms) {
          Ok(summary) => (true, summary)
          Err(reason) => (false, reason)
        }
      None => (false, "peer delegation is not composed for this session")
    }
    let fields : Map[String, Json] = Map::from_array([("ok", Json::boolean(ok))])
    if ok {
      fields["text"] = Json::string(text)
    } else {
      fields["error"] = Json::string(text)
    }
    Json::object(fields).stringify()
  }
}

///|
/// Bind the host's active window session for Wakeup admission (the empty
/// string clears). Synchronous and safe while idle: never raises, never
/// cancels an admitted operation, and a real change drops the previous
/// window's pending tickets. The host binds at Agent creation — before any
/// pump turn can run — on every session switch and redirect, and clears at
/// teardown.
#export_name("cetas_js_set_active_session")
pub fn cetas_js_set_active_session(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  handle.agent.set_active_session(
    if session_id == "" {
      None
    } else {
      Some(session_id)
    },
  )
  // The non-blocking ask extension addresses its turn-end wakeup request at
  // one session; keep it in step with the Agent's bound window.
  handle.askquestion.set_session(session=session_id)
  handle.profile_session_id = session_id
}

///|
/// Shut down the long-lived agent. Cleanup failures reject the returned
/// Promise and remain visible to the JS host.
#export_name("cetas_js_shutdown")
pub fn cetas_js_shutdown(handle : CetasJsAgent) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    // acp retirement order: agent shutdown first — extensions' on_shutdown
    // runs there, stopping flushers and doing the final drain — then the
    // close signal wakes the parked serving scope, whose exit re-enters the
    // idempotent Agent shutdown and ends the lifetime group with its tasks.
    handle.agent.shutdown()
    handle.serve_close.put(())
    // Queue closure is the broadcast completion signal: retirement must
    // also drain background tasks before the host can switch credentials.
    ignore(handle.serve_done.get() catch { _ => () })
  }
}

///|
/// Best-effort herdr authority release for exits that never reach Agent
/// shutdown (composition failure after the reporter's initial idle report).
/// Env-gated like detect(); the spawn seam never raises.
#export_name("cetas_js_herdr_release")
pub fn cetas_js_herdr_release() -> Unit {
  match @herdr.HerdrReporter::from_env() {
    Some(reporter) => reporter.release()
    None => ()
  }
}

///|
/// Request an abort of the active run (the JS host's ESC interrupt).
/// Synchronous and idempotent: the abort is enqueued into the control
/// mailbox and the loop observes it at its next safe point, so the pending
/// `cetas_js_run_turn_result` Promise then resolves with the partial transcript
/// instead of rejecting. The returned `EnqueueOutcome` string tells the host
/// which case fired (`Accepted`, `AbortAlreadyRequested`, `RejectedStale`).
#export_name("cetas_js_abort_turn")
pub fn cetas_js_abort_turn(handle : CetasJsAgent) -> String {
  handle.agent.control().abort_active(Some("user interrupt (esc)")).to_string()
}

///|
/// Run the Agent-level server compaction for one session (the host's
/// `/compact` entry). The caller's AbortSignal cancels the coroutine and its
/// in-flight compact request. Never rejects — the JSON envelope keeps
/// outcomes typed across the FFI: `ok:true` carries the committed outcome,
/// `ok:false` carries a machine-readable `error_kind` (`cancelled` when the
/// operation was cancelled — detected from coroutine cancellation state, not
/// provider text — `auto_compact_failed`, or `error`) plus a `detail`.
#export_name("cetas_js_compact_session")
pub fn cetas_js_compact_session(
  handle : CetasJsAgent,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    let attempted = Ok(@cetas_core.run_compact(handle.agent, session_id)) catch {
      err => Err(err)
    }
    match attempted {
      Ok(outcome) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(true)),
            ("final_session_id", Json::string(outcome.final_session_id)),
            ("mode", Json::string(outcome.mode)),
            ("messages_after", Json::number(outcome.messages_after.to_double())),
          ]),
        ).stringify()
      Err(@posoco.AgentError::Cancelled(detail)) =>
        compact_error_envelope("cancelled", detail)
      Err(@posoco.AgentError::AutoCompactFailed(detail)) =>
        compact_error_envelope("auto_compact_failed", detail)
      Err(other) => {
        // A signal-driven cancel surfaces as whatever typed error the inner
        // layers replaced the coroutine cancellation with; the coroutine
        // state is the authoritative classifier.
        let kind = if @async.is_being_cancelled() {
          "cancelled"
        } else {
          "error"
        }
        compact_error_envelope(kind, other.to_string())
      }
    }
  }
}

///|
fn compact_error_envelope(kind : String, detail : String) -> String {
  Json::object(
    Map::from_array([
      ("ok", Json::boolean(false)),
      ("error_kind", Json::string(kind)),
      ("detail", Json::string(detail)),
    ]),
  ).stringify()
}

///|
/// Queue a user message as a follow-up on the active run. The Agent drains
/// queued follow-ups one at a time at turn boundaries, driving a full new
/// turn per message; the host renders each drained turn via its normal
/// TurnStarted observer events. Returns the `EnqueueOutcome` string
/// (`Accepted(...)` / `RejectedStale(...)` / `RejectedQueueFull(depth=...)`)
/// so the host can fall back to a fresh turn when the run just ended.
#export_name("cetas_js_enqueue_follow_up")
pub fn cetas_js_enqueue_follow_up(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
) -> String {
  let blocks : Array[@posoco.Content] = [@posoco.Content::Text(prompt)]
  for image in parse_image_attachments(images_json) {
    blocks.push(image)
  }
  let message : @posoco.Message = @posoco.Message::UserMessage(content=blocks)
  handle.agent.control().enqueue_follow_up(message).to_string()
}

///|
/// Rewind a persisted session: drop stored messages at `from_index` and
/// after, keeping `[0, from_index)` (SessionStore::truncate semantics — the
/// metadata line is preserved and out-of-range indexes are clamped). Returns
/// `{"ok":true}` on success; storage failures are encoded as
/// `{"ok":false,"error":"SessionError::..."}` instead of a Promise rejection
/// so the host can render them like command outcomes.
#export_name("cetas_js_rewind")
pub fn cetas_js_rewind(
  handle : CetasJsAgent,
  session_id : String,
  from_index : Int32,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let outcome : Result[Unit, Error] = Ok(
      ignore(handle.agent.rewind_session(session_id, from_index)),
    ) catch {
      err => Err(err)
    }
    match outcome {
      Ok(_) =>
        Json::object(Map::from_array([("ok", Json::boolean(true))])).stringify()
      Err(err) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(false)),
            ("error", Json::string(err.to_string())),
          ]),
        ).stringify()
    }
  }
}

///|
fn command_def_to_json(def : @port.CommandDef) -> Json {
  @cetas_core.command_def_to_json(def)
}

///|
fn command_outcome_to_json(outcome : @port.CommandOutcome) -> Json {
  @cetas_core.command_outcome_to_json(outcome)
}

///|
/// Enumerate all commands (built-in + extension) as a JSON array string.
/// Each entry is a serialized CommandDef. Synchronous: Agent::commands() does
/// no IO and returns the composed command ports.
#export_name("cetas_js_list_commands")
pub fn cetas_js_list_commands(handle : CetasJsAgent) -> String {
  let ports = handle.agent.commands()
  let defs : Array[Json] = []
  // The neutral `/model` entry stays first under every manager: Magpie
  // managers serve it through the bridge's aliasing, not a port command.
  if handle.manager is Magpie(_) {
    defs.push(
      Json::object({
        "id": Json::string("model"),
        "label": Json::string("Model"),
        "description": Json::string("List or select a Magpie model"),
        "category": Json::string("model"),
        "ctype": Json::string("select"),
        "params": Json::array([]),
        "aliases": Json::array([]),
        "visible": Json::boolean(true),
      }),
    )
  }
  for port in ports {
    for def in port.commands() {
      defs.push(command_def_to_json(def))
    }
  }
  Json::array(defs).stringify()
}

///|
/// The tool-name → extension-id catalog as a JSON object string, e.g.
/// `{"read_file":"posoco_ext_read", ...}`; `"{}"` when the
/// composition contributes no tools. Synchronous: the catalog is a
/// composition-time snapshot (see `cetas_js_runtime_create_agent`), so the
/// TS host can render `ext:tool_name` titles without per-event attribution.
#export_name("cetas_js_tool_catalog")
pub fn cetas_js_tool_catalog(handle : CetasJsAgent) -> String {
  let entries : Map[String, Json] = Map::from_array([])
  for name, ext_id in handle.tool_catalog {
    entries[name] = Json::string(ext_id)
  }
  Json::object(entries).stringify()
}

///|
/// Persist the router's current selection into `~/.cetas/settings.json` after
/// a successful `/model`, `/effort`, or `/decision` so it survives restarts.
/// The conversation keys (`model`, `reasoning_effort`) and the decision key
/// (`decision_model`) are written independently; each merge preserves the
/// other's key. A persistence failure never overturns the already-committed
/// in-memory switch: it surfaces as one observer `Custom` warning and the
/// command result stands.
async fn persist_active_model_selection(handle : CetasJsAgent) -> Unit noraise {
  @cetas_core.write_active_model_selection(
    @workspace.JsWorkspaceFs(),
    home=handle.home,
    @cetas_core.ActiveModelSelection::from_current(
      handle.manager.manager_active_model_id(),
      handle.manager.manager_active_effort(),
    ),
  ) catch {
    _ =>
      handle.observer.on_event(
        None,
        Custom(
          source="cetas-js.bridge",
          label="active_model_persist_failed",
          data=Json::object(
            Map::from_array([
              (
                "message",
                Json::string(
                  "Failed to persist the active model selection to ~/.cetas/settings.json; the change is active for this session only.",
                ),
              ),
            ]),
          ),
        ),
      )
  }
  // The decision selection exists only on the providers manager; a Magpie
  // session never touches the key, so the providers decision choice survives
  // a Magpie `/model` persist untouched.
  match handle.manager {
    Providers(router) =>
      @cetas_core.write_active_decision_model_selection(
        @workspace.JsWorkspaceFs(),
        home=handle.home,
        match router.active_decision_slot_id() {
          "" => None
          slot_id => Some(@cetas_core.ActiveDecisionSelection(slot_id))
        },
      ) catch {
        _ =>
          handle.observer.on_event(
            None,
            Custom(
              source="cetas-js.bridge",
              label="active_model_persist_failed",
              data=Json::object(
                Map::from_array([
                  (
                    "message",
                    Json::string(
                      "Failed to persist the decision model selection to ~/.cetas/settings.json; the change is active for this session only.",
                    ),
                  ),
                ]),
              ),
            ),
          )
      }
    Magpie(_) => ()
  }
}

///|
/// The `/mcp` command with `action:"login"` handled host-side: the
/// interactive OAuth chain needs the host's credential store and observer
/// wiring, which the bridge's read-only status command knows nothing about.
/// Returns None for every other shape (including other `mcp` actions) so
/// dispatch falls through to the owning port unchanged.
async fn mcp_login_command_outcome(
  handle : CetasJsAgent,
  id : String,
  args : Json,
) -> @port.CommandOutcome? noraise {
  if id != "mcp" {
    return None
  }
  let fields = match args {
    Json::Object(fields) => fields
    _ => return None
  }
  match fields.get("action") {
    Some(Json::String("login")) => ()
    _ => return None
  }
  let server = match fields.get("server") {
    Some(Json::String(server)) if server.trim().length() > 0 => server
    _ =>
      return Some(
        @port.CommandOutcome::Failure(reason="login requires a server name"),
      )
  }
  // Login is one-shot: the store, transport, and UI adapter are built here,
  // not retained on the handle.
  let outcome = @mcp_host.cetas_mcp_login(
    handle.mcp,
    server,
    handle.mcp_fs,
    handle.home,
    @oauth.DefaultOAuthHttpTransport::DefaultOAuthHttpTransport(),
    JsMcpAuthInteraction(handle.observer),
  )
  Some(
    match outcome {
      Ok(feedback) =>
        @port.CommandOutcome::Success(
          feedback~,
          structured=None,
          ui_hint=Some(@port.UiHint::None),
        )
      Err(reason) => @port.CommandOutcome::Failure(reason~)
    },
  )
}

///|
/// Invoke a command by id. Routes to the first CommandPort that declares it.
/// Returns a CommandOutcome as JSON. Unknown ids yield Failure (not a Promise
/// rejection) so the TS host can render uniformly. Errors raised by invoke
/// (CommandError::InvalidArgs / ExecutionFailed) become Promise rejections.
#export_name("cetas_js_invoke_command")
pub fn cetas_js_invoke_command(
  handle : CetasJsAgent,
  id : String,
  args_json : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let args = @json.parse(args_json) catch {
      _ =>
        raise @posoco.CommandError::InvalidArgs(
          reason="command arguments must be valid JSON",
        )
    }
    // Profile commands are session-scoped. Inject the host-bound current
    // session id, never ask the user to supply an internal identifier.
    let args = if id == "profiles" || id == "profile" {
      let fields : Map[String, Json] = match args {
        Json::Object(fields) => fields
        _ => Map::from_array([])
      }
      fields["session_id"] = Json::string(handle.profile_session_id)
      Json::object(fields)
    } else {
      args
    }
    // `/mcp login <server>` never reaches the ports loop: the bridge's own
    // `mcp` command is read-only and would reject the action.
    match mcp_login_command_outcome(handle, id, args) {
      Some(outcome) => return command_outcome_to_json(outcome).stringify()
      None => ()
    }
    if id == "quota" {
      match handle.manager {
        Magpie(binding) => {
          let refresh = match args {
            Json::Object(fields) => fields.get("refresh") is Some(Json::True)
            _ => false
          }
          let intelligence = binding.runtime.intelligence()
          let snapshot = try {
            if refresh {
              intelligence.refresh_quota_cards()
            } else {
              intelligence.quota_snapshot(kept=true)
            }
          } catch {
            _ =>
              return command_outcome_to_json(
                @port.CommandOutcome::Failure(
                  reason="Magpie quota unavailable or forbidden",
                ),
              ).stringify()
          }
          let cards = snapshot.cards.map(fn(card) {
            let windows : Array[Json] = match card.windows {
              Some(values) =>
                values.map(fn(w) {
                  Json::object({
                    "name": Json::string(w.name),
                    "used": match w.used {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "remaining": match w.remaining {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "display": match w.display {
                      Some(v) => Json::string(v)
                      None => Json::null()
                    },
                    "resets_at": match w.resets_at {
                      Some(v) => Json::string(v)
                      None => Json::null()
                    },
                    "amount": match w.amount {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "limit": match w.limit {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                  })
                })
              None => []
            }
            Json::object({
              "provider": Json::string(card.provider),
              "name": match card.name {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "plan": match card.plan {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "error": match card.error {
                Some(_) => Json::string("unavailable")
                None => Json::null()
              },
              "read_at": match card.read_at {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "windows": Json::array(windows),
            })
          })
          return command_outcome_to_json(
            @port.CommandOutcome::Success(
              feedback="Magpie quota snapshot",
              structured=Some(
                Json::object({
                  "manager": Json::string("magpie"),
                  "kept": Json::boolean(snapshot.kept),
                  "cards": Json::array(cards),
                }),
              ),
              ui_hint=None,
            ),
          ).stringify()
        }
        Providers(_) =>
          return command_outcome_to_json(
            @port.CommandOutcome::Success(
              feedback="Provider quota details are available in /model quick-pick where supported",
              structured=Some(
                Json::object({
                  "manager": Json::string("providers"),
                  "cards": Json::array([]),
                }),
              ),
              ui_hint=None,
            ),
          ).stringify()
      }
    }
    // Interactive manager-specific semantics are confined to the adapter.
    // Persist and publish successful neutral model/effort commands equally.
    match
      handle.manager.manager_intercept_model_command(handle.agent, id, args) {
      Some(outcome) => {
        match outcome {
          Success(..) => {
            persist_active_model_selection(handle)
            handle.manager.manager_publish_status(handle.manager_events)
          }
          _ => ()
        }
        return command_outcome_to_json(outcome).stringify()
      }
      None => ()
    }
    let ports = handle.agent.commands()
    let mut result_json = ""
    let mut found = false
    for port in ports {
      if !found {
        let owns = port.commands().iter().any(fn(def) { def.id == id })
        if owns {
          let outcome = port.invoke(id, args)
          result_json = command_outcome_to_json(outcome).stringify()
          if id == "model" || id == "effort" || id == "decision" {
            match outcome {
              Success(..) => {
                persist_active_model_selection(handle)
                handle.manager.manager_publish_status(handle.manager_events)
              }
              _ => ()
            }
          }
          found = true
        }
      }
    }
    if !found {
      let miss = @port.CommandOutcome::Failure(
        reason="command not found: \{id}",
      )
      result_json = command_outcome_to_json(miss).stringify()
    }
    result_json
  }
}

///|
/// Load one pi extension entry (file URL) into the runtime's singleton
/// adaptor. Resolves `{"ok":true,"total_tools":N}` or
/// `{"ok":false,"error":...}` and never rejects, so the host can aggregate
/// per-package failures. Runs on from_async's own coroutine, so the load
/// Promise is suspended properly here (unlike the turn path, where adaptor
/// Promises must stay fire-and-forget).
#export_name("cetas_js_pi_load_package")
pub fn cetas_js_pi_load_package(
  runtime : CetasJsRuntime,
  entry_file_url : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let pi = ensure_pi_adaptor(runtime)
    let outcome : Result[String, @pi.JsPromiseError] = Ok(
      pi_wait_string(@pi.pi_adaptor_load(pi, entry_file_url)),
    ) catch {
      err => Err(err)
    }
    match outcome {
      Ok(_) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(true)),
            (
              "total_tools",
              Json::number(@pi.pi_adaptor_tool_count(pi).to_double()),
            ),
          ]),
        ).stringify()
      Err(@pi.JsPromiseError::Rejected(reason)) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(false)),
            ("error", Json::string(reason)),
          ]),
        ).stringify()
    }
  }
}

///|
/// The adaptor's live pi tool catalog as JSON; `[]` before any load.
#export_name("cetas_js_pi_catalog_json")
pub fn cetas_js_pi_catalog_json(runtime : CetasJsRuntime) -> String {
  match runtime.pi {
    Some(pi) => @pi.pi_adaptor_catalog_json(pi)
    None => "[]"
  }
}
