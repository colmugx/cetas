///|
/// Shared Magpie model-manager integration boundary used by cetas-console and
/// cetas-js.

///|
/// Provider id used for the Magpie gateway credential inside the shared
/// credential store (`~/.cetas/credentials/magpie.json` or Keychain).
pub const MAGPIE_PROVIDER_ID : String = "magpie"

///|
/// Fixed provider group label for Magpie entries in the model picker.
pub const MAGPIE_PICKER_PROVIDER : String = "magpie"

///|
/// Everything a host needs to run a Magpie-managed session and to compose
/// subagents bound to the same gateway endpoint material.
pub(all) struct MagpieBinding {
  runtime : @magpie.MagpieRuntime
  config : @magpie.MagpieConfig
  transport : &@magpie.MagpieTransport
}

///|
/// One composed Agent owns exactly one model manager. Providers keeps the
/// ext-llm router; Magpie binds the Magpie runtime.
pub(all) enum ModelManagerFace {
  Providers(@llm.RouterModelPort)
  Magpie(MagpieBinding)
}

///|
/// Parsed `model_manager` / `magpie` sections plus the persisted global
/// `model` / `reasoning_effort` keys. `None` means the providers manager.
pub(all) struct MagpieHostSettings {
  base_url : String?
  enabled : Bool
  gateway_key : String?
  model : String?
  effort : String?
}

///|
/// Parse the Magpie activation inputs from `~/.cetas/settings.json` and the
/// shared credential store. Returns `Ok(None)` when `model_manager` is absent
/// or `"providers"`. Any malformed field raises `CompositionError`.
pub async fn read_magpie_host_settings(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  cred_store~ : &@oauth.ProviderCredentialStore,
  manifest_id~ : String = "cetas.magpie",
  warn~ : async (String) -> Unit noraise,
) -> MagpieHostSettings? raise @posoco.CompositionError {
  let text = match
    @workspace.read_file_result(fs, home + "/.cetas/settings.json") {
    Missing => return None
    Failed(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail=".cetas/settings.json read failed: " + message,
      )
    Content(text) => text
  }
  let json = @json.parse(text) catch {
    _ =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail=".cetas/settings.json is not valid JSON",
      )
  }
  guard json is Json::Object(fields) else {
    raise @posoco.CompositionError::ManifestSchemaError(
      manifest_id~,
      detail=".cetas/settings.json must contain a JSON object",
    )
  }
  let choice = parse_model_manager_choice(json)
  if choice != "magpie" {
    return None
  }
  let mut base_url : String? = None
  // Choosing Magpie as the manager enables it; `magpie.enabled: false` is the
  // explicit kill switch, never the absence of the key.
  let mut enabled = true
  match fields.get("magpie") {
    Some(Json::Object(magpie)) => {
      match magpie.get("base_url") {
        Some(Json::String(value)) => base_url = Some(value)
        Some(Json::Null) | None => ()
        Some(_) =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id~,
            detail="settings.magpie.base_url must be a string",
          )
      }
      match magpie.get("enabled") {
        Some(Json::True) => enabled = true
        Some(Json::False) => enabled = false
        Some(Json::Null) | None => ()
        Some(_) =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id~,
            detail="settings.magpie.enabled must be a boolean",
          )
      }
      if magpie.get("gateway_key") is Some(_) {
        warn(
          "settings.json magpie.gateway_key is ignored; store the gateway credential with the shared credential store (provider id '" +
          MAGPIE_PROVIDER_ID +
          "') instead of editable configuration.",
        )
      }
    }
    Some(Json::Null) | None => ()
    Some(_) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="settings.magpie must be an object",
      )
  }
  let model : String? = match fields.get("model") {
    Some(Json::String(value)) => {
      let trimmed = value.trim().to_owned()
      if trimmed == "" {
        None
      } else {
        Some(trimmed)
      }
    }
    Some(Json::Null) | None => None
    Some(_) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="settings.model must be a string",
      )
  }
  let effort : String? = match fields.get("reasoning_effort") {
    Some(Json::String(value)) => {
      let trimmed = value.trim().to_owned()
      if trimmed == "" {
        None
      } else {
        Some(trimmed)
      }
    }
    Some(Json::Null) | None => None
    Some(_) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="settings.reasoning_effort must be a string",
      )
  }
  let gateway_key : String? = match
    (cred_store.read(MAGPIE_PROVIDER_ID) catch { _ => None }) {
    Some(ApiKey({ secret, .. })) => {
      let trimmed = secret.trim().to_owned()
      if trimmed == "" {
        None
      } else {
        Some(trimmed)
      }
    }
    _ => None
  }
  Some({ base_url, enabled, gateway_key, model, effort, })
}

