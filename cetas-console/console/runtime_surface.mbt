///|
pub async fn ConsoleRuntime::compact_surface_session(
  self : ConsoleRuntime,
  surface_id : String,
) -> Unit {
  match self.resolve_surface_handle(surface_id, None) {
    Ok(handle) =>
      try {
        let outcome = handle.agent.compact_session(handle.session_id)
        self.hub.emit_to(surface_id, handle.session_id, "compact.finished", extra=[
          ("final_session_id", Json::string(outcome.final_session_id)),
          ("messages_after", Json::number(outcome.messages_after.to_double())),
        ])
      } catch {
        error =>
          self.hub.emit_to(surface_id, handle.session_id, "compact.failed", extra=[
            ("message", Json::string(error.to_string())),
          ])
      }
    Err(reason) =>
      self.hub.emit_to(surface_id, "", "protocol.error", extra=[
        ("message", Json::string(reason)),
      ])
  }
}

///|
/// `session.compact` — trigger the kernel compaction for the ACTIVE
/// session. Compaction is a long LLM call, so it runs in the runtime's
/// task group (the WS loop stays free for aborts) and its progress rides
/// the observer's `compact.started` / `compact.finished` events.
pub async fn ConsoleRuntime::compact_active_session(
  self : ConsoleRuntime,
) -> Unit {
  let handle = self.active().active()
  try {
    let outcome = handle.agent.compact_session(handle.session_id)
    println(
      self.label +
      ": compact finished final_session=\{outcome.final_session_id} messages_after=\{outcome.messages_after}",
    )
  } catch {
    error =>
      println(self.label + ": compact failed: \{@debug.to_string(error)}")
  }
}

///|
/// Trace page for the console UI: per-turn ledgers grouped request-side so
/// the trace stays a path of each answer instead of one wire dump.
pub fn ConsoleRuntime::trace_json(
  self : ConsoleRuntime,
  session_filter : String?,
  turn_filter : String?,
) -> Json {
  let turn_keys : Array[String] = match session_filter {
    Some(session) =>
      match self.hub.turn_order.get(session) {
        Some(order) => order
        None => []
      }
    None => {
      let all : Array[String] = []
      for _, order in self.hub.turn_order {
        for key in order {
          all.push(key)
        }
      }
      all
    }
  }
  let turns : Array[Json] = []
  let orphans : Array[Json] = []
  for index in 0..<turn_keys.length() {
    let key = turn_keys[turn_keys.length() - 1 - index]
    match self.hub.turn_traces.get(key) {
      Some(ledger) => {
        // key layout: "<session_id>/<turn_id>"; session ids never contain '/'
        // (validated), so the first '/' is the divider.
        let divider = key.find("/")
        let sid = match divider {
          Some(at) => key[:at].to_owned()
          None => key
        }
        let turn_part = match divider {
          Some(at) => key[at + 1:].to_owned()
          None => ""
        }
        if turn_part == "" {
          for event in ledger {
            orphans.push(event)
          }
        } else if session_filter is Some(want) && sid != want {
          continue
        } else if turn_filter is Some(want_turn) && turn_part != want_turn {
          continue
        } else {
          let fields = Map::from_array([
            ("turn_id", Json::string(turn_part)),
            ("session_id", Json::string(sid)),
            ("events", Json::array(ledger.copy())),
          ])
          if self.native_ui {
            fields["retention"] = self.hub.turn_retention_json(key)
          }
          turns.push(Json::object(fields))
        }
      }
      None => ()
    }
  }
  let fields = Map::from_array([
    ("turns", Json::array(turns)),
    ("orphans", Json::array(orphans)),
  ])
  if self.native_ui {
    fields["retention"] = self.hub.retention_json()
  }
  Json::object(fields)
}

///|
/// Transcript replay for one session. A freshly minted session has no
/// transcript file yet; an unreadable one replays as empty, not as an error.
pub async fn ConsoleRuntime::transcript_json(
  self : ConsoleRuntime,
  session_id : String,
) -> Json {
  match self.active().catalog.check_id(session_id) {
    Err(_) => transcript_empty_json()
    Ok(_) =>
      try {
        let session = self.active().catalog.load(session_id)
        transcript_json(session)
      } catch {
        _ => transcript_empty_json()
      }
  }
}

