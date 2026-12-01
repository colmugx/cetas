///|
/// peer_host.mbt — the JS host's M7 tool surface and inbound wakeup bridge.
///
/// The Bun host owns the registry, the authenticated Unix transport, policy,
/// and inbox bounds. This extension owns the model-facing definitions and the
/// correlated callback channel; inbound peer mail reaches the session through
/// `WakeupPort`, so the Agent's own pump decides when a turn may start and
/// never interrupts a running tool.
///
/// TS installs the callbacks explicitly (`cetas_js_set_peer_callbacks`) before
/// composing an Agent. A host that never installs them (ACP, Web, Run, Memoh)
/// composes no peer surface at all.

///|
/// Opaque JS object with one method: `request(json: string): Promise<string>`.
/// The TS peer runtime implements the registry/transport side.
#external
pub type JsPeerHostCallbacks

///|
extern "js" fn JsPeerHostCallbacks::request(
  self : JsPeerHostCallbacks,
  json : String,
) -> @js_async.Promise[String] =
  #| (callbacks, json) => callbacks.request(json)

///|
/// Process-wide callback slot. The JS runtime is a process singleton, so one
/// slot matches its lifecycle; it is explicitly installable and never guessed.
let js_peer_callbacks : Ref[JsPeerHostCallbacks?] = Ref(None)

///|
/// Install (or clear, with an unreachable value) the host callbacks. Called
/// before Agent composition; `None` keeps M7 off.
#export_name("cetas_js_set_peer_callbacks")
pub fn cetas_js_set_peer_callbacks(callbacks : JsPeerHostCallbacks) -> Unit {
  js_peer_callbacks.val = Some(callbacks)
}

///|
const JS_PEER_HOST_OWNER : String = "cetas_js_peer_host"

///|
pub struct JsPeerHost {
  callbacks : JsPeerHostCallbacks
  mut wakeup : @posoco.WakeupPort?
  defs : Array[@posoco.ToolDef]
}

///|
pub fn JsPeerHost::new(callbacks : JsPeerHostCallbacks) -> JsPeerHost {
  {
    callbacks,
    wakeup: None,
    defs: @peer.peer_tool_defs(owner=JS_PEER_HOST_OWNER),
  }
}

///|
pub impl @posoco.Extension for JsPeerHost with fn extension_id(
  _self : JsPeerHost,
) -> String {
  JS_PEER_HOST_OWNER
}

///|
pub impl @posoco.Extension for JsPeerHost with fn manifest(self : JsPeerHost) -> @posoco.ExtensionManifest {
  @posoco.ExtensionManifest(
    id=JS_PEER_HOST_OWNER,
    tools=[self],
    lifecycle=[self as &@posoco.Lifecycle],
    requires=[@posoco.Capability::Wakeup],
  )
}

///|
pub impl @posoco.Lifecycle for JsPeerHost with fn on_compose(
  self : JsPeerHost,
  view : @posoco.CompositionView,
) -> Unit raise @posoco.CompositionError {
  self.wakeup = view.wakeup()
}

///|
pub impl @posoco.ToolProvider for JsPeerHost with fn list_tools(
  self : JsPeerHost,
) -> Array[@posoco.ToolDef] {
  self.defs.copy()
}

///|
pub impl @posoco.ToolProvider for JsPeerHost with fn execute(
  self : JsPeerHost,
  ctx : @posoco.ToolCallContext,
) -> @kernel.ToolOutcome raise @posoco.RuntimeError {
  self.execute_request(ctx) catch {
    error =>
      @kernel.RuntimeFailure(
        error_category="JsPeerHost",
        message=error.to_string(),
      )
  }
}

///|
fn js_peer_request_of(ctx : @posoco.ToolCallContext) -> Json {
  let name = ctx.name.to_string()
  let op = if name.has_prefix("peer_") { name[5:].to_owned() } else { name }
  let fields = match ctx.arguments {
    Json::Object(fields) => fields.copy()
    _ => Map::from_array([])
  }
  fields["op"] = Json::string(op)
  Json::object(fields)
}

///|
async fn JsPeerHost::execute_request(
  self : JsPeerHost,
  ctx : @posoco.ToolCallContext,
) -> @kernel.ToolOutcome {
  let result = self.callbacks
    .request(js_peer_request_of(ctx).stringify())
    .wait() catch {
      error =>
        return @kernel.RuntimeFailure(
          error_category="JsPeerHostCancelled",
          message=error.to_string(),
        )
    }
  let parsed : Json = @json.parse(result) catch {
    _ =>
      return @kernel.RuntimeFailure(
        error_category="JsPeerHostProtocol",
        message="peer host returned non-JSON",
      )
  }
  match parsed {
    Json::Object(fields) => {
      let text = match fields.get("content") {
        Some(Json::String(value)) => value
        _ => ""
      }
      let structured = match fields.get("details") {
        Some(Json::Null) | None => None
        Some(value) => Some(value)
      }
      match fields.get("ok") {
        Some(Json::True) => @kernel.Success(content=text, structured~)
        _ => @kernel.ToolReportedError(content=text, structured~)
      }
    }
    _ =>
      @kernel.RuntimeFailure(
        error_category="JsPeerHostProtocol",
        message="peer host returned a non-object result",
      )
  }
}

///|
/// Queue one accepted inbound message as a wakeup ticket for `session`.
/// `tag` is stable per correlation/message id, so a repeated notification
/// coalesces instead of starting a second turn; the envelope is the note the
/// pump injects. Returns whether admission accepted it.
pub fn JsPeerHost::deliver(
  self : JsPeerHost,
  session : String,
  tag : String,
  envelope : String,
) -> Bool {
  if session == "" || tag == "" {
    return false
  }
  match self.wakeup {
    Some(wakeup) =>
      match wakeup.request(session~, tag~, note=envelope) {
        Ok(_) => true
        Err(_) => false
      }
    None => false
  }
}
