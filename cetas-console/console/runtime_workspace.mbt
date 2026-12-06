///|
pub async fn ConsoleRuntime::new_session(
  self : ConsoleRuntime,
) -> Result[String, String] noraise {
  let session_id = @cetas_core.mint_session_id()
  self.switch_session(session_id)
}

///|
/// Release every session scope of a freshly built workspace that lost the
/// shutdown race: same hand-off as `shutdown_all`, applied to a workspace
/// that was never installed.
async fn release_workspace_scopes(workspace : WorkspaceRuntime) -> Unit {
  for _, handle in workspace.handles {
    release_handle_scope(handle)
  }
}

///|
/// Locate or compose a workspace runtime for `cwd` without changing the
/// process-global `active_cwd`. Used by both `switch_workspace` and
/// surface-scoped `attach_surface`.
async fn ConsoleRuntime::ensure_workspace(
  self : ConsoleRuntime,
  cwd : String,
  permission~ : @permission.PermissionMode? = None,
) -> Result[WorkspaceRuntime, String] noraise {
  if self.stopping {
    return Err("runtime is shutting down")
  }
  let normalized = @fs_session.normalize_cwd(cwd)
  match self.workspaces.get(normalized) {
    Some(existing) => return Ok(existing)
    None => ()
  }
  let mode = permission.unwrap_or(self.startup_permission)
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
          self.credential_commands,
        ),
      ) catch {
        error => Err(error.to_string())
      }
    },
  ) catch {
    error => return Err(error.to_string())
  }
  match built {
    Err(reason) => Err(reason)
    Ok(workspace) => {
      if self.stopping {
        release_workspace_scopes(workspace) catch {
          _ => ()
        }
        return Err("runtime is shutting down")
      }
      match self.workspaces.get(normalized) {
        Some(installed) => {
          release_workspace_scopes(workspace) catch {
            _ => ()
          }
          Ok(installed)
        }
        None => {
          self.workspaces[normalized] = workspace
          self.registry = self.registry.filter(registered => {
            registered != normalized
          })
          self.sync_registry()
          Ok(workspace)
        }
      }
    }
  }
}

///|
/// Switch the active workspace, composing its platform and first session on
/// first touch. Composition failures (bad cwd, broken recipe) surface as 409.
pub async fn ConsoleRuntime::switch_workspace(
  self : ConsoleRuntime,
  cwd : String,
) -> Result[String, String] noraise {
  if self.stopping {
    return Err("runtime is shutting down")
  }
  let normalized = @fs_session.normalize_cwd(cwd)
  match self.ensure_workspace(normalized) {
    Err(reason) => Err(reason)
    Ok(_) => {
      self.active_cwd = normalized
      activate_handle_events(self.active().active())
      self.emit_active_snapshot()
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
              self.credential_commands,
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
  let handle = match workspace.handles.get(session_id) {
    Some(handle) => handle
    None =>
      match self.compose_handle(workspace, session_id) {
        Ok(handle) => handle
        Err(reason) => return Err(reason)
      }
  }
  workspace.active_id = session_id
  self.workspaces[normalized] = workspace
  self.registry = self.registry.filter(registered => registered != normalized)
  self.sync_registry()
  self.active_cwd = normalized
  activate_handle_events(handle)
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
  if workspace.handles.get(session_id) is Some(_) {
    return Ok(session_id)
  }
  match self.compose_handle(workspace, session_id) {
    Ok(_) => {
      activate_handle_events(workspace.active())
      Ok(session_id)
    }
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
///|
/// Synchronize a session handle's cached model/effort fields from its authoritative
/// `ModelManagerFace`, persist the selection to `~/.cetas/settings.json`, emit
/// a snapshot for the target handle, and republish the statusbar segments.
async fn ConsoleRuntime::sync_handle_model_selection(
  self : ConsoleRuntime,
  handle : SessionHandle,
) -> Unit noraise {
  handle.model = handle.manager.manager_active_model_id()
  handle.effort = handle.manager.manager_active_effort().unwrap_or("default")
  self.persist_model_selection(handle)
  let workspace = match self.workspaces.get(handle.cwd) {
    Some(ws) => ws
    None => self.active()
  }
  emit_handle_snapshot(workspace, handle)
  handle.manager.manager_publish_status(handle.manager_events)
}

pub async fn ConsoleRuntime::switch_model(
  self : ConsoleRuntime,
  slot_id : String,
  session_id : String?,
) -> Result[Unit, String] noraise {
  let handle = match self.resolve_handle(session_id) {
    Ok(handle) => handle
    Err(message) => return Err(message)
  }
  if session_handle_is_busy(handle) {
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
  self.sync_handle_model_selection(handle)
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
  if session_handle_is_busy(handle) {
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
  self.sync_handle_model_selection(handle)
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
      if session_handle_is_busy(handle) {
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
        cache=Some(self.catalog_cache),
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
        // first-user line, streamed and cached against `(path, size, mtime)`.
        let path = match workspace.catalog.transcript_path(id) {
          Ok(path) => path
          Err(_) => continue
        }
        let title = match
          native_replay_title_cached(self.catalog_cache, id, path) {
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
  credential_commands : Bool,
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
  let first_session_id = @cetas_core.mint_session_id()
  let zoo_cell : Ref[Json] = { val: Json::array([]), }
  let handle = compose_session_agent(
    fs,
    home,
    cwd,
    group,
    lifetime_group,
    platform,
    backend,
    hub,
    ui_registry,
    permission_mode,
    label,
    protocol,
    native_ui,
    native_pi_enabled,
    herdr_presence,
    credential_commands,
    first_session_id,
    out_zoo=Some(zoo_cell),
  )
  let zoo = zoo_cell.val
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
    config.credential_commands,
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
    credential_commands: config.credential_commands,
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
    catalog_cache: NativeSessionCatalogCache::new(),
    stopping: false,
    composing_handles: 0,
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