///|
/// Activate a Magpie runtime from the parsed host settings.
pub fn bind_magpie_manager(
  settings : MagpieHostSettings,
  transport~ : &@magpie.MagpieTransport? = None,
  manifest_id~ : String = "cetas.magpie",
) -> MagpieBinding raise @posoco.CompositionError {
  let pairs : Array[(String, Json)] = [
    ("enabled", Json::boolean(settings.enabled)),
  ]
  match settings.base_url {
    Some(url) => pairs.push(("base_url", Json::string(url)))
    None => ()
  }
  match settings.gateway_key {
    Some(key) => pairs.push(("gateway_key", Json::string(key)))
    None => ()
  }
  match settings.model {
    Some(model) => pairs.push(("model", Json::string(model)))
    None => ()
  }
  match settings.effort {
    Some(effort) => pairs.push(("effort", Json::string(effort)))
    None => ()
  }
  let transport : &@magpie.MagpieTransport = match transport {
    Some(transport) => transport
    None => @magpie.magpie_http_transport()
  }
  let runtime = @magpie.MagpieRuntime::activate(
    settings=Some(Json::object(Map::from_array(pairs))),
    transport~,
  )
  let config_error = fn(message : String) -> @posoco.CompositionError {
    @posoco.CompositionError::ManifestSchemaError(manifest_id~, detail=message)
  }
  let config = match settings.base_url {
    Some(base_url) =>
      @magpie.MagpieConfig::MagpieConfig(
        base_url~,
        credential=settings.gateway_key,
        enabled=settings.enabled,
        selected_model=settings.model,
        selected_effort=settings.effort,
      ) catch {
        error =>
          raise config_error("magpie config rejected: " + error.to_string())
      }
    None =>
      @magpie.MagpieConfig::MagpieConfig(
        credential=settings.gateway_key,
        enabled=settings.enabled,
        selected_model=settings.model,
        selected_effort=settings.effort,
      ) catch {
        error =>
          raise config_error("magpie config rejected: " + error.to_string())
      }
  }
  { runtime, config, transport, }
}

///|
pub fn ModelManagerFace::manager_extension(
  self : ModelManagerFace,
) -> &@posoco.Extension {
  match self {
    Providers(router) => router as &@posoco.Extension
    Magpie(binding) => binding.runtime as &@posoco.Extension
  }
}

///|
pub fn ModelManagerFace::manager_port(
  self : ModelManagerFace,
) -> &@posoco.ModelPort {
  match self {
    Providers(router) => router as &@posoco.ModelPort
    Magpie(binding) =>
      @llm.transient_retry_port(
        inner=binding.runtime.model_port() as &@posoco.ModelPort,
        policy=@llm.TransientRetryPolicy::default(),
      )
  }
}

///|
pub fn ModelManagerFace::manager_control(
  self : ModelManagerFace,
) -> &@modelmgmt.ModelManagerControl {
  match self {
    Providers(router) => router as &@modelmgmt.ModelManagerControl
    Magpie(binding) =>
      binding.runtime.manager() as &@modelmgmt.ModelManagerControl
  }
}

///|
pub fn manager_choice_id(manager : ModelManagerFace) -> String {
  match manager {
    Providers(_) => "providers"
    Magpie(_) => "magpie"
  }
}