///|
/// Native-only bounded index of one session's transcript: revision, absolute
/// projected block total, context state, and a light metadata window (defaults
/// to the tail so resume starts near the end of the journal). No bodies.
pub async fn ConsoleRuntime::transcript_index_json(
  self : ConsoleRuntime,
  session_id : String,
  first~ : Int32 = -1,
  limit~ : Int32 = 0,
) -> Json {
  if !self.native_ui {
    return replay_error(
      "transcript_index is native-only (native_ui projection)",
    )
  }
  match self.active().backend {
    Some(backend) =>
      database_transcript_index_json(backend, session_id, first, limit)
    None =>
      match self.active().catalog.transcript_path(session_id) {
        Err(reason) => replay_error(reason)
        Ok(path) =>
          native_replay_index_json(
            self.replay_cache,
            session_id,
            path,
            first,
            limit,
          )
      }
  }
}

///|
/// Native-only bounded transcript page: seeks to the journal line holding
/// `first` and streams forward. Items keep the existing transcript item schema
/// with absolute `index`es; oversized bodies become previews plus refs served
/// by `transcript_source`.
pub async fn ConsoleRuntime::transcript_page_json(
  self : ConsoleRuntime,
  session_id : String,
  revision : String,
  first : Int32,
  limit : Int32,
  max_bytes : Int32,
) -> Json {
  if !self.native_ui {
    return replay_error("transcript_page is native-only (native_ui projection)")
  }
  match self.active().backend {
    Some(backend) =>
      database_transcript_page_json(
        backend, session_id, revision, first, limit, max_bytes,
      )
    None =>
      match self.active().catalog.transcript_path(session_id) {
        Err(reason) => replay_error(reason)
        Ok(path) =>
          native_replay_page_json(
            self.replay_cache,
            session_id,
            path,
            revision,
            first,
            limit,
            max_bytes,
          )
      }
  }
}

///|
/// Native-only range read of one block's decoded payload, for the refs a page
/// emits instead of giant bodies. Chunks are capped below the host frame limit.
pub async fn ConsoleRuntime::transcript_source_json(
  self : ConsoleRuntime,
  session_id : String,
  revision : String,
  index : Int32,
  field~ : String = "",
  offset~ : Int32 = 0,
  length~ : Int32 = 0,
) -> Json {
  if !self.native_ui {
    return replay_error(
      "transcript_source is native-only (native_ui projection)",
    )
  }
  match self.active().backend {
    Some(backend) =>
      database_transcript_source_json(
        backend, session_id, revision, index, field, offset, length,
      )
    None =>
      match self.active().catalog.transcript_path(session_id) {
        Err(reason) => replay_error(reason)
        Ok(path) =>
          native_replay_source_json(
            self.replay_cache,
            session_id,
            path,
            revision,
            index,
            field,
            offset,
            length,
          )
      }
  }
}

///|
/// Rename one session in the active workspace catalog.
pub async fn ConsoleRuntime::rename_session(
  self : ConsoleRuntime,
  session_id : String,
  name : String,
) -> Result[Unit, String] {
  try {
    self.active().catalog.set_name(session_id, name)
    Ok(())
  } catch {
    error => Err(error.to_string())
  }
}

///|
/// Adaptor surface: one broadcast sink (the web keeps one WebSocket, the
/// desktop keeps one window emitter), event emission, UI-response resolve,
/// identity reads, and full shutdown.
pub fn ConsoleRuntime::attach_sink(
  self : ConsoleRuntime,
  sink : (String) -> Unit,
) -> Unit {
  self.hub.attach(sink)
  // Initial workspace composition occurs before any Go EventHub consumer is
  // attached; only now is it safe to ask that consumer to load Pi modules.
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      match handle.pi_guest {
        Some(_) =>
          self.emit_host_event(handle.session_id, "pi.guest.ready", extra=[
            ("home", Json::string(self.home)),
            ("cwd", Json::string(handle.cwd)),
          ])
        None => ()
      }
    }
  }
}

