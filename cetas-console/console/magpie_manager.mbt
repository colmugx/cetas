///|
/// magpie_manager.mbt — console-specific Magpie runtime workflows.
///
/// The shared model-manager face (`ModelManagerFace`, `MagpieBinding`,
/// `MagpieHostSettings`, origin validation, and status/catalog projections)
/// lives in `cetas-core/lib/magpie_manager.mbt`.
pub using @cetas_core {
  type MagpieBinding,
  type ModelManagerFace,
  type MagpieHostSettings,
  MAGPIE_PROVIDER_ID,
  MAGPIE_PICKER_PROVIDER,
  manager_choice_id,
  publish_manager_status,
  magpie_setup_entry_json,
}

///|
async fn read_magpie_host_settings(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  cred_store~ : &@oauth.ProviderCredentialStore,
  warn~ : async (String) -> Unit noraise,
) -> MagpieHostSettings? raise @posoco.CompositionError {
  @cetas_core.read_magpie_host_settings(
    fs,
    home~,
    cred_store~,
    manifest_id="cetas-console.magpie",
    warn~,
  )
}

///|
fn bind_magpie_manager(
  settings : MagpieHostSettings,
  transport~ : &@magpie.MagpieTransport? = None,
) -> MagpieBinding raise @posoco.CompositionError {
  @cetas_core.bind_magpie_manager(
    settings,
    transport~,
    manifest_id="cetas-console.magpie",
  )
}

///|
fn validate_magpie_origin(
  url : String,
) -> String raise @posoco.CompositionError {
  @cetas_core.validate_magpie_origin(url, manifest_id="cetas-console.magpie")
}

///|
pub fn merge_magpie_address(
  settings : Json,
  origin~ : String,
) -> Json raise @posoco.CompositionError {
  @cetas_core.merge_magpie_address(
    settings,
    origin~,
    manifest_id="cetas-console.magpie",
  )
}

///|
async fn write_magpie_address(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  origin~ : String,
) -> Unit raise @posoco.CompositionError {
  @cetas_core.write_magpie_address(
    fs,
    home~,
    origin~,
    manifest_id="cetas-console.magpie",
  )
}

///|
async fn test_magpie_connection(
  origin~ : String,
  key~ : String,
) -> Unit raise @posoco.CompositionError {
  @cetas_core.test_magpie_connection(
    origin~,
    key~,
    manifest_id="cetas-console.magpie",
  )
}

///|
/// Resolve the console session's Magpie binding from `~/.cetas/settings.json`.
/// `Some(binding)` when `model_manager` is `"magpie"`; `None` composes the
/// providers router. Call before `build_cetas_session` so the foreign manager
/// can take the router's product position.
async fn resolve_console_magpie_binding(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  warn~ : async (String) -> Unit noraise,
) -> MagpieBinding? raise @posoco.CompositionError {
  match
    read_magpie_host_settings(
      fs,
      home~,
      cred_store=credential_store(fs, home) catch { _ => return None },
      warn~,
    ) {
    Some(settings) => Some(bind_magpie_manager(settings))
    None => None
  }
}

///|
/// Retire every live handle and recompose the active session. Both manager
/// switches (settings rewritten) and gateway reconfiguration under a live
/// Magpie manager share this; callers own rollback.
async fn ConsoleRuntime::recompose_all_handles(
  self : ConsoleRuntime,
) -> Result[Json, String] noraise {
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      release_handle_scope(handle) catch {
        _ => ()
      }
    }
    workspace.handles.clear()
    match self.rebuild_workspace_platform(workspace) {
      Ok(_) => ()
      Err(message) => return Err(message)
    }
  }
  let workspace = self.active()
  match self.compose_handle(workspace, workspace.active_id) {
    Ok(handle) => {
      self.emit_active_snapshot()
      handle.manager.manager_publish_status(handle.manager_events)
      self.republish_status()
      Ok(self.runtime_json())
    }
    Err(message) => Err(message)
  }
}

///|
async fn ConsoleRuntime::restore_settings_snapshot(
  self : ConsoleRuntime,
  path : String,
  snapshot : String?,
) -> Unit noraise {
  match snapshot {
    Some(text) => self.fs.write_file_atomic(path, text) catch { _ => () }
    None => ignore(self.fs.remove(path) catch { _ => () })
  }
}