///|
pub fn ModelManagerFace::manager_status_json(self : ModelManagerFace) -> Json {
  match self {
    Providers(router) => router.status_json()
    Magpie(binding) => {
      let selection = binding.runtime.manager().active_selection()
      Json::object({
        "provider": Json::string(MAGPIE_PICKER_PROVIDER),
        "model": Json::string(selection.model_id),
        "effort": match selection.effort {
          Some(effort) => Json::string(effort)
          None => Json::null()
        },
        "context_window": Json::null(),
        "quota": Json::empty_object(),
      })
    }
  }
}

///|
pub fn ModelManagerFace::manager_active_model_id(
  self : ModelManagerFace,
) -> String {
  self.manager_control().active_selection().model_id
}

///|
pub fn ModelManagerFace::manager_active_effort(
  self : ModelManagerFace,
) -> String? {
  self.manager_control().active_selection().effort
}

///|
pub fn ModelManagerFace::manager_accepts_legacy_selection(
  self : ModelManagerFace,
) -> Bool {
  match self {
    Providers(_) => true
    Magpie(_) => false
  }
}

///|
pub fn ModelManagerFace::manager_publish_status(
  self : ModelManagerFace,
  events : @posoco.Events?,
) -> Unit {
  let control = self.manager_control()
  let selection = control.active_selection()
  let label = match self {
    Providers(_) => "Posoco"
    Magpie(_) => "Magpie"
  }
  publish_manager_status(events, segment="manager", priority=21, value=label)
  match self {
    Providers(router) =>
      publish_manager_status(
        events,
        segment="model_slot",
        priority=19,
        value=router.active_slot_id(),
      )
    Magpie(_) => {
      let effort = match selection.effort {
        Some(value) => value
        None => {
          let mut selected = "default"
          for info in control.list_models() {
            if info.model_id == selection.model_id {
              selected = info.default_effort.unwrap_or("default")
              break
            }
          }
          selected
        }
      }
      publish_manager_status(
        events,
        segment="model",
        priority=20,
        value=selection.model_id + ":" + effort,
      )
    }
  }
}

///|
pub fn publish_manager_status(
  events : @posoco.Events?,
  segment~ : String,
  priority~ : Int32,
  value~ : String,
) -> Unit {
  match events {
    Some(events) =>
      ignore(
        events.publish(
          @kit_events.StatusChanged(
            @kit_events.Register(
              segment~,
              label=None,
              priority~,
              value=Some(value),
              color=None,
            ),
          ),
        ),
      )
    None => ()
  }
}

///|
pub fn ModelManagerFace::manager_select(
  self : ModelManagerFace,
  model? : String,
  effort? : String,
) -> Unit raise @posoco.CommandError {
  match self {
    Providers(router) => {
      match model {
        Some(slot) =>
          router.switch_slot(slot) catch {
            error =>
              raise @posoco.CommandError::InvalidArgs(reason=error.to_string())
          }
        None => ()
      }
      match effort {
        Some(value) =>
          router.select_effort(model.unwrap_or(router.active_slot_id()), value) catch {
            error =>
              raise @posoco.CommandError::InvalidArgs(reason=error.to_string())
          }
        None => ()
      }
    }
    Magpie(binding) => {
      let manager = binding.runtime.manager()
      match model {
        Some(model_id) =>
          manager.select_model(model_id) catch {
            error =>
              raise @posoco.CommandError::InvalidArgs(reason=error.to_string())
          }
        None => ()
      }
      match effort {
        Some(value) =>
          manager.select_effort(value) catch {
            error =>
              raise @posoco.CommandError::InvalidArgs(reason=error.to_string())
          }
        None => ()
      }
    }
  }
}

