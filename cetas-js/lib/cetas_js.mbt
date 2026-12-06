
///|
/// Plain positional constructor — no labeled, no optional, no defaults.
/// `permission_mode` is `"readonly" | "workspace_write" | "interactive" |
/// "auto" | "yolo"`; an unrecognized value falls back to `"workspace_write"`
/// at policy assembly. `"auto"` requires a composed DecisionPort — the
/// composition fails otherwise. An empty `sessions_dir` falls back to the per-project bucket
/// `project_sessions_dir(home, cwd)` so each project's transcripts stay in
/// their own directory. An empty `host_help_note` contributes no note.
/// An empty `host_version_note` contributes no version line.
#export_name("CetasJsConfig")
pub fn CetasJsConfig::CetasJsConfig(
  cwd : String,
  max_tool_rounds : Int32,
  home : String,
  permission_mode : String,
  sessions_dir : String,
  host_help_note : String,
  host_version_note : String,
) -> CetasJsConfig {
  let resolved_sessions_dir = if sessions_dir == "" {
    @fs_session.project_sessions_dir(home, cwd)
  } else {
    sessions_dir
  }
  {
    cwd,
    max_tool_rounds,
    home,
    permission_mode,
    sessions_dir: resolved_sessions_dir,
    host_help_note,
    host_version_note,
  }
}

///|
/// Private stateful bridge context. It is deliberately separate from the
/// universal `CetasJsConfig`: provider catalog values (which contain opaque
/// ModelPort implementations) live only for one bridge/application instance,
/// never in the host config or renderer and never in a process-global map.
pub(all) struct CetasJsRuntime {
  config : CetasJsConfig
  catalog_cache : Map[String, @llm.ProviderModelCatalog]
  mut model_metadata : @llm.ModelMetadata?
  /// Providers whose last catalog build raised. Surfaced as setup warnings
  /// instead of aborting composition: one misconfigured provider must not
  /// take down the whole host.
  mut catalog_issues : Array[@cetas_core.CatalogBuildIssue]
  /// Process-singleton pi adaptor, created lazily on the first composition
  /// (or the first `cetas_js_pi_load_package`) and reused for the runtime's
  /// lifetime.
  mut pi : @pi.PiAdaptor?
  /// Router of the agent composed on this runtime, set when
  /// `cetas_js_runtime_create_agent` succeeds so the background live catalog
  /// refresh can hot-swap provider slots without recomposition; `None` until
  /// then. JS never reads or writes it directly.
  mut live_router : @llm.RouterModelPort?
  /// Bound Magpie manager, cached so describe-setup reports the Magpie
  /// surface without re-reading settings or credentials. `None` under the
  /// providers manager.
  mut magpie_binding : MagpieBinding?
  // Retain the exact store with the undo record: a rollback must never
  // write an old credential into a newly selected backend.
  mut magpie_credential_undo : (
    &@oauth.ProviderCredentialStore,
    @oauth.ProviderCredential?,
  )?
  mut keychain_callbacks : (JsCancelCheck, JsUiRequestCallback)?
}

///|
/// Positional constructor exported for the JavaScript bridge. The runtime
/// remains opaque to JS; only the bridge functions can inspect its cache.
#export_name("CetasJsRuntime")
pub fn CetasJsRuntime::CetasJsRuntime(config : CetasJsConfig) -> CetasJsRuntime {
  {
    config,
    catalog_cache: Map::from_array([]),
    model_metadata: None,
    catalog_issues: [],
    pi: None,
    live_router: None,
    magpie_binding: None,
    magpie_credential_undo: None,
    keychain_callbacks: None,
  }
}