///|
/// Verify and persist a Magpie gateway configuration. The origin is
/// validated before any authenticated request, the connection is probed with
/// a throwaway manager before anything is written, and a failed persistence
/// step restores the previous settings text. A live Magpie manager
/// recomposes so the new origin takes effect without a restart.
pub async fn ConsoleRuntime::configure_magpie(
  self : ConsoleRuntime,
  url~ : String,
  key~ : String,
) -> Result[Json, String] noraise {
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      if session_handle_is_busy(handle) {
        return Err("gateway setup requires an idle session")
      }
    }
  }
  let origin = validate_magpie_origin(url) catch {
    error => return Err(error.to_string())
  }
  let settings_path = self.home + "/.cetas/settings.json"
  let snapshot : String? = match
    @workspace.read_file_result(self.fs, settings_path) {
    Content(text) => Some(text)
    _ => None
  }
  test_magpie_connection(origin~, key~) catch {
    _ => return Err("gateway connection or authentication failed")
  }
  write_magpie_address(self.fs, home=self.home, origin~) catch {
    _ => return Err("gateway address could not be persisted")
  }
  if key != "" {
    let store = credential_store(self.fs, self.home) catch {
      _ => {
        self.restore_settings_snapshot(settings_path, snapshot)
        return Err("gateway credential storage is unavailable")
      }
    }
    store.write(
      MAGPIE_PROVIDER_ID,
      @oauth.ProviderCredential::ApiKey(
        @oauth.ApiKeyCredential::ApiKeyCredential(secret=key),
      ),
    ) catch {
      _ => {
        self.restore_settings_snapshot(settings_path, snapshot)
        return Err("gateway credential could not be saved")
      }
    }
  }
  let current = match @workspace.read_file_result(self.fs, settings_path) {
    Content(text) => {
      let json = @json.parse(text) catch {
        _ => Json::object(Map::from_array([]))
      }
      @cetas_core.parse_model_manager_choice(json) catch {
        _ => "providers"
      }
    }
    _ => "providers"
  }
  if current == "magpie" {
    match self.recompose_all_handles() {
      Ok(_) => ()
      Err(message) => {
        self.restore_settings_snapshot(settings_path, snapshot)
        match self.recompose_all_handles() {
          Ok(_) =>
            return Err(
              "gateway configured but the recompose failed: \{message}; the previous gateway was restored",
            )
          Err(recovery) =>
            return Err(
              "gateway configured but the recompose failed: \{message}; recovery failed: \{recovery}",
            )
        }
      }
    }
  }
  Ok(
    Json::object(
      Map::from_array([
        ("status", Json::string("configured")),
        ("origin", Json::string(origin)),
      ]),
    ),
  )
}

///|
/// The interactive `/login magpie` flow.
pub async fn ConsoleRuntime::login_magpie(self : ConsoleRuntime) -> Json {
  for _, workspace in self.workspaces {
    for _, handle in workspace.handles {
      if session_handle_is_busy(handle) {
        return Json::object(
          Map::from_array([
            ("type", Json::string("failure")),
            (
              "reason",
              Json::string("gateway setup requires an idle application"),
            ),
          ]),
        )
      }
    }
  }
  let session_id = self.active_session_id()
  let outcome : Result[String, String] = try {
    let ui : &@posoco.UiPort = HubUiPort::new_secret(
      self.hub,
      self.ui_registry,
      session_id,
      native_ui=self.native_ui,
    )
    let mode = ui.request(
      @posoco.UiRequest::Select(
        prompt="Magpie Gateway",
        options=[
          "Local Gateway — http://127.0.0.1:3425", "Remote Gateway — HTTPS with Gateway Key",
        ],
        default=None,
      ),
    )
    let pair : (String, String) = match mode {
      @posoco.UiResponse::Selected(index) =>
        if index == 0 {
          ("http://127.0.0.1:3425", "")
        } else {
          let url = match
            ui.request(
              @posoco.UiRequest::Input(
                prompt="Gateway HTTPS origin",
                default=None,
              ),
            ) {
            @posoco.UiResponse::Text(value) => value
            _ => return failure_json_magpie()
          }
          let key = match
            ui.request(
              @posoco.UiRequest::Input(
                prompt="Gateway Key (input hidden)",
                default=None,
              ),
            ) {
            @posoco.UiResponse::Text(value) => value
            _ => return failure_json_magpie()
          }
          (url, key)
        }
      _ => return failure_json_magpie()
    }
    let configured = self.configure_magpie(url=pair.0, key=pair.1)
    match configured {
      Ok(state) => {
        let origin = match state {
          Json::Object(fields) =>
            match fields.get("origin") {
              Some(Json::String(value)) => value
              _ => ""
            }
          _ => ""
        }
        Ok(origin)
      }
      Err(message) => Err(message)
    }
  } catch {
    _ => Err("gateway setup was cancelled or failed")
  } noraise {
    value => value
  }
  match outcome {
    Ok(origin) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("success")),
          (
            "feedback",
            Json::string("Magpie Gateway verified and configured: " + origin),
          ),
        ]),
      )
    Err(_) => failure_json_magpie()
  }
}

///|
fn failure_json_magpie() -> Json {
  Json::object(
    Map::from_array([
      ("type", Json::string("failure")),
      (
        "reason",
        Json::string("gateway setup cancelled, unavailable or invalid"),
      ),
    ]),
  )
}
