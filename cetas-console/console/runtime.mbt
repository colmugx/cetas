///|
pub using @extra_session {type ConsoleSessionBackend}

///|
pub struct ConsoleConfig {
  fs : &@workspace.WorkspaceFs
  home : String
  label : String
  protocol : String
  /// Explicit opt-in for the native terminal host's realtime UI projection
  /// (tool lifecycle phases, argument deltas, `Custom` attribution, ledger
  /// facts and the unflattened `UiRender` shape). Off keeps every existing
  /// consumer on the shared wire contract.
  native_ui : Bool
  /// Pi is an optional native Agent extension, independent of UI projection.
  /// No Bun runtime means no native Pi ToolContribution owner is composed.
  native_pi_enabled : Bool
  /// Host-resolved startup permission posture, stamped on the first workspace
  /// and on every workspace composed later. The shared default stays
  /// `WorkspaceWrite`; a host whose own policy differs (the native terminal
  /// resolves `Yolo`) states it here exactly once instead of the console
  /// hardcoding a second default per workspace.
  permission_mode : @permission.PermissionMode
  /// Opt-in for herdr presence reporting. A host that occupies a terminal
  /// pane (the native terminal) sets this; a server-style host (cetas-web)
  /// leaves it off, because a pane's agent rollup entry describes the
  /// foreground process, not a background server. Detection is still
  /// environment-gated, so the cost inside a non-herdr pane is one probe.
  herdr_presence : Bool
  session_backend : ConsoleSessionBackend?
  session_leases : Bool
}

///|
pub fn console_config(
  fs : &@workspace.WorkspaceFs,
  home : String,
  label : String,
  protocol : String,
  native_ui~ : Bool = false,
  native_pi_enabled~ : Bool = false,
  permission_mode~ : @permission.PermissionMode = @permission.PermissionMode::WorkspaceWrite,
  herdr_presence~ : Bool = false,
  session_backend~ : ConsoleSessionBackend? = None,
  session_leases~ : Bool = false,
) -> ConsoleConfig {
  {
    fs,
    home,
    label,
    protocol,
    native_ui,
    native_pi_enabled,
    permission_mode,
    herdr_presence,
    session_backend,
    session_leases,
  }
}

///|
/// One running session: a composed agent plus its live turn state. Handles
/// run concurrently within a workspace; each owns its observer for event
/// attribution.
priv struct SessionHandle {
  agent : @posoco.Agent
  session_id : String
  cwd : String
  session_port : &@posoco.SessionPort
  observer : ConsoleObserver
  /// The session's single model manager: the providers router, or the bound
  /// Magpie runtime. All model selection, catalog, and status surfaces go
  /// through its face, never the concrete port.
  manager : ModelManagerFace
  /// The manager's status publisher, held so a selection change can re-announce
  /// the `model` / `model_slot` / `manager` segments. Without it the bar keeps
  /// rendering the pre-switch registry.
  manager_events : @posoco.Events?
  /// This session's statusbar bridge, held so a switch that activates the
  /// handle can re-project its current registry: the newly watching surface
  /// never saw the renders that predate the switch.
  statusbar : @statusbar.StatusBar
  policy : @permission.PermissionPolicy
  mut model : String
  mut effort : String
  mut busy : Bool
  mut turn_no : Int32
  /// The parent's `ask_question`/`notify_user` instance, held only under the
  /// native projection so an answer to a non-blocking question (delivered
  /// through the existing `resolve_ui` command, keyed by `question_id`) can
  /// reach the registry that parked it. `None` for the default console.
  questions : @askquestion.AskQuestionTools?
  /// This session's MCP bridge, held so `/mcp login` can drive the OAuth flow
  /// against the same connection set the agent runs on.
  mcp : @mcp.MCPToolBridge?
  /// Per-session native Pi tool bridge; never shared across Agent handles.
  pi_guest : NativePiGuest?
  /// Live background children of this session, fed by the subagent event
  /// stream. `None` when the delegation surface was never composed. A turn
  /// finishing does not finish its detached children, so `busy` alone cannot
  /// tell whether a handle is safe to retire.
  children : NativeChildMeter?
  /// Native session-lifetime scope owner: the close signal that lets
  /// `Agent::run_scoped` retire when the host shuts the session down. `None`
  /// when the projection is off or the scope could not be activated.
  close : NativeSessionScope?
  lease : @fs.File?
  mut retiring : Bool
  mut operations : Int32
}

///|
/// One transport surface's independent workspace/session selection.
struct SurfaceBinding {
  cwd : String
  session_id : String
}

///|
/// Workspace-local platform and agents; an optional backend shares storage
/// across workspaces without sharing their execution context.
struct WorkspaceRuntime {
  cwd : String
  backend : ConsoleSessionBackend?
  /// Rebuilt on a model-manager switch: the platform owns the providers
  /// router, whose active slot is resolved from `settings.json` at build time.
  /// Reusing it would keep the previous manager's model selected.
  mut platform : @cetas_core.CetasPlatform
  mut catalog : &SessionCatalog
  handles : Map[String, SessionHandle]
  mut active_id : String
  mut permission_mode : @permission.PermissionMode
  zoo : Json
  /// Composed skills catalog (disk-discovered skills plus the extension
  /// builtins) captured at compose time: `/api/skills` reads this mirror of
  /// the session's skills extension instead of re-walking the filesystem.
  skills : @skills.SkillCatalog
}

///|
pub struct ConsoleRuntime {
  fs : &@workspace.WorkspaceFs
  home : String
  label : String
  protocol : String
  /// Native terminal UI projection opt-in, carried from `ConsoleConfig` to
  /// every session observer and UiPort this runtime composes.
  native_ui : Bool
  /// Fixed per-process at native startup: never infer a Pi runtime from UI mode.
  native_pi_enabled : Bool
  /// Host startup permission posture, carried from `ConsoleConfig`: the seed
  /// for the first workspace and every workspace composed on a later switch.
  /// Immutable — an interactive `/permission` switch only moves the live
  /// workspace, never this host policy.
  startup_permission : @permission.PermissionMode
  /// herdr presence opt-in, carried from `ConsoleConfig` to every workspace:
  /// a pane's agent state belongs to the process, so a workspace switch must
  /// not silently drop reporting.
  herdr_presence : Bool
  session_backend : ConsoleSessionBackend?
  session_leases : Bool
  /// Host I/O task group (MCP connections, provider tool planes).
  group : @async.TaskGroup
  /// Session-lifetime task group on posoco's core-async stack: the quota
  /// guard's recovery runtime (fuwaroid) runs here. `None` composes sessions
  /// without starting recovery.
  lifetime_group : @async.TaskGroup?
  hub : EventHub
  /// Connection-scoped selections; never mutate WorkspaceRuntime.active_id.
  surfaces : Map[String, SurfaceBinding]
  ui_registry : UiRegistry
  workspaces : Map[String, WorkspaceRuntime]
  /// Registry cwds not yet composed; combined lazily on first switch.
  mut registry : Array[String]
  mut active_cwd : String
  /// TTL-cached `@`-mention index for the active workspace: (built_at_ms,
  /// relative paths; directories carry a trailing `/`).
  mut file_index_cache : (Int64, Array[String])?
  /// Native-only bounded replay index cache (one compact line table per
  /// session revision). The default console never reads or writes it.
  replay_cache : NativeReplayCache
  /// Set by `shutdown_all` before it releases the existing session scopes.
  /// Composition that observes it releases its fresh handle instead of
  /// adding one nobody will signal again: posoco's `run_scoped` exits on the
  /// close signal, not on task cancellation, so a handle added after the
  /// sweep parks its scope owner forever and trips the async runtime's
  /// deadlock detector at task-group exit.
  mut stopping : Bool
  /// Session compositions in flight (boot, session switch, prefetch). The
  /// shutdown sweep drains to zero before returning: a protected compose's
  /// tail starts recovery actors on the core-async lifetime group, and the
  /// host may terminate that group the moment the sweep is done — spawning
  /// on a terminated group aborts the process.
  mut composing_handles : Int32
  handle_lifecycle : @async.Mutex
  navigation : @async.Mutex
  mut idle_sweep_running : Bool
}