///|
/// Long-lived cetas-js agent handle. The JS host constructs it once and reuses
/// it across turns so model adapters, UI correlation state, and the persistent
/// session store have one process lifetime.
///
/// The handle is intentionally opaque: JS consumers may only use the exported
/// bridge functions below and cannot bypass the Agent lifecycle boundary. The
/// handle itself does not expose Agent or provider internals.
///
/// The handle retains the provider router so bridge entry points can act on
/// the active model selection without reconstructing composition state.
pub struct CetasJsAgent {
  agent : @posoco.Agent
  manager : ModelManagerFace
  /// The manager-label publisher capability (owner `cetas.model_manager`) on
  /// the session event system: every successful `/model`-class command
  /// republishes the manager segments through it.
  manager_events : @posoco.Events?
  /// Plan-mode extension reference, so the bridge can stamp the session
  /// label onto plan file names when a session starts.
  plan : @plan.PlanMode
  /// Cetas home (`~/.cetas`) for persisting the active-model selection.
  home : String
  /// The live observer channel, so persistence warnings reach the TS host.
  observer : JsCallbackObserver
  /// Rate-limit guard retained for context invalidation and lifecycle shutdown.
  ratelimit : @ratelimit.RateLimitGuard
  /// Non-blocking ask extension: the host answers parked questions through
  /// it (`cetas_js_answer_question`) and subscribes to its lifecycle events.
  askquestion : @askquestion.AskQuestionTools
  /// Tool name → owning extension id, snapshotted once at composition so the
  /// host can render `ext:tool_name` titles without per-event attribution.
  tool_catalog : Map[String, String]
  /// The MCP bridge seam: the intercepted `/mcp login` action drives OAuth
  /// on this instance (the same bridge the composed agent serves tools from).
  mcp : @mcp.MCPToolBridge
  /// Workspace fs handle for the MCP login credential store at command time.
  mcp_fs : &@workspace.WorkspaceFs
  /// Session transcript store, retained so bridge exports can manage
  /// persisted sessions (rewind) without reconstructing composition state.
  store : @fs_session.JsonlSessionStore
  /// The pi runtime seam composed in front of MCP; emissions target this
  /// adaptor instance.
  pi : @pi.PiAdaptor
  /// Last session id that received a pi session_start, so the event fires
  /// once per session rather than once per turn.
  mut pi_session : String?
  /// Host-activated profile submission uses an Agent-owned turn, never store writes.
  profile_sink : @cetas_core.CetasProfileActivationSink
  mut profile_session_id : String
  /// Session whose recorded model selection this process already applied or
  /// attempted, so a later turn on the same session never force-switches over
  /// a user's explicit post-resume `/model` choice.
  mut model_restored_for : String?
  /// Close signal for the serving scope. `cetas_js_shutdown` releases the
  /// parked scope body (see `run_agent_group_session`) through it after
  /// `agent.shutdown()` has completed; scope exit ends the Agent lifetime.
  serve_close : @aqueue.Queue[Unit]
  /// Closed once both background task groups have actually terminated.
  serve_done : @aqueue.Queue[Unit]
  /// M7 peer surface. `None` unless the TS host installed peer callbacks
  /// before composition, so ACP/Web/Run/Memoh never compose it.
  peer_host : JsPeerHost?
  /// Bounded read-only runner behind an inbound `peer_delegate`. Composed
  /// with the subagent surface; the TS host advertises `peer.delegate` only
  /// when it opts into delegation.
  peer_delegate : CetasPeerDelegate?
}

