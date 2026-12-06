///|
/// peer_host.mbt — the JS host's M7 tool surface and inbound wakeup bridge.
#external
pub type JsPeerHostCallbacks

///|
extern "js" fn JsPeerHostCallbacks::request(
  self : JsPeerHostCallbacks,
  json : String,
) -> @js_async.Promise[String] =
  #| (callbacks, json) => callbacks.request(json)

///|
let js_peer_callbacks : Ref[JsPeerHostCallbacks?] = Ref(None)

///|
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
async fn JsPeerHost::execute_request(
  self : JsPeerHost,
  ctx : @posoco.ToolCallContext,
) -> @kernel.ToolOutcome {
  let result = self.callbacks
    .request(@cetas_core.peer_request_of(ctx).stringify())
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
  @cetas_core.parse_peer_host_outcome(
    parsed,
    protocol_category="JsPeerHostProtocol",
  )
}

///|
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