///|
fn permission_mode_name(mode : @permission.PermissionMode) -> String {
  match mode {
    ReadOnly => "readonly"
    WorkspaceWrite => "workspace_write"
    Interactive => "interactive"
    Auto => "auto"
    Yolo => "yolo"
  }
}

///|
fn WorkspaceRuntime::active(self : WorkspaceRuntime) -> SessionHandle {
  match self.handles.get(self.active_id) {
    Some(handle) => handle
    None => abort("cetas-console: active session handle missing")
  }
}

///|
fn unwrap_workspace(workspace : WorkspaceRuntime?) -> WorkspaceRuntime {
  match workspace {
    Some(found) => found
    None => abort("cetas-console: workspace handle missing")
  }
}

///|
fn emit_workspace_snapshot(
  workspace : WorkspaceRuntime,
  handle : SessionHandle,
) -> Unit {
  handle.observer.emit_snapshot(
    handle.model,
    handle.effort,
    workspace.cwd,
    handle.busy,
    permission_mode_name(handle.policy.mode),
  )
}

///|
fn ConsoleRuntime::active(self : ConsoleRuntime) -> WorkspaceRuntime {
  match self.workspaces.get(self.active_cwd) {
    Some(workspace) => workspace
    None => abort("cetas-console: active workspace missing")
  }
}

///|
fn emit_handle_snapshot(
  workspace : WorkspaceRuntime,
  handle : SessionHandle,
) -> Unit {
  handle.observer.emit_snapshot(
    handle.model,
    handle.effort,
    workspace.cwd,
    handle.busy,
    permission_mode_name(handle.policy.mode),
  )
}

///|
pub fn ConsoleRuntime::emit_active_snapshot(self : ConsoleRuntime) -> Unit {
  let workspace = self.active()
  emit_handle_snapshot(workspace, workspace.active())
}

///|
/// Deliver the active snapshot to one attaching surface only.
pub fn ConsoleRuntime::emit_active_snapshot_to(
  self : ConsoleRuntime,
  subscription_id : String,
) -> Unit {
  let workspace = self.active()
  let handle = workspace.active()
  self.hub.emit_to(subscription_id, handle.session_id, "session.snapshot", extra=[
    ("model", Json::string(handle.model)),
    ("effort", Json::string(handle.effort)),
    ("cwd", Json::string(workspace.cwd)),
    ("busy", Json::boolean(handle.busy)),
    ("permission", Json::string(permission_mode_name(handle.policy.mode))),
    ("protocol", Json::string(handle.observer.protocol)),
  ])
}

///|
pub fn ConsoleRuntime::runtime_json(self : ConsoleRuntime) -> Json {
  let workspace = self.active()
  let handle = workspace.active()
  Json::object(
    Map::from_array([
      ("status", Json::string("ready")),
      ("runtime_epoch", Json::string(self.hub.runtime_epoch)),
      ("session_id", Json::string(handle.session_id)),
      ("model", Json::string(handle.model)),
      ("effort", Json::string(handle.effort)),
      ("model_manager", Json::string(manager_choice_id(handle.manager))),
      ("cwd", Json::string(workspace.cwd)),
      ("permission", Json::string(permission_mode_name(handle.policy.mode))),
      ("detail", Json::string("")),
    ]),
  )
}

///|
/// Read-only view of an ALREADY COMPOSED Session. A second terminal must
/// not create another Agent or writable journal just to observe a turn.
pub fn ConsoleRuntime::observe_session_json(
  self : ConsoleRuntime,
  session_id : String,
) -> Json {
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) if !handle.retiring => {
        let cursor = self.hub.current_cursor(session_id)
        return Json::object(
          Map::from_array([
            ("type", Json::string("session.snapshot")),
            ("session_id", Json::string(session_id)),
            ("runtime_epoch", Json::string(self.hub.runtime_epoch)),
            ("cursor", Json::number(cursor.to_double())),
            ("high_water_cursor", Json::number(cursor.to_double())),
            ("cursor_advance", Json::boolean(false)),
            ("busy", Json::boolean(handle.busy)),
            ("cwd", Json::string(workspace.cwd)),
            ("model", Json::string(handle.model)),
            ("effort", Json::string(handle.effort)),
            (
              "permission",
              Json::string(permission_mode_name(handle.policy.mode)),
            ),
          ]),
        )
      }
      _ => ()
    }
  }
  Json::object({
    "error": Json::string("Session is not composed in this Runtime"),
    // A refusal only describes this runtime; it does not grant writer ownership.
    "code": Json::string("session_not_composed"),
  })
}

///|
pub async fn ConsoleRuntime::observe_live_session_json(
  self : ConsoleRuntime,
  session_id : String,
) -> Json {
  if self.session_leases && self.sweep_detached_sessions() {
    self.schedule_idle_sweep()
  }
  self.observe_session_json(session_id)
}

///|
/// Resolve the target session: an explicit id composes a handle on demand in
/// the active workspace; without one, the workspace's active session runs.
async fn ConsoleRuntime::resolve_handle(
  self : ConsoleRuntime,
  session_id : String?,
) -> Result[SessionHandle, String] noraise {
  if self.stopping {
    return Err("runtime is shutting down")
  }
  let workspace = self.active()
  let id = session_id.unwrap_or(workspace.active_id)
  match workspace.handles.get(id) {
    Some(handle) if !handle.retiring => Ok(handle)
    _ => self.compose_handle(workspace, id)
  }
}

///|
/// Release one composed handle's session scope exactly the way `shutdown_all`
/// does: the close signal retires the parked `run_scoped` owner, or a
/// scope-less agent shuts down directly.
async fn release_handle_scope(handle : SessionHandle) -> Unit {
  // One explicit guest-lifetime boundary per SessionHandle. The JS VM must
  // not outlive retired Agent sessions (the handle cache is bounded).
  match handle.pi_guest {
    Some(guest) => {
      guest.retire()
      guest.hub.emit_out_of_band(handle.session_id, "pi.guest.retired")
    }
    None => ()
  }
  // The bridge's probe retries and reconnect refills are the only code that
  // spawns MCP connection actors on the core-async lifetime group from tasks
  // this sweep does not cancel; once that group terminates, a late commit
  // aborts the whole process in TaskGroup::spawn's terminated-group guard.
  // Closing first stops the retries and drains the actors while the group is
  // still alive. A failed drain must not fail the sweep: later handles still
  // need their scopes released.
  match handle.mcp {
    Some(bridge) => ignore(bridge.close() catch { _ => () })
    None => ()
  }
  match handle.close {
    Some(scope) => {
      ignore(scope.close.try_put(()))
      match scope.task.wait() {
        Ok(_) => ()
        Err(detail) =>
          raise SessionLeaseUnavailable("session shutdown failed: " + detail)
      }
    }
    None => handle.agent.shutdown()
  }
}

///|
fn close_session_lease(lease : @fs.File?) -> Unit {
  if lease is Some(file) {
    file.close()
  }
}

///|
async fn ConsoleRuntime::check_session_workspace(
  self : ConsoleRuntime,
  cwd : String,
  session_id : String,
) -> Result[Unit, String] noraise {
  if self.session_backend is Some(backend) {
    let expected = @fs_session.normalize_cwd(cwd)
    for _, workspace in self.workspaces {
      if workspace.handles.contains(session_id) &&
        @fs_session.normalize_cwd(workspace.cwd) != expected {
        return Err("session belongs to another workspace: " + workspace.cwd)
      }
    }
    let entry = backend.catalog.entry(session_id) catch {
      error => return Err(error.to_string())
    }
    if entry.cwd is Some(recorded) &&
      @fs_session.normalize_cwd(recorded) != expected {
      return Err("session belongs to another workspace: " + recorded)
    }
  }
  Ok(())
}

///|
async fn ConsoleRuntime::compose_handle(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
  session_id : String,
) -> Result[SessionHandle, String] noraise {
  self.handle_lifecycle.acquire()
  defer self.handle_lifecycle.release()
  self.compose_handle_locked(workspace, session_id)
}