///|
/// Detect a legacy project-local `.cetas` directory and warn loudly once.
/// Durable state (credentials, settings, profiles, sessions) lives under
/// `<home>/.cetas/`; a leftover `<cwd>/.cetas/` from the old project-local
/// layout may hold live credentials while the user appears unconfigured.
/// Emit one `Custom` observer event describing the exposure and the
/// remediation (`mv <cwd>/.cetas ~/.cetas`).
///
/// Warn-only: it never copies or deletes anything — moving secrets across a
/// trust boundary silently is itself risky, and the user must confirm where
/// their credentials land. Best-effort and non-fatal — any filesystem probe
/// failure just suppresses the warning.
async fn warn_legacy_project_cetas(
  fs : &@workspace.WorkspaceFs,
  home : String,
  cwd : String,
  observer : &@posoco.Observer,
) -> Unit noraise {
  let legacy_path = "\{cwd}/.cetas"
  let home_path = "\{home}/.cetas"
  let legacy_present = fs.exists(legacy_path) catch { _ => return }
  if !legacy_present {
    return
  }
  let home_present = fs.exists(home_path) catch { _ => return }
  if home_present {
    return
  }
  let event : @posoco.TurnEvent = Custom(
    source="cetas-js.bridge",
    label="legacy_cetas_warning",
    data=Json::object(
      Map::from_array([
        (
          "message",
          Json::string(
            "Found a project-local .cetas directory at \{legacy_path}. Durable state (credentials, settings, profiles, sessions) now lives under your HOME at \{home_path}. The project-local copy may contain live credentials that are exposed to anyone with read access to this project (it can be committed or packaged). Move it out of the project tree, e.g.: mv \{legacy_path} \{home_path}",
          ),
        ),
        ("legacy_path", Json::string(legacy_path)),
        ("home_path", Json::string(home_path)),
      ]),
    ),
  )
  observer.on_event(None, event)
}

///|
/// Own the serving scope for one composed runtime. `TaskGroup` has no public
/// constructor — the only group is the one `with_task_group` creates — and
/// that scope ends when its body returns, taking attached background tasks
/// with it. So the scope is held open on purpose: `compose` runs inside the
/// group, and `serve` holds ONE `Agent::run_scoped` for the handle's serving
/// lifetime, publishing the finished handle on `ready` only once the scope is
/// active (so background task admission works from turn one) and parking its
/// body on `close` until the JS host retires the session.
/// `cetas_js_shutdown` keeps the acp retirement order — `agent.shutdown()`
/// first, then the close signal — so the parked body returns, scope exit
/// re-enters the idempotent Agent shutdown, and the group exits with its
/// tasks.
///
/// `serve` reports Err only for failures before publication (`ready` not yet
/// consumed): those are forwarded on `ready` and the create promise rejects
/// exactly as for composition failure. Failures after publication are
/// handled inside `serve` itself — the create promise is already resolved
/// and an unobserved JS promise must never reject.
///
/// Two groups: `group` is the I/O scope (MCP connections, provider tool
/// planes, catalog refresh), `lifetime` is the scope the quota guard's
/// recovery runtime (fuwaroid) attaches to. Both end when the scope body
/// returns, so both are held open for the handle's serving lifetime.
async fn[X] run_agent_group_session(
  ready~ : @aqueue.Queue[Result[X, Error]],
  close~ : @aqueue.Queue[Unit],
  compose~ : async (@async.TaskGroup, @async.TaskGroup) -> X,
  serve~ : async (X) -> Result[Unit, Error],
) -> Unit {
  close |> ignore
  @async.with_task_group(async fn(group) {
    // `core_async.with_task_group` bodies cannot raise, so the serve outcome
    // is carried out of it and re-raised in the async scope below: the
    // create promise must still see a pre-publication failure.
    let outcome : Ref[Result[Unit, Error]] = Ref::{ val: Ok(()), }
    @async.with_task_group(async fn(lifetime) {
      let handle = compose(group, lifetime)
      outcome.val = serve(handle)
    })
    match outcome.val {
      Ok(_) => ()
      Err(error) => raise error
    }
  }) catch {
    err => ready.put(Err(err))
  }
}

///|
/// Construct the long-lived cetas-js agent.
///
/// Session transcripts are persisted below `config.sessions_dir`, which
/// defaults to the flat `<home>/.cetas/sessions` root when the host passes
/// an empty value. All UI callbacks are mandatory; malformed callback
/// responses fail the request.
/// All durable state (credentials, settings, profiles, sessions) lives under
/// the user's HOME, never the project working tree.
pub fn cetas_js_create_agent(
  config : CetasJsConfig,
  observer_callback : JsCallback,
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
) -> @js_async.Promise[CetasJsAgent] {
  cetas_js_runtime_create_agent(
    CetasJsRuntime(config),
    observer_callback,
    render_callback,
    request_callback,
    cancel_check,
  )
}