///|
/// Install a guest catalog through Posoco's owner-bound ToolContributions.
/// Every entry is validated by the Kernel; the Go VM cannot bypass the
/// Agent's permission gate or replace a bound tool in an active operation.
pub async fn ConsoleRuntime::pi_guest_install(
  self : ConsoleRuntime,
  session_id : String,
  tools : Json,
) -> Result[Unit, String] {
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) =>
        match handle.pi_guest {
          Some(guest) => {
            let outcome = guest.install(tools)
            if outcome is Ok(_) {
              self.emit_host_event(session_id, "pi.guest.installed", extra=[
                ("tool_count", Json::number(guest.defs.length().to_double())),
              ])
            }
            return outcome
          }
          None => return Err("session has no native Pi guest")
        }
      None => ()
    }
  }
  Err("unknown native Pi session: " + session_id)
}

///|
/// Resolve only the correlated foreign-tool request. Unknown/duplicate
/// replies never touch the Agent.
pub fn ConsoleRuntime::pi_guest_result(
  self : ConsoleRuntime,
  session_id : String,
  request_id : String,
  result : Json,
) -> Bool {
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) =>
        match handle.pi_guest {
          Some(guest) => return guest.resolve(request_id, result)
          None => return false
        }
      None => ()
    }
  }
  false
}

///|
/// Settle one peer tool call. Unknown, duplicate, or cross-session request ids
/// return `false` without touching the Agent.
pub fn ConsoleRuntime::peer_host_result(
  self : ConsoleRuntime,
  session_id : String,
  request_id : String,
  result : Json,
) -> Bool {
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) =>
        match handle.peer_host {
          Some(host) => return host.resolve(request_id, result)
          None => return false
        }
      None => ()
    }
  }
  false
}

///|
/// Start one bounded inbound delegation for the target session. The work runs
/// on the host task group so the sole command consumer stays responsive; the
/// result returns as `peer.host.delegate_result` with the same request id.
pub fn ConsoleRuntime::peer_delegate_start(
  self : ConsoleRuntime,
  session_id : String,
  request_id : String,
  task : String,
  timeout_ms : Int32,
) -> Bool {
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) =>
        match handle.peer_delegate {
          Some(delegate) => {
            let hub = self.hub
            self.group.spawn_bg(async fn() {
              let (ok, text) = match delegate.run(task, timeout_ms) {
                Ok(text) => (true, text)
                Err(reason) => (false, reason)
              }
              hub.emit_out_of_band(session_id, "peer.host.delegate_result", extra=[
                ("request_id", Json::string(request_id)),
                ("ok", Json::boolean(ok)),
                ("text", Json::string(text)),
              ])
            })
            return true
          }
          None => return false
        }
      None => ()
    }
  }
  false
}

///|
pub fn ConsoleRuntime::detach_sink(self : ConsoleRuntime) -> Unit {
  self.hub.detach()
}

///|
pub fn ConsoleRuntime::subscribe_events(
  self : ConsoleRuntime,
  sink : (String) -> Unit,
) -> String {
  let id = self.hub.subscribe(sink)
  let workspace = self.active()
  self.surfaces[id] = { cwd: workspace.cwd, session_id: workspace.active_id, }
  self.hub.filter_session(id, workspace.active_id)
  id
}

///|
/// Bind one connected surface to an already composed workspace and an
/// existing journal session. This is deliberately connection-local: it does
/// not change the process-wide active workspace or workspace active session.
pub async fn ConsoleRuntime::attach_surface(
  self : ConsoleRuntime,
  surface_id : String,
  cwd : String?,
  session_id : String?,
) -> Result[String, String] noraise {
  let current = match self.surfaces.get(surface_id) {
    Some(binding) => binding
    None => return Err("unknown surface subscription")
  }
  let target_cwd = match cwd {
    Some(value) => @fs_session.normalize_cwd(value)
    None => current.cwd
  }
  let workspace = match self.workspaces.get(target_cwd) {
    Some(found) => found
    None => return Err("workspace is not composed in this Cetas runtime")
  }
  let target_session = match session_id {
    Some(value) => value
    None => current.session_id
  }
  let handle = match workspace.handles.get(target_session) {
    Some(found) => found
    None =>
      match self.compose_handle(workspace, target_session) {
        Ok(found) => found
        Err(reason) => return Err(reason)
      }
  }
  self.surfaces[surface_id] = {
    cwd: target_cwd,
    session_id: handle.session_id,
  }
  activate_handle_events(handle)
  self.hub.filter_session(surface_id, handle.session_id)
  self.hub.emit_to(surface_id, handle.session_id, "session.snapshot", extra=[
    ("model", Json::string(handle.model)),
    ("effort", Json::string(handle.effort)),
    ("cwd", Json::string(target_cwd)),
    ("busy", Json::boolean(session_handle_is_busy(handle))),
    ("permission", Json::string(permission_mode_name(handle.policy.mode))),
    ("protocol", Json::string(handle.observer.protocol)),
  ])
  Ok(handle.session_id)
}