///|
async fn ConsoleRuntime::compose_handle_locked(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
  session_id : String,
  inherited_lease~ : @fs.File? = None,
) -> Result[SessionHandle, String] noraise {
  if self.stopping {
    return Err("runtime is shutting down")
  }
  if workspace.handles.get(session_id) is Some(handle) {
    return if handle.retiring {
      Err("session is retiring: " + session_id)
    } else {
      Ok(handle)
    }
  }
  match workspace.catalog.check_id(session_id) {
    Err(reason) => return Err(reason)
    Ok(_) => ()
  }
  match self.check_session_workspace(workspace.cwd, session_id) {
    Err(reason) => return Err(reason)
    Ok(_) => ()
  }
  self.begin_composing()
  defer self.end_composing()
  @async.protect_from_cancel(async fn() {
    let lease = if self.session_leases && inherited_lease is None {
      Some(acquire_session_lease(self.home, session_id))
    } else {
      inherited_lease
    }
    errdefer (if inherited_lease is None { close_session_lease(lease) })
    let handle = compose_session_agent(
      self.fs,
      self.home,
      workspace.cwd,
      self.group,
      self.lifetime_group,
      workspace.platform,
      workspace.backend,
      self.hub,
      self.ui_registry,
      workspace.permission_mode,
      self.label,
      self.protocol,
      self.native_ui,
      self.native_pi_enabled,
      self.herdr_presence,
      session_id,
      lease,
    )
    if self.stopping {
      release_handle_scope(handle) catch {
        error => {
          workspace.handles[session_id] = handle
          handle.retiring = true
          return Err("session shutdown failed: " + error.to_string())
        }
      }
      if inherited_lease is None {
        close_session_lease(lease)
      }
      return Err("runtime is shutting down")
    }
    workspace.handles[session_id] = handle
    if self.session_leases {
      self.schedule_idle_sweep()
    }
    Ok(handle)
  }) catch {
    SessionLeaseUnavailable(detail) => Err(detail)
    error => Err(error.to_string())
  }
}

///|
fn collect_zoo(
  session_exts : Array[&@port.Extension],
  tail_exts : Array[&@posoco.Extension],
) -> Json {
  let all : Array[&@posoco.Extension] = []
  for ext in session_exts {
    all.push(ext)
  }
  for ext in tail_exts {
    all.push(ext)
  }
  Json::object(
    Map::from_array([("extensions", Json::array(ext_zoo_entries(all)))]),
  )
}