///|
/// Snapshot the tool name → owning extension id mapping from the fully
/// assembled extension list. A provider-set provenance wins when it is
/// non-empty and non-blank; the manifest id is the fallback. The core's
/// `build_tool_routing` already fails composition on duplicate tool names,
/// so entries cannot shadow each other.
fn build_tool_catalog(exts : Array[&@posoco.Extension]) -> Map[String, String] {
  let catalog : Map[String, String] = Map::from_array([])
  for ext in exts {
    let manifest = ext.manifest()
    for provider in manifest.tools {
      for def in provider.list_tools() {
        catalog[def.name.to_string()] = match def.provenance {
          Some(p) => if p.trim().length() > 0 { p } else { manifest.id }
          None => manifest.id
        }
      }
    }
  }
  catalog
}

///|
/// Get or create the runtime's singleton pi adaptor. On first creation the
/// adaptor's cwd is pinned and the user-level `~/.cetas/pi-packages` tree is
/// marked trusted; project-local entries still go through pi's own trust
/// policy.
fn ensure_pi_adaptor(runtime : CetasJsRuntime) -> @pi.PiAdaptor {
  match runtime.pi {
    Some(pi) => pi
    None => {
      let pi = @pi.pi_adaptor_new()
      @pi.pi_adaptor_set_cwd(pi, runtime.config.cwd)
      @pi.pi_adaptor_set_project_trusted(pi, true)
      runtime.pi = Some(pi)
      pi
    }
  }
}

///|
/// Attach String continuations to the adaptor's opaque Promise.
extern "js" fn pi_promise_attach(
  promise : @pi.JsPromise,
  on_ok : (String) -> Unit,
  on_error : (String) -> Unit,
) -> Unit =
  #| (promise, onOk, onError) => promise.then(
  #|   value => onOk(String(value)),
  #|   error => onError(error instanceof Error ? error.message : String(error)),
  #| )

///|
/// @pi.JsPromise and @js_async.Promise are both opaque wrappers of the same
/// JS Promise object, so the identity cast is sound.
fn pi_promise_as_async(promise : @pi.JsPromise) -> @js_async.Promise[String] = "%identity"

///|
/// JS target has no background scheduler pump, so adaptor promises must be
/// awaited through @js_async's waiter (wake + reschedule), never a raw
/// %async.suspend.
async fn pi_wait_string(
  promise : @pi.JsPromise,
) -> String raise @pi.JsPromiseError {
  pi_promise_as_async(promise).wait() catch {
    err => raise @pi.JsPromiseError::Rejected(err.to_string())
  }
}

///|
/// The adaptor's ui callback types are opaque erasures of the same JS function
/// values JsUiPort holds, so the identity casts are sound.
fn js_ui_request_fn_of(callback : JsUiRequestCallback) -> @pi.JsUiRequestFn = "%identity"

///|
fn js_ui_render_fn_of(callback : JsUiRenderCallback) -> @pi.JsUiRenderFn = "%identity"

///|
/// Fire a pi `session_start` into the extension handlers. Fire-and-forget is
/// kept deliberately for turn-hook semantics; awaiting is now safe via the
/// @js_async wait route but unnecessary here.
fn emit_pi_session_start(
  handle : CetasJsAgent,
  session_id : String,
  reason : String,
) -> Unit {
  let payload = Json::object(
    Map::from_array([
      ("id", Json::string(session_id)),
      ("title", Json::string(session_id)),
      ("reason", Json::string(reason)),
    ]),
  ).stringify()
  let promise = @pi.pi_adaptor_emit_event(handle.pi, "session_start", payload)
  pi_promise_attach(promise, fn(_ : String) { () }, fn(_ : String) { () })
}

