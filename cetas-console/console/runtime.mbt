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
  /// Opt-in for the interactive `/credentials` command. Only a terminal host
  /// may change the backend; server-style hosts read the shared setting
  /// without offering a switch.
  credential_commands : Bool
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
  credential_commands~ : Bool = false,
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
    credential_commands,
  }
}

///|
/// One running session: a composed agent plus its live turn state. Handles
/// run concurrently within a workspace; each owns its observer for event
/// attribution.
priv struct SessionHandle {
  agent : @posoco.Agent
  events : @posoco.EventSystem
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
  /// M7 peer tool surface, composed for the native terminal projection.
  peer_host : PeerHost?
  /// Bounded, locally authorized delegation runner for inbound delegate
  /// requests. `None` when this process did not compose the subagent surface.
  peer_delegate : @cetas_core.CetasPeerDelegate?
  /// Live background children of this session, fed by the subagent event
  /// stream. `None` when the delegation surface was never composed. A turn
  /// finishing does not finish its detached children, so `busy` alone cannot
  /// tell whether a handle is safe to retire.
  children : NativeChildMeter?
  /// Native session-lifetime scope owner: the close signal that lets
  /// `Agent::run_scoped` retire when the host shuts the session down. `None`
  /// when the projection is off or the scope could not be activated.
  close : @aqueue.Queue[Unit]?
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
  /// `/credentials` opt-in, carried from `ConsoleConfig`.
  credential_commands : Bool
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
  /// Bounded `(path, size_bytes, modified_ms)` metadata cache for `/sessions`
  /// catalog pages and native session summaries.
  catalog_cache : NativeSessionCatalogCache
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
fn session_handle_is_busy(handle : SessionHandle) -> Bool {
  handle.busy || handle.agent.control().active_run_id() is Some(_)
}

///|
/// Re-bind the process-global `@devkit.events_system_default()` cell to the
/// target handle's `EventSystem`. When multiple sessions or workspaces live
/// concurrently in `ConsoleRuntime`, extensions reading `events_system_default()`
/// at turn/tool execution time must publish onto the active handle's channel.
fn activate_handle_events(handle : SessionHandle) -> Unit {
  @devkit.events_system_register(handle.events)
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
    session_handle_is_busy(handle),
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
    session_handle_is_busy(handle),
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
    ("busy", Json::boolean(session_handle_is_busy(handle))),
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
/// Resolve the target session: an explicit id composes a handle on demand in
/// the active workspace; without one, the workspace's active session runs.
async fn ConsoleRuntime::resolve_handle(
  self : ConsoleRuntime,
  session_id : String?,
) -> Result[SessionHandle, String] noraise {
  let workspace = self.active()
  match session_id {
    Some(id) =>
      match workspace.handles.get(id) {
        Some(handle) => Ok(handle)
        None => self.compose_handle(workspace, id)
      }
    None => Ok(workspace.active())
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
    Some(close) => ignore(close.try_put(()) catch { _ => false })
    None => handle.agent.shutdown()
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
  // Fast refusal: never start a fresh composition once the shutdown sweep
  // has begun (the mid-compose window is handled after the protected region).
  if self.stopping {
    return Err("runtime is shutting down")
  }
  match workspace.catalog.check_id(session_id) {
    Err(reason) => return Err(reason)
    Ok(_) => ()
  }
  match self.check_session_workspace(workspace.cwd, session_id) {
    Err(reason) => return Err(reason)
    Ok(_) => ()
  }
  // Registered for shutdown_all's drain (see begin_composing).
  self.begin_composing()
  defer self.end_composing()
  // Composition suspends on disk I/O, so a shutdown can land mid-compose:
  // `shutdown_all` may already have swept the workspace's handles. Protect
  // the compose-and-decide region, then either install the handle or — once
  // stopping — release the fresh scope instead of parking it on a close
  // signal nobody will ever send.
  let handle : Result[SessionHandle, String] = @async.protect_from_cancel(async fn() {
    Ok(
      compose_session_agent(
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
        self.credential_commands,
        session_id,
      ),
    ) catch {
      error => Err(error.to_string())
    }
  }) catch {
    error => return Err(error.to_string())
  }
  match handle {
    Ok(handle) => {
      if self.stopping {
        release_handle_scope(handle) catch {
          _ => ()
        }
        return Err("runtime is shutting down")
      }
      match workspace.handles.get(session_id) {
        Some(installed) => {
          release_handle_scope(handle) catch {
            _ => ()
          }
          Ok(installed)
        }
        None => {
          workspace.handles[session_id] = handle
          Ok(handle)
        }
      }
    }
    Err(reason) => Err(reason)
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
  self.launch_handle_turn(handle, prompt, images~)
}

///|
/// Shared turn launcher for both the primary console and any attached surface
/// in a same-session full-duplex session. Every occupant watching `handle`
/// receives `turn.accepted`, streaming deltas, tool events, and the completion
/// snapshot without primary/secondary distinction.
fn ConsoleRuntime::launch_handle_turn(
  self : ConsoleRuntime,
  handle : SessionHandle,
  prompt : String,
  images~ : Array[@posoco.Content] = [],
) -> Result[String, String] noraise {
  if session_handle_is_busy(handle) {
    return Err("a turn is already running in this session")
  }
  let prompt = prompt.trim().to_owned()
  if prompt.is_empty() && images.is_empty() {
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
    // Shutdown may arrive before this accepted turn enters the Agent.
    // Do not admit it after the serving-lifetime session scope is released.
    if self.stopping {
      handle.observer.finish_host_turn(Err("runtime is shutting down"))
      handle.busy = false
      return
    }
    let outcome : Result[String, @posoco.AgentError] = Ok(
      @cetas_core.run_prompt(agent, prompt, sid, images~),
    ) catch {
      error => Err(error)
    }
    match outcome {
      Ok(text) => handle.observer.finish_host_turn(Ok(text))
      Err(error) => handle.observer.finish_host_turn(Err(error.to_string()))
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
  credential_commands : Bool,
  session_id : String,
  out_zoo~ : Ref[Json]? = None,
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
    match @rex.RexReporter::detect(emit_osc7501=false) {
      Some(reporter) => tail_exts.push(reporter as &@posoco.Extension)
      None => ()
    }
  }
  // Native only: the real delegation surface, with child events forwarded to
  // this session's sink. The default console never composes it.
  let mut children : NativeChildMeter? = None
  let mut peer_delegate : @cetas_core.CetasPeerDelegate? = None
  match native_subagent_sink(hub, session_id, native_ui~) {
    Some(sink) => {
      let meter : NativeChildMeter = { live: Map::from_array([]), }
      let subagents = compose_native_subagents(
        fs,
        home,
        cwd,
        group,
        ui_port,
        approval,
        manager,
        fn() { policy.mode() },
        observers=[sink, fn(event) { meter.observe(event) }],
        warn~,
      )
      tail_exts.push(subagents.extension)
      peer_delegate = Some(subagents.delegate)
      children = Some(meter)
    }
    None => ()
  }
  // M7: the native terminal host owns transport and policy; this extension
  // exposes the model-facing tools. Web keeps `native_ui=false` and therefore
  // never composes it.
  let peer_host = if native_ui {
    let host = PeerHost::new(session_id, hub)
    tail_exts.push(host as &@posoco.Extension)
    Some(host)
  } else {
    None
  }
  if credential_commands {
    tail_exts.push(
      credential_backend_extension(fs, home~, ui_port) as &@posoco.Extension,
    )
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
  match out_zoo {
    Some(cell) => cell.val = collect_zoo(session.exts, tail_exts)
    None => ()
  }
  match pi_guest {
    Some(_) =>
      hub.emit_out_of_band(session_id, "pi.guest.ready", extra=[
        ("cwd", Json::string(cwd)),
        ("home", Json::string(home)),
      ])
    None => ()
  }
  let handle : SessionHandle = {
    agent,
    events: session.events,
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
    peer_host,
    peer_delegate,
    children,
    close,
  }
  handle.observer.set_autonomous_settled_hook(fn() {
    handle.observer.emit_snapshot(
      handle.model,
      handle.effort,
      handle.cwd,
      false,
      permission_mode_name(handle.policy.mode),
    )
  })
  handle
}

///|
pub async fn ConsoleRuntime::switch_session(
  self : ConsoleRuntime,
  session_id : String,
) -> Result[String, String] noraise {
  let workspace = self.active()
  if workspace.handles.get(session_id) is Some(handle) {
    workspace.active_id = session_id
    activate_handle_events(handle)
    emit_handle_snapshot(workspace, handle)
    // Cached activation: the host retired its presentation on the switch and
    // never saw this bar's earlier renders, so re-project the current
    // registry. Bar after snapshot: entries are presentation, the snapshot
    // feeds the host's model/permission fields.
    handle.statusbar.republish()
    self.retire_idle_handles(workspace)
    return Ok(session_id)
  }
  let handle = match self.compose_handle(workspace, session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  workspace.active_id = session_id
  activate_handle_events(handle)
  emit_handle_snapshot(workspace, handle)
  // A fresh composition renders its backlog before the host's
  // `session.switched` retires the presentation; re-project so the strip
  // survives the switch instead of waiting for the next segment op.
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
  handle_retirable(
    session_handle_is_busy(handle),
    questions_open,
    questions_undelivered,
    children_live,
  )
}

///|
/// Count how many active Cetas surfaces or sinks currently occupy `(cwd, session_id)`.
/// All surfaces are symmetric peers: any surface attached to `(cwd, session_id)`
/// counts as an equal occupant, and the process-level active session counts
/// when a primary sink is attached or when no discrete surface subscriptions
/// exist yet. A session is eligible for retirement only when its occupant count
/// drops to zero.
pub fn ConsoleRuntime::session_occupant_count(
  self : ConsoleRuntime,
  cwd : String,
  session_id : String,
) -> Int32 {
  let normalized = @fs_session.normalize_cwd(cwd)
  let mut count = 0
  for _, binding in self.surfaces {
    if @fs_session.normalize_cwd(binding.cwd) == normalized &&
      binding.session_id == session_id {
      count += 1
    }
  }
  match self.workspaces.get(normalized) {
    Some(workspace) =>
      if workspace.active_id == session_id &&
        @fs_session.normalize_cwd(self.active_cwd) == normalized &&
        (self.hub.sink is Some(_) || self.surfaces.is_empty()) {
        count += 1
      }
    None => ()
  }
  count
}

///|
pub fn ConsoleRuntime::is_session_occupied(
  self : ConsoleRuntime,
  cwd : String,
  session_id : String,
) -> Bool {
  self.session_occupant_count(cwd, session_id) > 0
}

///|
/// Retire idle non-occupied handles above the retention ceiling. Retirement is
/// the same scope release `shutdown_all` performs — the parked `run_scoped`
/// owner, not a racing `shutdown` call, owns the agent's teardown — and the
/// retired session stays resumable: its journal is on disk and a later switch
/// recomposes the handle. Any session occupied by at least one Cetas surface
/// or sink and every handle with live work are always kept.
async fn ConsoleRuntime::retire_idle_handles(
  self : ConsoleRuntime,
  workspace : WorkspaceRuntime,
) -> Unit noraise {
  if self.stopping || workspace.handles.length() <= MAX_RETAINED_SESSION_HANDLES {
    return
  }
  let victims : Array[String] = []
  for id, handle in workspace.handles {
    if workspace.handles.length() - victims.length() <=
      MAX_RETAINED_SESSION_HANDLES {
      break
    }
    if id == workspace.active_id || self.is_session_occupied(workspace.cwd, id) {
      continue
    }
    if session_handle_retirable(handle) {
      victims.push(id)
    }
  }
  for id in victims {
    match workspace.handles.get(id) {
      Some(handle) => {
        release_handle_scope(handle) catch {
          _ => ()
        }
        workspace.handles.remove(id)
      }
      None => ()
    }
  }
}