///|
pub async fn ConsoleRuntime::start_turn(
  self : ConsoleRuntime,
  prompt : String,
  session_id : String?,
  images~ : Array[@posoco.Content] = [],
) -> Result[String, String] noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  if handle.busy || handle.operations != 0 {
    return Err("a turn or session operation is already running")
  }
  let prompt = prompt.trim().to_owned()
  if prompt.is_empty() && images.is_empty() {
    return Err("prompt must not be empty")
  }

  handle.turn_no += 1
  let turn_id = "t-" + handle.turn_no.to_string()
  handle.busy = true
  handle.observer.begin_turn(turn_id)
  handle.observer.emit_turn_accepted(prompt)

  let agent = handle.agent
  let sid = handle.session_id
  let workspace = self.workspaces.get(handle.cwd) |> unwrap_workspace
  self.group.spawn_bg(async fn() {
    // Shutdown may arrive before this accepted turn enters the Agent.
    // Do not admit it after the serving-lifetime session scope is released.
    if self.stopping {
      handle.observer.emit_turn_failed("runtime is shutting down")
      handle.busy = false
      return
    }
    let outcome : Result[String, @posoco.AgentError] = Ok(
      @cetas_core.run_prompt(agent, prompt, sid, images~),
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
pub async fn ConsoleRuntime::abort_turn(
  self : ConsoleRuntime,
  session_id : String?,
) -> Unit noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(message) => {
      self.hub.emit("", "", "protocol.error", extra=[
        ("message", Json::string(message)),
      ])
      return
    }
  }
  let outcome = handle.agent.control().abort_active(None)
  handle.observer.emit_abort_result(outcome.to_string())
}

///|
/// Compose one agent bound to `session_id` over the workspace platform. The
/// agent itself is session-id agnostic; the id is chosen when turns run, so
/// switching sessions composes a fresh agent for the target id.
async fn compose_session_agent(
  fs : &@workspace.WorkspaceFs,
  home : String,
  cwd : String,
  group : @async.TaskGroup,
  lifetime_group : @async.TaskGroup?,
  platform : @cetas_core.CetasPlatform,
  backend : ConsoleSessionBackend?,
  hub : EventHub,
  ui_registry : UiRegistry,
  permission_mode : @permission.PermissionMode,
  label : String,
  protocol : String,
  native_ui : Bool,
  native_pi_enabled : Bool,
  herdr_presence : Bool,
  session_id : String,
  lease : @fs.File?,
) -> SessionHandle {
  let warn = async fn(text : String) noraise {
    if native_ui {
      hub.native_warning(session_id, text)
    } else {
      @stdio.stderr.write(@utf8.encode(label + ": " + text)[:]) catch {
        _ => ()
      }
    }
  }
  let ui_port : &@posoco.UiPort = HubUiPort::new(
    hub,
    ui_registry,
    session_id,
    native_ui~,
  )
  let approval : &@permission.ApprovalSource = UiBlockingApprovalSource::new(
    ui_port,
  )
  // Native only: hold the parent question instance so its lifecycle reaches
  // the terminal and the existing answer command can settle it.
  let questions = native_question_tools(hub, session_id, native_ui~)
  let feature_exts = build_compiled_recipe_features(
    ctx={ fs, cwd, home, },
    host_group=Some(group),
    askquestion=questions,
    // The MCP bridge joins `tail_exts` below; declaring its owner keeps every
    // published MCP tool out of the model request.
    extra_deferred_owners=["posoco_ext_mcp"],
  )
  let plan_review = ConsolePlanReview::ConsolePlanReview(ui_port)
  // The model manager is chosen from `~/.cetas/settings.json` before the
  // assembly: a Magpie binding takes the router's product position (one
  // ModelPort per Agent), and its quota-guard cadence is faster because the
  // gateway reports transient failures without a provider reset timestamp.
  let magpie = resolve_console_magpie_binding(fs, home~, warn~)
  let session = @cetas_core.build_cetas_session(
    platform~,
    cwd~,
    session_backend=match backend {
      Some(value) => Some((value.session)(cwd, session_id))
      None => None
    },
    feature_exts~,
    model_manager=match magpie {
      Some(binding) => {
        let face : ModelManagerFace = Magpie(binding)
        Some({
          extension: face.manager_extension(),
          port: face.manager_port(),
          control: face.manager_control(),
        })
      }
      None => None
    },
    ratelimit_probe_ms=if magpie is Some(_) { Some(60000L) } else { None },
    ratelimit_max_probe_ms=if magpie is Some(_) { Some(600000L) } else { None },
    ui=Some(ui_port),
    approval=Some(approval),
    tool_plane_group=Some(group),
    // Plan mode publishes its tool exemptions at construction, so it must be
    // built after the permission gate subscribes.
    events_exts=Some(fn(events) {
      [compose_plan_mode(events, plan_review, fs, cwd) as &@posoco.Extension]
    }),
    label~,
    warn~,
  )
  session.permission.mode = permission_mode
  let manager : ModelManagerFace = match magpie {
    Some(binding) => Magpie(binding)
    None => Providers(session.providers_router())
  }
  let policy = session.permission
  // The observer publishes the harness counters as typed status ops on the
  // session channel, under its own host-label owner.
  let observer = ConsoleObserver::new(
    hub,
    @cetas_core.mint_events_publisher(session.events, owner=label),
    session_id,
    protocol,
    native_ui~,
  )
  // The speed metrics publish their typed ops on the session event system the
  // bar below listens on.
  let speed_metrics = @stats.Stats()
  let statusbar = @statusbar.StatusBar(events=Some(session.events))
  seed_status(@cetas_core.mint_events_publisher(session.events, owner=label))
  // The active manager owns the "manager"/"model"/"model_slot" status
  // segments; published before the first snapshot so the bar never shows a
  // stale manager after a switch. The handle keeps the same publisher for
  // every later selection change.
  let manager_events = @cetas_core.mint_events_publisher(
    session.events,
    owner="cetas.model_manager",
  )
  manager.manager_publish_status(manager_events)
  let tail_exts : Array[&@posoco.Extension] = [
    observer as &@posoco.Extension,
    speed_metrics,
    statusbar,
  ]
  // herdr presence: this session's turn events drive the pane's agent state.
  // Detection is environment-gated, so a non-herdr pane registers nothing.
  if herdr_presence {
    match @herdr.HerdrReporter::detect() {
      Some(reporter) => tail_exts.push(reporter as &@posoco.Extension)
      None => ()
    }
  }
  // Native only: the real delegation surface, with child events forwarded to
  // this session's sink. The default console never composes it.
  let mut children : NativeChildMeter? = None
  match native_subagent_sink(hub, session_id, native_ui~) {
    Some(sink) => {
      let meter : NativeChildMeter = { live: Map::from_array([]), }
      tail_exts.push(
        compose_native_subagents(
          fs,
          home,
          cwd,
          group,
          ui_port,
          approval,
          manager,
          fn() { policy.mode() },
          observers=[sink, fn(event) { meter.observe(event) }],
        ),
      )
      children = Some(meter)
      observer.children = children
    }
    None => ()
  }
  // MCP joins as a tail extension: its live tools arrive after the session's
  // routing capture, so the static catalog stays free of duplicates.
  let mcp_bridge = compose_mcp_bridge(
    fs, home, cwd, group, lifetime_group, label,
  )
  tail_exts.push(mcp_bridge as &@posoco.Extension)
  reserve_mcp_tool_names(mcp_bridge, session.base_defs)
  let pi_guest = if native_ui && native_pi_enabled {
    let guest = NativePiGuest::new(session_id, hub)
    tail_exts.push(guest as &@posoco.Extension)
    Some(guest)
  } else {
    None
  }
  let agent = @cetas_core.compose_cetas_agent(
    session~,
    tail_exts~,
    runtime=Some(
      compose_mcp_runtime(mcp_bridge, manager.manager_port())
      as &@runtime.Runtime,
    ),
    runtime_group=lifetime_group,
  )
  let close = native_session_scope(group, agent, native_ui~, label)
  match pi_guest {
    Some(_) =>
      hub.emit_out_of_band(session_id, "pi.guest.ready", extra=[
        ("cwd", Json::string(cwd)),
        ("home", Json::string(home)),
      ])
    None => ()
  }
  {
    agent,
    session_id,
    cwd,
    session_port: session.session_store,
    observer,
    model: manager.manager_active_model_id(),
    effort: manager.manager_active_effort().unwrap_or("default"),
    manager,
    manager_events,
    statusbar,
    policy,
    busy: false,
    turn_no: 0,
    questions,
    mcp: Some(mcp_bridge),
    pi_guest,
    children,
    close,
    lease,
    retiring: false,
    operations: 0,
  }
}

///|
pub async fn ConsoleRuntime::switch_session(
  self : ConsoleRuntime,
  session_id : String,
) -> Result[String, String] noraise {
  self.navigation.acquire()
  defer self.navigation.release()
  let workspace = self.active()
  let handle = match self.compose_handle(workspace, session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  workspace.active_id = session_id
  emit_handle_snapshot(workspace, handle)
  handle.statusbar.republish()
  self.retire_idle_handles(workspace)
  Ok(session_id)
}

///|
/// Hard ceiling on retained session handles per workspace. Sessions are
/// journaled, so a retired handle recomposes from disk on demand; the ceiling
/// bounds agent/context retention across long `/new` sequences without
/// touching any live work.
const MAX_RETAINED_SESSION_HANDLES : Int32 = 8

///|
/// Pure retirement predicate, split from the handle so every guard is testable
/// without composing an agent that has a parked question. A handle may only be
/// dropped when no turn is running, no question is open or undelivered, and no
/// detached child is still live.
fn handle_retirable(
  busy : Bool,
  questions_open : Int32,
  questions_undelivered : Bool,
  children_live : Int32,
) -> Bool {
  !busy && questions_open == 0 && !questions_undelivered && children_live == 0
}

///|
fn session_handle_retirable(handle : SessionHandle) -> Bool {
  let questions_open = match handle.questions {
    Some(tools) => tools.open_questions().length()
    None => 0
  }
  let questions_undelivered = match handle.questions {
    Some(tools) => tools.has_undelivered()
    None => false
  }
  let children_live = match handle.children {
    Some(meter) => meter.live_count()
    None => 0
  }
  handle.operations == 0 &&
  handle.agent.control().active_run_id() is None &&
  handle_retirable(
    handle.busy,
    questions_open,
    questions_undelivered,
    children_live,
  )
}

///|
fn ConsoleRuntime::session_is_attached(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
  id : String,
) -> Bool {
  if workspace.cwd == self.active_cwd && workspace.active_id == id {
    return true
  }
  for _, surface in self.surfaces {
    if surface.cwd == workspace.cwd && surface.session_id == id {
      return true
    }
  }
  false
}

///|
async fn ConsoleRuntime::retire_handle(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
  handle : SessionHandle,
) -> Unit noraise {
  handle.retiring = true
  @async.protect_from_cancel(async fn() {
    release_handle_scope(handle)
    close_session_lease(handle.lease)
    workspace.handles.remove(handle.session_id)
    if self.session_leases {
      self.emit_host_event(handle.session_id, "session.released")
    }
  }) catch {
    error =>
      self.hub.native_warning(
        handle.session_id,
        "session retirement failed: " + error.to_string(),
      )
  }
}

///|
async fn ConsoleRuntime::sweep_detached_sessions(
  self : ConsoleRuntime,
) -> Bool noraise {
  self.handle_lifecycle.acquire()
  defer self.handle_lifecycle.release()
  if self.stopping {
    return false
  }
  let mut pending = false
  for _, workspace in self.workspaces {
    let victims : Array[SessionHandle] = []
    for id, handle in workspace.handles {
      if handle.retiring || self.session_is_attached(workspace, id) {
        continue
      }
      if session_handle_retirable(handle) && !self.ui_registry.has_session(id) {
        victims.push(handle)
      } else {
        pending = true
      }
    }
    for handle in victims {
      let id = handle.session_id
      if !self.session_is_attached(workspace, id) &&
        session_handle_retirable(handle) &&
        !self.ui_registry.has_session(id) {
        self.retire_handle(workspace, handle)
      } else {
        pending = true
      }
    }
  }
  pending
}

///|
fn ConsoleRuntime::schedule_idle_sweep(self : ConsoleRuntime) -> Unit {
  if !self.session_leases || self.stopping || self.idle_sweep_running {
    return
  }
  self.idle_sweep_running = true
  self.group.spawn_bg(async fn() {
    defer {
      self.idle_sweep_running = false
    }
    while !self.stopping && self.sweep_detached_sessions() {
      @async.sleep(250)
    }
  })
}

///|
async fn ConsoleRuntime::retire_idle_handles(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
) -> Unit noraise {
  if self.session_leases {
    if self.sweep_detached_sessions() {
      self.schedule_idle_sweep()
    }
    return
  }
  self.handle_lifecycle.acquire()
  defer self.handle_lifecycle.release()
  if self.stopping || workspace.handles.length() <= MAX_RETAINED_SESSION_HANDLES {
    return
  }
  let victims : Array[SessionHandle] = []
  for id, handle in workspace.handles {
    if workspace.handles.length() - victims.length() <=
      MAX_RETAINED_SESSION_HANDLES {
      break
    }
    if id != workspace.active_id &&
      !self.session_is_attached(workspace, id) &&
      !handle.retiring &&
      session_handle_retirable(handle) {
      victims.push(handle)
    }
  }
  for handle in victims {
    if handle.session_id != workspace.active_id &&
      !self.session_is_attached(workspace, handle.session_id) &&
      session_handle_retirable(handle) {
      self.retire_handle(workspace, handle)
    }
  }
}

///|
pub async fn ConsoleRuntime::new_session(
  self : ConsoleRuntime,
) -> Result[String, String] noraise {
  let session_id = mint_console_session_id(self.session_leases)
  self.switch_session(session_id)
}

///|
/// Release every session scope of a freshly built workspace that lost the
/// shutdown race: same hand-off as `shutdown_all`, applied to a workspace
/// that was never installed.
async fn release_workspace_scopes(workspace : WorkspaceRuntime) -> Unit {
  for _, handle in workspace.handles {
    release_handle_scope(handle)
    close_session_lease(handle.lease)
  }
}

///|
/// Switch the active workspace, composing its platform and first session on
/// first touch. Composition failures (bad cwd, broken recipe) surface as 409.
pub async fn ConsoleRuntime::switch_workspace(
  self : ConsoleRuntime,
  cwd : String,
) -> Result[String, String] noraise {
  self.navigation.acquire()
  defer self.navigation.release()
  if self.stopping {
    return Err("runtime is shutting down")
  }
  let normalized = @fs_session.normalize_cwd(cwd)
  if self.workspaces.get(normalized) is Some(workspace) {
    match self.compose_handle(workspace, workspace.active_id) {
      Ok(_) => ()
      Err(detail) => return Err(detail)
    }
    self.active_cwd = normalized
    self.emit_active_snapshot()
    self.retire_idle_handles(workspace)
    return Ok(normalized)
  }
  // The first-session build inside the workspace touches the lifetime group;
  // registered for shutdown_all's drain (see begin_composing).
  self.begin_composing()
  defer self.end_composing()
  let workspace : Result[WorkspaceRuntime, String] = @async.protect_from_cancel(async fn() {
      Ok(
        build_workspace(
          self.fs,
          self.home,
          normalized,
          self.group,
          self.lifetime_group,
          self.hub,
          self.ui_registry,
          self.startup_permission,
          self.label,
          self.protocol,
          self.native_ui,
          self.native_pi_enabled,
          self.herdr_presence,
          self.session_backend,
          self.session_leases,
        ),
      ) catch {
        error => Err(error.to_string())
      }
    },
  ) catch {
    error => return Err(error.to_string())
  }
  match workspace {
    Err(reason) => Err(reason)
    Ok(workspace) => {
      // A shutdown that swept during the build must not strand the fresh
      // workspace's parked scopes: release and refuse instead of installing.
      if self.stopping {
        release_workspace_scopes(workspace) catch {
          _ => ()
        }
        return Err("runtime is shutting down")
      }
      self.workspaces[normalized] = workspace
      self.registry = self.registry.filter(registered => {
        registered != normalized
      })
      self.sync_registry()
      self.active_cwd = normalized
      self.emit_active_snapshot()
      self.retire_idle_handles(workspace)
      Ok(normalized)
    }
  }
}

///|
/// Atomic cross-workspace resume. The target workspace and its session handle
/// are located or composed first; only when both exist does the active
/// workspace move, so a failure leaves the caller's workspace and session
/// exactly as they were. `permission` seeds a workspace this process has never
/// opened — an already-open workspace keeps the permission it has, and no
/// switch ever widens an inherited narrowed mode by accident. Background work
/// in the previous workspace keeps running; nothing is torn down.
pub async fn ConsoleRuntime::resume_workspace_session(
  self : ConsoleRuntime,
  cwd : String,
  session_id : String,
  permission : String?,
) -> Result[String, String] noraise {
  self.navigation.acquire()
  defer self.navigation.release()
  if self.stopping {
    return Err("runtime is shutting down")
  }
  let normalized = @fs_session.normalize_cwd(cwd)
  match self.check_session_workspace(normalized, session_id) {
    Err(reason) => return Err(reason)
    Ok(_) => ()
  }
  let workspace = match self.workspaces.get(normalized) {
    Some(workspace) => workspace
    None => {
      let mode = match permission {
        Some(name) =>
          match parse_permission_mode(name) {
            Ok(mode) => mode
            Err(reason) => return Err(reason)
          }
        None => self.startup_permission
      }
      // Same lifetime-group accounting as switch_workspace's build.
      self.begin_composing()
      defer self.end_composing()
      let built : Result[WorkspaceRuntime, String] = @async.protect_from_cancel(async fn() {
          Ok(
            build_workspace(
              self.fs,
              self.home,
              normalized,
              self.group,
              self.lifetime_group,
              self.hub,
              self.ui_registry,
              mode,
              self.label,
              self.protocol,
              self.native_ui,
              self.native_pi_enabled,
              self.herdr_presence,
              self.session_backend,
              self.session_leases,
            ),
          ) catch {
            error => Err(error.to_string())
          }
        },
      ) catch {
        error => return Err(error.to_string())
      }
      match built {
        Err(reason) => return Err(reason)
        Ok(workspace) => {
          // Same shutdown hand-off as switch_workspace: never install a
          // workspace whose scopes the sweep can no longer reach.
          if self.stopping {
            release_workspace_scopes(workspace) catch {
              _ => ()
            }
            return Err("runtime is shutting down")
          }
          workspace
        }
      }
    }
  }
  let handle = match self.compose_handle(workspace, session_id) {
    Ok(handle) => handle
    Err(reason) => {
      if !self.workspaces.contains(normalized) {
        release_workspace_scopes(workspace) catch {
          error =>
            self.hub.native_warning(
              session_id,
              "workspace retirement failed: " + error.to_string(),
            )
        }
      }
      return Err(reason)
    }
  }
  workspace.active_id = session_id
  self.workspaces[normalized] = workspace
  self.registry = self.registry.filter(registered => registered != normalized)
  self.active_cwd = normalized
  self.sync_registry()
  emit_handle_snapshot(workspace, handle)
  self.retire_idle_handles(workspace)
  Ok(session_id)
}

///|
/// Compose one session's agent handle without activating it, so a later
/// `switch_session` to the same id answers from the handle cache instead of
/// composing on the interactive path. Additive for every host: no events are
/// emitted and neither the active workspace nor the active session moves.
pub async fn ConsoleRuntime::prefetch_session(
  self : ConsoleRuntime,
  session_id : String,
) -> Result[String, String] noraise {
  let workspace = self.active()
  if self.session_leases {
    return workspace.catalog.check_id(session_id).map(fn(_) { session_id })
  }
  if workspace.handles.get(session_id) is Some(_) {
    return Ok(session_id)
  }
  match self.compose_handle(workspace, session_id) {
    Ok(_) => Ok(session_id)
    Err(reason) => Err(reason)
  }
}

///|
async fn ConsoleRuntime::sync_registry(self : ConsoleRuntime) -> Unit noraise {
  let cwds = self.registry.copy()
  for cwd, _ in self.workspaces {
    if !cwds.contains(cwd) {
      cwds.push(cwd)
    }
  }
  save_registry(self.home, cwds) catch {
    error =>
      if self.native_ui {
        self.hub.native_warning("", "registry write failed: \{error}")
      } else {
        @stdio.stderr.write(
          @utf8.encode(self.label + ": registry write failed: \{error}")[:],
        ) catch {
          _ => ()
        }
      }
  }
}

///|
pub fn ConsoleRuntime::workspaces_json(self : ConsoleRuntime) -> Json {
  let workspaces : Array[Json] = []
  for cwd in self.registry {
    if self.workspaces.contains(cwd) {
      continue
    }
    let name = match cwd.split("/").last() {
      Some(part) => part.to_owned()
      None => cwd
    }
    workspaces.push(
      Json::object(
        Map::from_array([
          ("cwd", Json::string(cwd)),
          ("name", Json::string(name)),
          ("active", Json::boolean(false)),
          ("active_session", Json::string("")),
        ]),
      ),
    )
  }
  for cwd, workspace in self.workspaces {
    let name = match cwd.split("/").last() {
      Some(part) => part.to_owned()
      None => cwd
    }
    workspaces.push(
      Json::object(
        Map::from_array([
          ("cwd", Json::string(cwd)),
          ("name", Json::string(name)),
          ("active", Json::boolean(cwd == self.active_cwd)),
          ("active_session", Json::string(workspace.active_id)),
        ]),
      ),
    )
  }
  Json::object(
    Map::from_array([
      ("active", Json::string(self.active_cwd)),
      ("workspaces", Json::array(workspaces)),
    ]),
  )
}

///|
async fn ConsoleRuntime::persist_model_selection(
  self : ConsoleRuntime,
  handle : SessionHandle,
) -> Unit noraise {
  let selection = @cetas_core.ActiveModelSelection::from_current(
    handle.model,
    handle.manager.manager_active_effort(),
  )
  @cetas_core.write_active_model_selection(self.fs, home=self.home, selection) catch {
    error =>
      if self.native_ui {
        self.hub.native_warning(
          handle.session_id,
          "persist model selection failed: \{error}",
        )
      } else {
        @stdio.stderr.write(
          @utf8.encode(
            self.label + ": persist model selection failed: \{error}",
          )[:],
        ) catch {
          _ => ()
        }
      }
  }
}

///|
pub async fn ConsoleRuntime::switch_model(
  self : ConsoleRuntime,
  slot_id : String,
  session_id : String?,
) -> Result[Unit, String] noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  handle.operations += 1
  defer {
    handle.operations -= 1
  }
  if handle.busy {
    return Err("a turn is already running in this session")
  }
  // Model ids are opaque manager-local keys: the providers manager treats
  // them as ext-llm slot ids, Magpie as gateway catalog ids. A failed switch
  // never mutates the manager state.
  match handle.manager {
    Providers(router) =>
      router.switch_slot(slot_id) catch {
        error => return Err(error.to_string())
      }
    Magpie(binding) =>
      (binding.runtime.manager() as &@modelmgmt.ModelManagerControl).select_model(
        slot_id,
      ) catch {
        error => return Err(error.to_string())
      }
  }
  handle.model = slot_id
  handle.effort = handle.manager.manager_active_effort().unwrap_or("default")
  self.persist_model_selection(handle)
  self.emit_active_snapshot()
  // The bar renders from its segment registry, and the router's own `model`
  // op cannot carry the full slot id; re-announce the manager segments so the
  // status line follows the selection instead of the pre-switch slot.
  handle.manager.manager_publish_status(handle.manager_events)
  Ok(())
}

///|
pub async fn ConsoleRuntime::select_effort(
  self : ConsoleRuntime,
  effort : String,
  session_id : String?,
) -> Result[Unit, String] noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  handle.operations += 1
  defer {
    handle.operations -= 1
  }
  if handle.busy {
    return Err("a turn is already running in this session")
  }
  match handle.manager {
    Providers(router) =>
      router.select_effort(handle.model, effort) catch {
        error => return Err(error.to_string())
      }
    Magpie(binding) =>
      (binding.runtime.manager() as &@modelmgmt.ModelManagerControl).select_effort(
        effort,
      ) catch {
        error => return Err(error.to_string())
      }
  }
  handle.effort = effort
  self.persist_model_selection(handle)
  self.emit_active_snapshot()
  // Magpie's own `model` segment carries the effort and only the manager
  // publishes it; Providers re-registers the unchanged slot/manager pair.
  handle.manager.manager_publish_status(handle.manager_events)
  Ok(())
}