///|
/// Session.metadata key holding pi custom session entries. The metadata free
/// bag is the whole persistence seam — posoco core stays untouched.
const PI_CUSTOM_ENTRIES_KEY : String = "pi.custom_entries"

///|
/// Seed pi custom entries from the persisted session metadata before
/// session_start so package handlers see restored state via
/// ctx.sessionManager. Best-effort: a missing session or unreadable metadata
/// seeds nothing. Seeded entries never re-persist — the drain queue only
/// sees fresh appendEntry calls.
async fn seed_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  let loaded : Result[@posoco.Session, Error] = Ok(
    (handle.store as &@posoco.SessionPort).load(session_id),
  ) catch {
    err => Err(err)
  }
  let session = match loaded {
    Ok(session) => session
    Err(_) => return
  }
  let items = match session.metadata.get(PI_CUSTOM_ENTRIES_KEY) {
    Some(Json::Array(items)) => items
    _ => return
  }
  for item in items {
    guard item is Json::Object(fields) else { continue }
    let custom_type = match fields.get("customType") {
      Some(Json::String(value)) => value
      _ => continue
    }
    let data = match fields.get("data") {
      Some(value) => value
      None => Json::null()
    }
    @pi.pi_adaptor_seed_entry(handle.pi, custom_type, data.stringify())
  }
}

///|
/// Merge the turn's fresh pi custom entries into the persisted session's
/// metadata["pi.custom_entries"] (load → merge → full save, the same legal
/// whole-session path compact uses; later turns load the updated metadata so
/// nothing is clobbered). Best-effort: failures emit one observer Custom
/// warning and never sink the turn; a failed turn's entries stay queued for
/// the next successful one.
async fn persist_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  let drained = match
    @json.parse(@pi.pi_adaptor_take_custom_entries_json(handle.pi)) {
    Json::Array(items) => items
    _ => return
  }
  if drained.is_empty() {
    return
  }
  let stored : Array[Json] = []
  for item in drained {
    guard item is Json::Object(fields) else { continue }
    let custom_type = match fields.get("customType") {
      Some(value) => value
      None => Json::null()
    }
    let data = match fields.get("data") {
      Some(value) => value
      None => Json::null()
    }
    stored.push(
      Json::object(
        Map::from_array([("customType", custom_type), ("data", data)]),
      ),
    )
  }
  let loaded : Result[@posoco.Session, Error] = Ok(
    (handle.store as &@posoco.SessionPort).load(session_id),
  ) catch {
    err => Err(err)
  }
  let session = match loaded {
    Ok(session) => session
    Err(err) => {
      warn_pi_custom_entries(handle, session_id, err.to_string())
      return
    }
  }
  let merged : Array[Json] = match session.metadata.get(PI_CUSTOM_ENTRIES_KEY) {
    Some(Json::Array(items)) => items
    _ => []
  }
  for item in stored {
    merged.push(item)
  }
  let metadata = session.metadata.copy()
  metadata[PI_CUSTOM_ENTRIES_KEY] = Json::array(merged)
  let saved : Result[Unit, Error] = Ok(
    (handle.store as &@posoco.SessionPort).save(session_id, {
      messages: session.messages,
      metadata,
    }),
  ) catch {
    err => Err(err)
  }
  match saved {
    Ok(_) => ()
    Err(err) => warn_pi_custom_entries(handle, session_id, err.to_string())
  }
}

///|
/// One observer Custom warning for a failed pi custom-entry persist.
fn warn_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
  cause : String,
) -> Unit {
  let event : @posoco.TurnEvent = Custom(
    source="cetas-js.bridge",
    label="pi_custom_entries_persist_failed",
    data=Json::object(
      Map::from_array([
        ("session_id", Json::string(session_id)),
        ("cause", Json::string(cause)),
      ]),
    ),
  )
  handle.observer.on_event(None, event)
}