///|
pub async fn ConsoleRuntime::start_turn_for_surface(
  self : ConsoleRuntime,
  surface_id : String,
  prompt : String,
  session_id : String?,
) -> Result[String, String] noraise {
  let handle = match self.resolve_surface_handle(surface_id, session_id) {
    Ok(found) => found
    Err(reason) => return Err(reason)
  }
  if session_handle_is_busy(handle) {
    return Err("a turn is already running in this session")
  }
  let prompt = prompt.trim().to_owned()
  if prompt.is_empty() {
    return Err("prompt must not be empty")
  }
  activate_handle_events(handle)
  handle.turn_no += 1
  let turn_id = "t-" + handle.turn_no.to_string()
  handle.busy = true
  handle.observer.begin_turn(turn_id)
  handle.observer.emit_turn_accepted(prompt)
  let agent = handle.agent
  let sid = handle.session_id
  let workspace = self.workspaces.get(handle.cwd) |> unwrap_workspace
  self.group.spawn_bg(async fn() {
    if self.stopping {
      handle.observer.emit_turn_failed("runtime is shutting down")
      handle.busy = false
      return
    }
    let outcome : Result[String, @posoco.AgentError] = Ok(
      @cetas_core.run_prompt(agent, prompt, sid),
    ) catch {
      error => Err(error)
    }
    match outcome {
      Ok(text) => handle.observer.emit_turn_completed(text)
      Err(error) => handle.observer.emit_turn_failed(error.to_string())
    }
    handle.busy = false
    emit_workspace_snapshot(workspace, handle)
  })
  Ok(turn_id)
}

///|
pub async fn ConsoleRuntime::abort_surface_turn(
  self : ConsoleRuntime,
  surface_id : String,
  session_id : String?,
) -> Unit noraise {
  match self.resolve_surface_handle(surface_id, session_id) {
    Ok(handle) => {
      let outcome = handle.agent.control().abort_active(None)
      handle.observer.emit_abort_result(outcome.to_string())
    }
    Err(reason) =>
      self.hub.emit_to(surface_id, "", "protocol.error", extra=[
        ("message", Json::string(reason)),
      ])
  }
}

///|
/// Resolve a session for one surface without consulting global active state.
async fn ConsoleRuntime::resolve_surface_handle(
  self : ConsoleRuntime,
  surface_id : String,
  requested_session : String?,
) -> Result[SessionHandle, String] noraise {
  let binding = match self.surfaces.get(surface_id) {
    Some(found) => found
    None => return Err("unknown surface subscription")
  }
  let workspace = match self.workspaces.get(binding.cwd) {
    Some(found) => found
    None => return Err("surface workspace is no longer available")
  }
  let id = requested_session.unwrap_or(binding.session_id)
  if id != binding.session_id {
    return Err("session id does not match this surface attachment")
  }
  match workspace.handles.get(id) {
    Some(handle) => Ok(handle)
    None => self.compose_handle(workspace, id)
  }
}

///|
/// A WebSocket can settle a UI request only while attached to the Session
/// that issued it. The native/desktop resolve_ui path remains unchanged.
pub fn ConsoleRuntime::resolve_ui_for_surface(
  self : ConsoleRuntime,
  surface_id : String,
  request_id : String,
  response : String,
) -> Result[Unit, String] {
  let bound = match self.surfaces.get(surface_id) {
    Some(binding) => binding
    None => return Err("unknown surface subscription")
  }
  if !self.ui_registry.belongs_to(request_id, bound.session_id) {
    return Err("UI request is not pending for this surface session")
  }
  self.resolve_ui(request_id, response)
  Ok(())
}