///|
pub fn ConsoleRuntime::set_permission(
  self : ConsoleRuntime,
  mode_name : String,
) -> Result[Unit, String] {
  let mode = match parse_permission_mode(mode_name) {
    Ok(mode) => mode
    Err(reason) => return Err(reason)
  }
  let workspace = self.active()
  workspace.permission_mode = mode
  for _, handle in workspace.handles {
    handle.policy.mode = mode
  }
  self.emit_active_snapshot()
  Ok(())
}

///|
/// Switch the model manager for every future composition: persist the choice
/// to `~/.cetas/settings.json`, retire every live handle, and recompose the
/// active session under the new manager. Requires an idle session everywhere
/// — a manager swap mid-turn would race the running ModelPort. A recompose
/// failure restores the previous settings text and recomposes back under the
/// old manager; if that recovery fails too, both errors surface.
pub async fn ConsoleRuntime::switch_model_manager(
  self : ConsoleRuntime,
  choice : String,
) -> Result[Json, String] noraise {
  match choice {
    "providers" | "magpie" => ()
    _ => return Err("model manager must be providers or magpie")
  }
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      if handle.busy {
        return Err("model manager switch requires an idle session")
      }
    }
  }
  // Snapshot the raw settings text so a failed recompose can restore exactly
  // what the user had, byte for byte.
  let settings_path = self.home + "/.cetas/settings.json"
  let snapshot : String? = match
    @workspace.read_file_result(self.fs, settings_path) {
    Content(text) => Some(text)
    _ => None
  }
  @cetas_core.write_model_manager_choice(self.fs, home=self.home, choice~) catch {
    error => return Err(error.to_string())
  }
  // Retire every live handle: composition reads the manager choice fresh, so
  // the next compose is the switch. The pending-turn interruption from
  // `shutdown_all` is unnecessary — the busy guard above emptied the field.
  match self.recompose_all_handles() {
    Ok(state) => Ok(state)
    Err(message) => {
      self.restore_settings_snapshot(settings_path, snapshot)
      match self.recompose_all_handles() {
        Ok(_) =>
          Err(
            "model manager switch to \{choice} failed: \{message}; the previous manager was restored",
          )
        Err(recovery_message) =>
          Err(
            "model manager switch to \{choice} failed: \{message}; recovery failed: \{recovery_message}",
          )
      }
    }
  }
}