///|
pub fn ModelManagerFace::manager_supports_images(
  self : ModelManagerFace,
) -> Bool {
  match self {
    Providers(router) => {
      let active_id = router.active_slot_id()
      for slot in router.list_slots() {
        if slot.id == active_id {
          return slot.capabilities.contains("image_in")
        }
      }
      false
    }
    Magpie(binding) => {
      let selection = binding.runtime.manager().active_selection()
      match binding.runtime.manager().catalog_entry(selection.model_id) {
        Some(entry) =>
          entry.meta.modalities_input is Some(inputs) &&
          inputs.contains("image")
        None => false
      }
    }
  }
}

///|
pub fn ModelManagerFace::manager_catalog_slots_json(
  self : ModelManagerFace,
) -> Array[Json] {
  match self {
    Providers(_) => []
    Magpie(binding) => {
      let manager = binding.runtime.manager()
      let control = manager as &@modelmgmt.ModelManagerControl
      let selection = control.active_selection()
      control
      .list_models()
      .map(fn(model : @modelmgmt.ManagerModelInfo) {
        let efforts : Array[Json] = model.efforts.map(fn(effort) {
          Json::string(effort)
        })
        Json::object(
          Map::from_array([
            ("id", Json::string(model.model_id)),
            ("label", Json::string(model.label)),
            ("provider", Json::string(MAGPIE_PICKER_PROVIDER)),
            ("model", Json::string(model.model_id)),
            ("active", Json::boolean(model.model_id == selection.model_id)),
            ("efforts", Json::array(efforts)),
            (
              "default_effort",
              match model.default_effort {
                Some(effort) => Json::string(effort)
                None => Json::null()
              },
            ),
            (
              "group",
              match manager.catalog_entry(model.model_id) {
                Some(entry) =>
                  if entry.meta.is_routing_group {
                    Json::string("Routing Groups")
                  } else {
                    Json::string(@devkit.sanitize_label(entry.meta.provider_id))
                  }
                None => Json::null()
              },
            ),
            (
              "context_window",
              match model.context_window {
                Some(window) => Json::number(window.to_double())
                None => Json::null()
              },
            ),
            ("context_window_source", Json::string("catalog")),
            ("context_window_stale", Json::boolean(false)),
          ]),
        )
      })
    }
  }
}

///|
pub fn ModelManagerFace::manager_catalog_entries_json(
  self : ModelManagerFace,
) -> Array[Json] {
  match self {
    Providers(_) => []
    Magpie(binding) => {
      let manager = binding.runtime.manager()
      let control = manager as &@modelmgmt.ModelManagerControl
      let selection = control.active_selection()
      control
      .list_models()
      .map(fn(model : @modelmgmt.ManagerModelInfo) {
        let capabilities : Array[Json] = model.capabilities.map(fn(capability) {
          Json::string(capability)
        })
        let efforts : Array[Json] = model.efforts.map(fn(effort) {
          Json::string(effort)
        })
        Json::object({
          "id": Json::string(model.model_id),
          "label": Json::string(model.label),
          "provider": Json::string(MAGPIE_PICKER_PROVIDER),
          "model": Json::string(model.model_id),
          "active": Json::boolean(model.model_id == selection.model_id),
          "active_effort": match selection.effort {
            Some(effort) => Json::string(effort)
            None => Json::null()
          },
          "thinking_efforts": Json::array(efforts),
          "context_window": match model.context_window {
            Some(window) => Json::number(window.to_double())
            None => Json::null()
          },
          "capabilities": Json::array(capabilities),
          "default_effort": match model.default_effort {
            Some(effort) => Json::string(effort)
            None => Json::null()
          },
          "group": match manager.catalog_entry(model.model_id) {
            Some(entry) =>
              if entry.meta.is_routing_group {
                Json::string("Routing Groups")
              } else {
                Json::string(@devkit.sanitize_label(entry.meta.provider_id))
              }
            None => Json::null()
          },
          "pending": Json::boolean(selection.pending),
        })
      })
    }
  }
}