///|
pub fn ConsoleRuntime::surface_session_id(
  self : ConsoleRuntime,
  surface_id : String,
) -> String? {
  match self.surfaces.get(surface_id) {
    Some(binding) => Some(binding.session_id)
    None => None
  }
}

///|
pub fn ConsoleRuntime::unsubscribe_events(
  self : ConsoleRuntime,
  id : String,
) -> Unit {
  self.surfaces.remove(id)
  self.hub.unsubscribe(id)
}

///|
pub fn ConsoleRuntime::emit_to_subscriber(
  self : ConsoleRuntime,
  id : String,
  session_id : String,
  event_type : String,
  extra~ : Array[(String, Json)] = [],
) -> Unit {
  self.hub.emit_to(id, session_id, event_type, extra~)
}

///|
/// Run one console action on the runtime's task group instead of the caller's
/// loop.
///
/// Long actions that wait on the host (`ConsoleRuntime::login` parks on a
/// `ui.request` until `resolve_ui` answers it) must not be awaited by a
/// command loop: the loop is what delivers that answer, so awaiting in place
/// would deadlock. The action reports its own result through the event hub,
/// exactly as a turn reports through its observer.
pub fn ConsoleRuntime::spawn_background(
  self : ConsoleRuntime,
  task : async () -> Unit,
) -> Unit {
  self.group.spawn_bg(task)
}

///|
pub fn ConsoleRuntime::emit_event(
  self : ConsoleRuntime,
  session_id : String,
  turn_id : String,
  event_type : String,
  extra~ : Array[(String, Json)] = [],
) -> Unit {
  self.hub.emit(session_id, turn_id, event_type, extra~)
}

///|
/// Fan one host-level lifecycle fact to the attached sink only: it enters
/// neither the rolling wire log nor any session ledger. Completion events
/// for host-initiated commands (async session switching) are terminal host
/// facts, not transcript rows, so out-of-band is the exact channel.
pub fn ConsoleRuntime::emit_host_event(
  self : ConsoleRuntime,
  session_id : String,
  event_type : String,
  extra~ : Array[(String, Json)] = [],
) -> Unit {
  self.hub.emit_out_of_band(session_id, event_type, extra~)
}

///|
/// Adaptor surface: settle one UI request by id. Blocking asks (approvals,
/// `ask_question`, OAuth prompts) wait in the `UiRegistry`. Under the native
/// projection a non-blocking question (`notify_user`) is keyed by its
/// `question_id` instead, so the very same command settles it — no second
/// response route. Question ids never collide with `u-<n>` request ids, and an
/// unmatched id stays the no-op it always was.
pub fn ConsoleRuntime::resolve_ui(
  self : ConsoleRuntime,
  request_id : String,
  response : String,
) -> Unit {
  self.ui_registry.resolve(request_id, response)
  if !self.native_ui {
    return
  }
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      match handle.questions {
        Some(questions) =>
          if native_answer_question(questions, request_id, response) {
            return
          }
        None => ()
      }
    }
  }
}

///|
pub fn ConsoleRuntime::active_session_id(self : ConsoleRuntime) -> String {
  self.active().active_id
}

///|
pub fn ConsoleRuntime::active_workspace(self : ConsoleRuntime) -> String {
  self.active_cwd
}

///|
/// Register one in-flight composition for `shutdown_all`'s drain. Every
/// protected region that ends by touching the core-async lifetime group —
/// `compose_handle`'s agent build and the first-session build inside
/// `switch_workspace`/`resume_workspace_session` — must bracket itself with
/// this pair: their tail starts recovery actors on that group, and the sweep
/// parks at its drain until the count clears, so the host cannot terminate
/// the group underneath a still-running composition (core/async aborts the
/// process on a spawn aimed at a terminated group). The decrement rides the
/// caller's defer, so a cancelled composition settles too; the boot
/// composition runs before this runtime value exists and is gated by the
/// host's own startup fence instead.
fn ConsoleRuntime::begin_composing(self : ConsoleRuntime) -> Unit {
  self.composing_handles = self.composing_handles + 1
}