///|
/// Parse a wire permission name. `auto` needs a DecisionPort this console
/// host has not composed, so it is rejected like an unknown name.
fn parse_permission_mode(
  mode_name : String,
) -> Result[@permission.PermissionMode, String] {
  match mode_name {
    "readonly" => Ok(@permission.PermissionMode::ReadOnly)
    "workspace_write" => Ok(@permission.PermissionMode::WorkspaceWrite)
    "yolo" => Ok(@permission.PermissionMode::Yolo)
    "interactive" => Ok(@permission.PermissionMode::Interactive)
    "auto" =>
      Err(
        "permission mode 'auto' needs a DecisionPort, which this console host has not composed",
      )
    other => Err("unknown permission mode: \{other}")
  }
}

///|
pub async fn ConsoleRuntime::model_slots_json(
  self : ConsoleRuntime,
  session_id : String?,
) -> Json noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(_) => self.active().active()
  }
  let active_id = handle.model
  let slots : Array[Json] = []
  match handle.manager {
    Providers(router) => {
      router.refresh_model_metadata_in_background()
      for slot in router.list_slots() {
        let window = router.context_window_reading(slot)
        let efforts : Array[Json] = []
        for effort in slot.thinking_efforts {
          efforts.push(Json::string(effort))
        }
        slots.push(
          Json::object(
            Map::from_array([
              ("id", Json::string(slot.id)),
              ("label", Json::string(slot.label)),
              ("provider", Json::string(slot.provider_id)),
              ("model", Json::string(slot.model_id)),
              ("active", Json::boolean(slot.id == active_id)),
              ("efforts", Json::array(efforts)),
              (
                "default_effort",
                match slot.default_effort {
                  Some(effort) => Json::string(effort)
                  None => Json::null()
                },
              ),
              (
                "group",
                match slot.display_group {
                  Some(group) => Json::string(group)
                  None => Json::null()
                },
              ),
              ("context_window", Json::number(window.tokens.to_double())),
              ("context_window_source", Json::string(window.source)),
              ("context_window_stale", Json::boolean(window.stale)),
            ]),
          ),
        )
      }
    }
    // The Magpie catalog projects into the same slot shape one-for-one; the
    // picker never learns which manager served the list.
    Magpie(_) =>
      for slot in handle.manager.manager_catalog_slots_json() {
        slots.push(slot)
      }
  }
  Json::object(
    Map::from_array([
      ("session_id", Json::string(handle.session_id)),
      ("active", Json::string(active_id)),
      ("effort", Json::string(handle.effort)),
      ("permission", Json::string(permission_mode_name(handle.policy.mode))),
      ("manager", Json::string(manager_choice_id(handle.manager))),
      ("slots", Json::array(slots)),
    ]),
  )
}

///|
/// Re-push the active session's presentation after a sink attaches: the
/// statusbar registry is re-projected as a fresh render (the new connection
/// never saw the composition-time renders, and the turn/step reseed must not
/// be the only thing keeping the strip alive), and the harness counters are
/// re-announced as typed status ops.
pub fn ConsoleRuntime::republish_status(self : ConsoleRuntime) -> Unit {
  let handle = self.active().active()
  handle.observer.publish_turn_count()
  handle.observer.publish_step_count()
  handle.statusbar.republish()
}

///|
pub fn ConsoleRuntime::zoo_json(self : ConsoleRuntime) -> Json {
  self.active().zoo
}