///|
pub fn ModelManagerFace::manager_ticket_model_catalog_json(
  self : ModelManagerFace,
) -> Json {
  match self {
    Providers(router) =>
      Json::object({
        "selectable": Json::boolean(true),
        "kind": Json::string("ext_llm"),
        "models": Json::array(router.picker_catalog_json()),
      })
    Magpie(_) =>
      Json::object({
        "selectable": Json::boolean(false),
        "kind": Json::string("magpie"),
        "models": Json::array([]),
      })
  }
}

///|
pub fn ModelManagerFace::manager_pending_note(
  self : ModelManagerFace,
) -> String {
  match self {
    Providers(_) => ""
    Magpie(binding) => {
      let selection = binding.runtime.manager().active_selection()
      if selection.pending {
        " (selection '\{selection.model_id}' is pending: not in the catalog yet; requests will fail until a refresh provides it)"
      } else {
        ""
      }
    }
  }
}

///|
pub fn magpie_setup_entry_json(binding : MagpieBinding) -> Json {
  let selection = binding.runtime.manager().active_selection()
  Json::object({
    "id": Json::string(MAGPIE_PROVIDER_ID),
    "label": Json::string("Magpie"),
    "provider": Json::string(MAGPIE_PICKER_PROVIDER),
    "model": Json::string(selection.model_id),
    "kind": Json::string("chat"),
    "active": Json::boolean(true),
    "efforts": Json::array([]),
    "oauth": Json::boolean(false),
  })
}

///|
pub fn ModelManagerFace::manager_subagent_extension(
  self : ModelManagerFace,
  spec_slot~ : String,
  spec_effort~ : String?,
  child_manifest_id~ : String = "cetas.magpie_child_model",
) -> &@posoco.Extension raise @subagent.ComposerError {
  match self {
    Providers(router) => {
      let child = @llm.RouterModelPort(
        slots=router.list_slots(),
        model_metadata=router.model_metadata,
        default_slot_id=spec_slot,
      ) catch {
        error =>
          raise @subagent.ComposerError::Failed(
            "child model selection failed: " + error.to_string(),
          )
      }
      match spec_effort {
        Some(effort) =>
          child.select_effort(spec_slot, effort) catch {
            error =>
              raise @subagent.ComposerError::Failed(
                "child effort selection failed: " + error.to_string(),
              )
          }
        None => ()
      }
      child as &@posoco.Extension
    }
    Magpie(binding) => {
      let child_config = @magpie.MagpieConfig::MagpieConfig(
        base_url=binding.config.base_url,
        credential=binding.config.credential,
        connect_timeout_ms=binding.config.connect_timeout_ms,
        enabled=binding.config.enabled,
        selected_model=Some(spec_slot),
        selected_effort=spec_effort,
      ) catch {
        error =>
          raise @subagent.ComposerError::Failed(
            "child configuration invalid: " + error.to_string(),
          )
      }
      let manager = @magpie.MagpieManager::MagpieManager(
        config=child_config,
        transport=binding.transport,
      )
      let port = @magpie.MagpieModelPort::MagpieModelPort(
        manager~,
        transport=binding.transport,
        report_sink=fn(_report) { () },
      )
      ({ manager, port, manifest_id: child_manifest_id, } : MagpieChildModel)
      as &@posoco.Extension
    }
  }
}

///|
priv struct MagpieChildModel {
  manager : @magpie.MagpieManager
  port : @magpie.MagpieModelPort
  manifest_id : String
}

///|
impl @posoco.Extension for MagpieChildModel with fn extension_id(
  self : MagpieChildModel,
) -> String {
  self.manifest_id
}

///|
impl @posoco.Extension for MagpieChildModel with fn manifest(
  self : MagpieChildModel,
) -> @posoco.ExtensionManifest {
  @posoco.ExtensionManifest(id=self.manifest_id, models=[self.port], lifecycle=[
    self,
  ])
}

///|
impl @posoco.Lifecycle for MagpieChildModel with fn on_start(
  self : MagpieChildModel,
) -> Unit {
  try {
    let _ = self.manager.refresh()
  } catch {
    _ => ()
  }
}