///|
/// The settle half of `begin_composing`; call it from the same scope's defer.
fn ConsoleRuntime::end_composing(self : ConsoleRuntime) -> Unit {
  self.composing_handles = self.composing_handles - 1
}

///|
pub async fn ConsoleRuntime::shutdown_all(self : ConsoleRuntime) -> Unit {
  // Fence FIRST: composition in flight must observe stopping when its
  // protected region ends, release its fresh scope, and refuse the install —
  // a handle added after this sweep would park on a close signal that no
  // second sweep will ever send.
  self.stopping = true
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      // A pending or active turn must be interrupted before its session
      // scope is released, otherwise the task group may never drain.
      if session_handle_is_busy(handle) {
        ignore(handle.agent.control().abort_active(None))
      }
      // Native sessions own exactly one `run_scoped`, and that scope is the
      // Agent's shutdown owner: releasing it makes `run_scoped` retire the
      // Agent itself (task runtime, wakeup pump, lifecycle shutdown). Calling
      // `shutdown` here as well would race it, so the signal is the whole
      // hand-off. The host task group drains the parked owner on exit.
      release_handle_scope(handle)
    }
  }
  // In-flight compositions settle before the sweep returns. Their protected
  // region always finishes (install or self-release), and late entrants were
  // refused at the fence above, so this drain is bounded — but without it a
  // compose that began before the fence would race the host terminating the
  // core-async lifetime group, and its recovery-actor spawn on a terminated
  // group aborts the process.
  while self.composing_handles > 0 {
    @async.pause()
  }
}

///|
pub async fn ConsoleRuntime::quota_surface_json(
  self : ConsoleRuntime,
  surface_id : String,
) -> Json {
  let handle = match self.resolve_surface_handle(surface_id, None) {
    Ok(found) => found
    Err(reason) =>
      return Json::object(Map::from_array([("error", Json::string(reason))]))
  }
  // Quota cards are a providers-manager surface: the router exposes the
  // active provider id and the registry serves pushed readings. Magpie owns
  // its quota cards through its own magpie_quotas command, so this payload
  // stays empty under it.
  let provider_id = match handle.manager {
    Providers(router) => router.current_provider_id()
    Magpie(_) => "magpie"
  }
  let readings : Array[Json] = match handle.manager {
    Providers(_) =>
      match @devkit.quota_registry_lookup(provider_id) {
        Some(source) =>
          match source.read() {
            Ok(list) => readings_json(list)
            Err(_) => []
          }
        None => []
      }
    Magpie(_) => []
  }
  Json::object(
    Map::from_array([
      ("provider", Json::string(provider_id)),
      ("session_id", Json::string(handle.session_id)),
      ("readings", Json::array(readings)),
    ]),
  )
}

///|
/// Every distinct slot provider with a registered quota source, read live —
/// powers the expanded multi-provider view. Slow sources only delay this
/// payload; the active-provider event goes out first. Magpie sessions
/// report nothing here: their quota cards live behind the magpie commands.
pub async fn ConsoleRuntime::quota_all_surface_json(
  self : ConsoleRuntime,
  surface_id : String,
) -> Json {
  let handle = match self.resolve_surface_handle(surface_id, None) {
    Ok(found) => found
    Err(reason) =>
      return Json::object(Map::from_array([("error", Json::string(reason))]))
  }
  let seen : Map[String, Bool] = Map::from_array([])
  let providers : Array[Json] = []
  match handle.manager {
    Providers(router) =>
      for slot in router.list_slots() {
        if !seen.contains(slot.provider_id) {
          seen[slot.provider_id] = true
          match @devkit.quota_registry_lookup(slot.provider_id) {
            Some(source) =>
              match source.read() {
                Ok(list) =>
                  providers.push(
                    Json::object(
                      Map::from_array([
                        ("provider", Json::string(slot.provider_id)),
                        ("readings", Json::array(readings_json(list))),
                      ]),
                    ),
                  )
                Err(_) => ()
              }
            None => ()
          }
        }
      }
    Magpie(_) => ()
  }
  Json::object(Map::from_array([("providers", Json::array(providers))]))
}