///|
/// Native picker metadata only; shared sessions_json keeps its existing shape.
pub async fn ConsoleRuntime::session_catalog_json(
  self : ConsoleRuntime,
  scope : String,
  after : String,
  limit : Int32,
) -> Json {
  if !self.native_ui {
    return replay_error("session_catalog is native-only")
  }
  match self.session_backend {
    Some(backend) =>
      native_database_catalog_json(
        backend,
        self.active_cwd,
        self.active().active_id,
        scope,
        after,
        limit,
      )
    None =>
      native_session_catalog_json(
        self.home,
        self.active_cwd,
        self.active().active_id,
        scope,
        after,
        limit,
      )
  }
}

///|
pub async fn ConsoleRuntime::sessions_json(self : ConsoleRuntime) -> Json {
  let workspace = self.active()
  let active_id = workspace.active_id
  let sessions : Array[Json] = []
  if workspace.backend is Some(backend) {
    let cwd = @fs_session.normalize_cwd(workspace.cwd)
    let entries = (backend.entries)() catch {
      error => return replay_error(error.to_string())
    }
    for entry in entries {
      if entry.cwd == Some(cwd) {
        sessions.push(
          Json::object({
            "id": Json::string(entry.id),
            "title": Json::string(entry.title),
            "active": Json::boolean(entry.id == active_id),
          }),
        )
      }
    }
  } else {
    let ids = workspace.catalog.list_ids()
    for index in 0..<ids.length() {
      let id = ids[ids.length() - 1 - index]
      if self.native_ui {
        // Native path: the title comes from the metadata line plus the legacy
        // first-user line, streamed. `entry` (store.summary -> store.load) would
        // materialise every listed session, which is exactly the long-session
        // cost this seam removes.
        let path = match workspace.catalog.transcript_path(id) {
          Ok(path) => path
          Err(_) => continue
        }
        let title = match native_replay_title(id, path) {
          Ok(title) => title
          Err(_) => continue
        }
        sessions.push(
          Json::object(
            Map::from_array([
              ("id", Json::string(id)),
              ("title", Json::string(title)),
              ("active", Json::boolean(id == active_id)),
            ]),
          ),
        )
      } else {
        let entry = workspace.catalog.entry(id) catch { _ => continue }
        sessions.push(
          Json::object(
            Map::from_array([
              ("id", Json::string(entry.id)),
              ("title", Json::string(entry.title)),
              ("active", Json::boolean(entry.id == active_id)),
            ]),
          ),
        )
      }
    }
  }
  Json::object(
    Map::from_array([
      ("active", Json::string(active_id)),
      ("cwd", Json::string(workspace.cwd)),
      ("sessions", Json::array(sessions)),
    ]),
  )
}

///|
/// Workspace-scoped warning sink: native hosts surface it as a config warning
/// on the unaddressed session, stdio hosts on stderr. Shared by the first
/// build and every manager-switch rebuild.
fn workspace_warn(
  hub : EventHub,
  native_ui : Bool,
  label : String,
) -> async (String) -> Unit noraise {
  async fn(text : String) noraise {
    if native_ui {
      hub.native_warning("", text)
    } else {
      @stdio.stderr.write(@utf8.encode(label + ": " + text)[:]) catch {
        _ => ()
      }
    }
  }
}

///|
/// Resolve one workspace's platform and session catalog again from the current
/// `settings.json`. A model-manager switch rewrites those settings, and the
/// platform owns the providers router whose active slot is resolved at build
/// time: reusing it would compose the switched-to manager over the previous
/// manager's model selection.
async fn ConsoleRuntime::rebuild_workspace_platform(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
) -> Result[Unit, String] noraise {
  let warn = workspace_warn(self.hub, self.native_ui, self.label)
  let platform = @cetas_core.build_cetas_platform(
    home=self.home,
    cwd=workspace.cwd,
    self.fs,
    permission_mode=@permission.PermissionMode::ReadOnly,
    mcp_group=Some(self.group),
    label=self.label,
    warn~,
  ) catch {
    error => return Err(error.to_string())
  }
  workspace.platform = platform
  workspace.catalog = match workspace.backend {
    Some(value) => value.catalog
    None => FsSessionCatalog::new(platform.session_store)
  }
  Ok(())
}

///|
/// Build one workspace runtime: platform, catalog, and the first session
/// handle. Failures propagate so a bad cwd never registers silently.
async fn build_workspace(
  fs : &@workspace.WorkspaceFs,
  home : String,
  cwd : String,
  group : @async.TaskGroup,
  lifetime_group : @async.TaskGroup?,
  hub : EventHub,
  ui_registry : UiRegistry,
  permission_mode : @permission.PermissionMode,
  label : String,
  protocol : String,
  native_ui : Bool,
  native_pi_enabled : Bool,
  herdr_presence : Bool,
  backend : ConsoleSessionBackend?,
  session_leases : Bool,
) -> WorkspaceRuntime {
  let warn = workspace_warn(hub, native_ui, label)
  let platform = @cetas_core.build_cetas_platform(
    home~,
    cwd~,
    fs,
    permission_mode=@permission.PermissionMode::ReadOnly,
    mcp_group=Some(group),
    label~,
    warn~,
  )
  let first_session_id = mint_console_session_id(session_leases)
  let lease = if session_leases {
    Some(acquire_session_lease(home, first_session_id))
  } else {
    None
  }
  errdefer close_session_lease(lease)
  let ui_port : &@posoco.UiPort = HubUiPort::new(
    hub,
    ui_registry,
    first_session_id,
    native_ui~,
  )
  let approval : &@permission.ApprovalSource = UiBlockingApprovalSource::new(
    ui_port,
  )
  let questions = native_question_tools(hub, first_session_id, native_ui~)
  let mut first_children : NativeChildMeter? = None
  let feature_exts = build_compiled_recipe_features(
    ctx={ fs, cwd, home, },
    host_group=Some(group),
    askquestion=questions,
    // The MCP bridge joins `tail_exts` below; declaring its owner keeps every
    // published MCP tool out of the model request.
    extra_deferred_owners=["posoco_ext_mcp"],
  )
  let plan_review = ConsolePlanReview::ConsolePlanReview(ui_port)
  // Same manager resolution as `compose_session_agent`: the choice lives in
  // `~/.cetas/settings.json`, so a restart composes the same manager.
  let magpie = resolve_console_magpie_binding(fs, home~, warn~)
  let session = @cetas_core.build_cetas_session(
    platform~,
    cwd~,
    session_backend=match backend {
      Some(value) => Some((value.session)(cwd, first_session_id))
      None => None
    },
    feature_exts~,
    model_manager=match magpie {
      Some(binding) => {
        let face : ModelManagerFace = Magpie(binding)
        Some({
          extension: face.manager_extension(),
          port: face.manager_port(),
          control: face.manager_control(),
        })
      }
      None => None
    },
    ratelimit_probe_ms=if magpie is Some(_) { Some(60000L) } else { None },
    ratelimit_max_probe_ms=if magpie is Some(_) { Some(600000L) } else { None },
    ui=Some(ui_port),
    approval=Some(approval),
    tool_plane_group=Some(group),
    // Plan mode publishes its tool exemptions at construction, so it must be
    // built after the permission gate subscribes.
    events_exts=Some(fn(events) {
      [compose_plan_mode(events, plan_review, fs, cwd) as &@posoco.Extension]
    }),
    label~,
    warn~,
  )
  session.permission.mode = permission_mode
  let observer = ConsoleObserver::new(
    hub,
    @cetas_core.mint_events_publisher(session.events, owner=label),
    first_session_id,
    protocol,
    native_ui~,
  )
  let manager : ModelManagerFace = match magpie {
    Some(binding) => Magpie(binding)
    None => Providers(session.providers_router())
  }
  let policy = session.permission
  // The speed metrics publish their typed ops on the session event system the
  // bar listens on.
  let speed_metrics = @stats.Stats()
  let statusbar = @statusbar.StatusBar(events=Some(session.events))
  seed_status(@cetas_core.mint_events_publisher(session.events, owner=label))
  let manager_events = @cetas_core.mint_events_publisher(
    session.events,
    owner="cetas.model_manager",
  )
  manager.manager_publish_status(manager_events)
  let tail_exts : Array[&@posoco.Extension] = [
    observer as &@posoco.Extension,
    speed_metrics,
    statusbar,
  ]
  // herdr presence: this session's turn events drive the pane's agent state.
  // Detection is environment-gated, so a non-herdr pane registers nothing.
  if herdr_presence {
    match @herdr.HerdrReporter::detect() {
      Some(reporter) => tail_exts.push(reporter as &@posoco.Extension)
      None => ()
    }
  }
  match native_subagent_sink(hub, first_session_id, native_ui~) {
    Some(sink) => {
      let meter : NativeChildMeter = { live: Map::from_array([]), }
      tail_exts.push(
        compose_native_subagents(
          fs,
          home,
          cwd,
          group,
          ui_port,
          approval,
          manager,
          fn() { policy.mode() },
          observers=[sink, fn(event) { meter.observe(event) }],
        ),
      )
      first_children = Some(meter)
      observer.children = first_children
    }
    None => ()
  }
  // MCP joins as a tail extension: its live tools arrive after the session's
  // routing capture, so the static catalog stays free of duplicates.
  let mcp_bridge = compose_mcp_bridge(
    fs, home, cwd, group, lifetime_group, label,
  )
  tail_exts.push(mcp_bridge as &@posoco.Extension)
  reserve_mcp_tool_names(mcp_bridge, session.base_defs)
  let pi_guest = if native_ui && native_pi_enabled {
    let guest = NativePiGuest::new(first_session_id, hub)
    tail_exts.push(guest as &@posoco.Extension)
    Some(guest)
  } else {
    None
  }
  let agent = @cetas_core.compose_cetas_agent(
    session~,
    tail_exts~,
    runtime=Some(
      compose_mcp_runtime(mcp_bridge, manager.manager_port())
      as &@runtime.Runtime,
    ),
    runtime_group=lifetime_group,
  )
  let close = native_session_scope(group, agent, native_ui~, label)
  let handle : SessionHandle = {
    agent,
    session_id: first_session_id,
    cwd,
    session_port: session.session_store,
    observer,
    model: manager.manager_active_model_id(),
    effort: manager.manager_active_effort().unwrap_or("default"),
    manager,
    manager_events,
    statusbar,
    policy,
    busy: false,
    turn_no: 0,
    questions,
    mcp: Some(mcp_bridge),
    pi_guest,
    children: first_children,
    close,
    lease,
    retiring: false,
    operations: 0,
  }
  let zoo = collect_zoo(session.exts, tail_exts)
  let skills = compose_skills_catalog(
    fs,
    cwd,
    home,
    manuals=@forme.Forme::Forme().builtin_manual_skills(),
  )
  let handles : Map[String, SessionHandle] = Map::from_array([
    (first_session_id, handle),
  ])
  let catalog : &SessionCatalog = match backend {
    Some(value) => value.catalog
    None => FsSessionCatalog::new(platform.session_store)
  }
  {
    cwd,
    backend,
    platform,
    catalog,
    handles,
    active_id: first_session_id,
    permission_mode,
    zoo,
    skills,
  }
}