///|
impl @posoco.Lifecycle for MagpieChildModel with fn on_shutdown(
  _self : MagpieChildModel,
) -> Unit {
  ()
}

///|
pub async fn ModelManagerFace::manager_intercept_model_command(
  self : ModelManagerFace,
  agent : @posoco.Agent,
  id : String,
  args : Json,
) -> @port.CommandOutcome? raise @posoco.CommandError {
  match self {
    Providers(_) => None
    Magpie(binding) => {
      if id != "model" && id != "effort" {
        return None
      }
      let control = binding.runtime.manager() as &@modelmgmt.ModelManagerControl
      if control.list_models().is_empty() {
        try {
          let _ = binding.runtime.manager().refresh()
        } catch {
          _ =>
            return Some(
              @port.CommandOutcome::Failure(reason="Model catalog unavailable"),
            )
        }
      }
      let args = match args {
        Json::Object(fields) => {
          let forwarded = fields.copy()
          match fields.get("slot") {
            Some(Json::String("quick-pick")) => ignore(forwarded.remove("slot"))
            Some(value) => {
              forwarded["model"] = value
              ignore(forwarded.remove("slot"))
            }
            None => ()
          }
          Json::object(forwarded)
        }
        other => other
      }
      for port in agent.commands() {
        if port.commands().iter().any(fn(def) { def.id == "magpie_model" }) {
          let outcome = port.invoke("magpie_model", args)
          return Some(
            match outcome {
              Success(feedback~, structured~, ui_hint~) => {
                structured |> ignore
                @port.CommandOutcome::Success(
                  feedback=feedback + self.manager_pending_note(),
                  structured=Some(
                    Json::array(self.manager_catalog_entries_json()),
                  ),
                  ui_hint~,
                )
              }
              other => other
            },
          )
        }
      }
      Some(@port.CommandOutcome::Failure(reason="model command unavailable"))
    }
  }
}

///|
fn magpie_origin_error(manifest_id : String) -> @posoco.CompositionError {
  @posoco.CompositionError::ManifestSchemaError(
    manifest_id~,
    detail="gateway must be an HTTPS origin or loopback HTTP origin",
  )
}

///|
fn slice_chars(chars : Array[Char], start : Int32, end : Int32) -> String {
  let b = StringBuilder()
  for index in start..<end {
    b.write_char(chars[index])
  }
  b.to_string()
}

///|
fn slice_str(text : String, start : Int32, end : Int32) -> String {
  let chars : Array[Char] = []
  for ch in text {
    chars.push(ch)
  }
  slice_chars(chars, start, end)
}