///|
pub async fn compose_console_runtime(
  config : ConsoleConfig,
  cwd : String,
  group : @async.TaskGroup,
  lifetime_group~ : @async.TaskGroup? = None,
) -> ConsoleRuntime {
  let hub = EventHub::new()
  if config.native_ui {
    hub.enable_native_retention()
  }
  let ui_registry = UiRegistry::new()
  let backend = config.session_backend
  let first = build_workspace(
    config.fs,
    config.home,
    cwd,
    group,
    lifetime_group,
    hub,
    ui_registry,
    config.permission_mode,
    config.label,
    config.protocol,
    config.native_ui,
    config.native_pi_enabled,
    config.herdr_presence,
    backend,
    config.session_leases,
  )
  let workspaces : Map[String, WorkspaceRuntime] = Map::from_array([
    (cwd, first),
  ])
  let registry : Array[String] = load_registry_with_legacy(config.home) catch {
    _ => []
  }
  let registry = registry.filter(registered => registered != cwd)
  {
    fs: config.fs,
    home: config.home,
    label: config.label,
    protocol: config.protocol,
    native_ui: config.native_ui,
    native_pi_enabled: config.native_pi_enabled,
    startup_permission: config.permission_mode,
    herdr_presence: config.herdr_presence,
    session_backend: backend,
    session_leases: config.session_leases,
    group,
    lifetime_group,
    hub,
    surfaces: Map([]),
    ui_registry,
    workspaces,
    registry,
    active_cwd: cwd,
    file_index_cache: None,
    replay_cache: NativeReplayCache::new(),
    stopping: false,
    composing_handles: 0,
    handle_lifecycle: @async.Mutex(),
    navigation: @async.Mutex(),
    idle_sweep_running: false,
  }
}

///|
/// Drop this host's herdr pane authority. Needed by exits that never reach an
/// Agent shutdown: a composition that failed after detection registered the
/// pane leaves no Lifecycle behind to release it, and herdr would keep showing
/// an agent for a process that is gone. Environment-gated like detection, so
/// outside a managed pane this is a no-op.
pub fn release_herdr_presence() -> Unit {
  match @herdr.HerdrReporter::from_env() {
    Some(reporter) => reporter.release()
    None => ()
  }
}

///|
pub async fn ConsoleRuntime::compact_surface_session(
  self : ConsoleRuntime,
  surface_id : String,
) -> Unit {
  match self.resolve_surface_handle(surface_id, None) {
    Ok(handle) => {
      handle.operations += 1
      defer {
        handle.operations -= 1
      }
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
  let id = self.active_session_id()
  let handle = match self.resolve_handle(Some(id)) {
    Ok(handle) => handle
    Err(message) => {
      self.hub.native_warning(id, message)
      return
    }
  }
  handle.operations += 1
  defer {
    handle.operations -= 1
  }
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
  let workspace = self.active()
  self.handle_lifecycle.acquire()
  defer self.handle_lifecycle.release()
  if self.stopping ||
    workspace.handles.get(session_id) is Some({ retiring: true, .. }) {
    return Err("session is stopping")
  }
  try {
    let temporary = if self.session_leases &&
      !workspace.handles.contains(session_id) {
      Some(acquire_session_lease(self.home, session_id))
    } else {
      None
    }
    defer close_session_lease(temporary)
    workspace.catalog.set_name(session_id, name)
    Ok(())
  } catch {
    SessionLeaseUnavailable(detail) => Err(detail)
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
  let handle = match self.compose_handle(workspace, target_session) {
    Ok(found) => found
    Err(reason) => return Err(reason)
  }
  self.surfaces[surface_id] = {
    cwd: target_cwd,
    session_id: handle.session_id,
  }
  self.hub.filter_session(surface_id, handle.session_id)
  self.hub.emit_to(surface_id, handle.session_id, "session.snapshot", extra=[
    ("model", Json::string(handle.model)),
    ("effort", Json::string(handle.effort)),
    ("cwd", Json::string(target_cwd)),
    ("busy", Json::boolean(handle.busy)),
    ("permission", Json::string(permission_mode_name(handle.policy.mode))),
    ("protocol", Json::string(handle.observer.protocol)),
  ])
  self.schedule_idle_sweep()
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
  if handle.busy || handle.operations != 0 {
    return Err("a turn or session operation is already running")
  }
  let prompt = prompt.trim().to_owned()
  if prompt.is_empty() {
    return Err("prompt must not be empty")
  }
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
    Some(handle) if !handle.retiring => Ok(handle)
    _ => self.compose_handle(workspace, id)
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
  self.schedule_idle_sweep()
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
  self.handle_lifecycle.acquire()
  self.handle_lifecycle.release()
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      // A pending or active turn must be interrupted before its session
      // scope is released, otherwise the task group may never drain.
      if handle.busy {
        ignore(handle.agent.control().abort_active(None))
      }
      // Native sessions own exactly one `run_scoped`, and that scope is the
      // Agent's shutdown owner: releasing it makes `run_scoped` retire the
      // Agent itself (task runtime, wakeup pump, lifecycle shutdown). Calling
      // `shutdown` here as well would race it, so the signal is the whole
      // hand-off. The host task group drains the parked owner on exit.
      release_handle_scope(handle)
      close_session_lease(handle.lease)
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

///|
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