///|
/// Validate a Magpie gateway origin and return its normalized origin.
pub fn validate_magpie_origin(
  url : String,
  manifest_id~ : String = "cetas.magpie",
) -> String raise @posoco.CompositionError {
  let chars : Array[Char] = []
  for ch in url {
    chars.push(ch)
  }
  let mut scheme_end = -1
  for i, ch in url {
    if ch == ':' {
      scheme_end = i
      break
    }
  }
  if scheme_end <= 0 ||
    scheme_end + 3 > chars.length() ||
    chars[scheme_end + 1] != '/' ||
    chars[scheme_end + 2] != '/' {
    raise magpie_origin_error(manifest_id)
  }
  let scheme = slice_chars(chars, 0, scheme_end)
  if scheme != "https" && scheme != "http" {
    raise magpie_origin_error(manifest_id)
  }
  let mut authority_end = chars.length()
  let authority_start = scheme_end + 3
  let total = chars.length()
  for i in authority_start..<total {
    let ch = chars[i]
    if ch == '@' || ch == '?' || ch == '#' {
      raise magpie_origin_error(manifest_id)
    }
    if ch == '/' {
      authority_end = i
      break
    }
  }
  if authority_end < chars.length() && authority_end + 1 != chars.length() {
    raise magpie_origin_error(manifest_id)
  }
  let authority = slice_chars(chars, scheme_end + 3, authority_end)
  if authority == "" {
    raise magpie_origin_error(manifest_id)
  }
  let mut host = authority
  let mut port = ""
  if authority.has_prefix("[") {
    let mut closing = -1
    for i, ch in authority {
      if ch == ']' {
        closing = i
        break
      }
    }
    if closing < 0 {
      raise magpie_origin_error(manifest_id)
    }
    host = slice_str(authority, 0, closing + 1)
    port = slice_str(authority, closing + 1, authority.length())
    if port == "" {
      ()
    } else if port.has_prefix(":") {
      port = slice_str(port, 1, port.length())
    } else {
      raise magpie_origin_error(manifest_id)
    }
  } else {
    let mut colon = -1
    for i, ch in authority {
      if ch == ':' {
        colon = i
      }
    }
    if colon >= 0 {
      host = slice_str(authority, 0, colon)
      port = slice_str(authority, colon + 1, authority.length())
    }
  }
  if host == "" {
    raise magpie_origin_error(manifest_id)
  }
  for ch in port {
    if ch < '0' || ch > '9' {
      raise magpie_origin_error(manifest_id)
    }
  }
  let lowered = StringBuilder()
  for ch in host {
    if ch >= 'A' && ch <= 'Z' {
      lowered.write_char((ch.to_int() + 32).unsafe_to_char())
    } else {
      lowered.write_char(ch)
    }
  }
  let host_key = lowered.to_string()
  let loopback = host_key == "127.0.0.1" ||
    host_key == "localhost" ||
    host_key == "[::1]" ||
    host_key == "::1"
  if scheme == "http" && !loopback {
    raise magpie_origin_error(manifest_id)
  }
  let default_port = if scheme == "http" { "80" } else { "443" }
  if port == default_port || port == "" {
    scheme + "://" + host_key
  } else {
    scheme + "://" + host_key + ":" + port
  }
}

///|
pub fn merge_magpie_address(
  settings : Json,
  origin~ : String,
  manifest_id~ : String = "cetas.magpie",
) -> Json raise @posoco.CompositionError {
  let fields = match settings {
    Json::Object(fields) => fields
    _ =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="settings.json must be an object",
      )
  }
  let magpie : Map[String, Json] = match fields.get("magpie") {
    Some(Json::Object(inner)) => inner
    _ => Map::from_array([])
  }
  magpie["base_url"] = Json::string(origin)
  magpie["enabled"] = Json::boolean(true)
  fields["magpie"] = Json::object(magpie)
  Json::object(fields)
}

///|
pub async fn write_magpie_address(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  origin~ : String,
  manifest_id~ : String = "cetas.magpie",
) -> Unit raise @posoco.CompositionError {
  let path = home + "/.cetas/settings.json"
  let current = match @workspace.read_file_result(fs, path) {
    Missing => Json::object(Map::from_array([]))
    Failed(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail=".cetas/settings.json read failed: " + message,
      )
    Content(text) =>
      @json.parse(text) catch {
        _ =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id~,
            detail=".cetas/settings.json is not valid JSON",
          )
      }
  }
  let merged = merge_magpie_address(current, origin~, manifest_id~)
  fs.write_file_atomic(path, merged.stringify(indent=2) + "\n") catch {
    @workspace.WorkspaceFsError::WorkspaceFsError(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail=".cetas/settings.json write failed: " + message,
      )
  }
}

///|
pub async fn test_magpie_connection(
  origin~ : String,
  key~ : String,
  manifest_id~ : String = "cetas.magpie",
) -> Unit raise @posoco.CompositionError {
  let config = @magpie.MagpieConfig::MagpieConfig(
    base_url=origin,
    credential=if key == "" { None } else { Some(key) },
    enabled=true,
  ) catch {
    error =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="invalid gateway address: " + error.to_string(),
      )
  }
  let manager = @magpie.MagpieManager::MagpieManager(
    config~,
    transport=@magpie.magpie_http_transport(),
  )
  let _ = manager.refresh() catch {
    _ =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id~,
        detail="gateway connection or authentication failed",
      )
  }
}
