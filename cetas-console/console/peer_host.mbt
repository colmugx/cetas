///|
/// peer_host.mbt — the native terminal's M7 tool surface.
///
/// The Go host owns the registry, the authenticated local transport, policy,
/// and the session scheduler. This extension owns only the model-facing tool
/// definitions and the correlated request/reply channel to that host, exactly
/// like the native Pi guest bridge: a foreign executor never owns the Agent,
/// its permissions, or its journal.
///
/// The surface is composed for the native terminal projection (`native_ui=true`).
/// Web, ACP, Run, and Memoh therefore never see these tools.
const PEER_HOST_OWNER : String = "cetas_peer_host"

///|
/// One live request per tool call. The host answers with
/// `peer_host_result`; a stale or duplicate id can never settle a different
/// call.
pub struct PeerHost {
  session_id : String
  hub : EventHub
  mut next_id : Int32
  pending : Map[String, @aqueue.Queue[Json]]
  defs : Array[@posoco.ToolDef]
}

///|
pub fn PeerHost::new(session_id : String, hub : EventHub) -> PeerHost {
  {
    session_id,
    hub,
    next_id: 0,
    pending: Map::from_array([]),
    defs: @peer.peer_tool_defs(owner=PEER_HOST_OWNER),
  }
}

///|
pub impl @posoco.Extension for PeerHost with fn extension_id(_self : PeerHost) -> String {
  PEER_HOST_OWNER
}

///|
pub impl @posoco.Extension for PeerHost with fn manifest(self : PeerHost) -> @posoco.ExtensionManifest {
  @posoco.ExtensionManifest(id=PEER_HOST_OWNER, tools=[self])
}

///|
pub impl @posoco.ToolProvider for PeerHost with fn list_tools(self : PeerHost) -> Array[
  @posoco.ToolDef,
] {
  self.defs.copy()
}

///|
pub impl @posoco.ToolProvider for PeerHost with fn execute(
  self : PeerHost,
  ctx : @posoco.ToolCallContext,
) -> @kernel.ToolOutcome raise @posoco.RuntimeError {
  self.execute_request(ctx) catch {
    error =>
      @kernel.RuntimeFailure(
        error_category="PeerHost",
        message=error.to_string(),
      )
  }
}

///|
async fn PeerHost::execute_request(
  self : PeerHost,
  ctx : @posoco.ToolCallContext,
) -> @kernel.ToolOutcome {
  self.next_id += 1
  let request_id = self.session_id + ":peer:" + self.next_id.to_string()
  let reply : @aqueue.Queue[Json] = Queue(kind=Blocking(1))
  self.pending[request_id] = reply
  self.hub.emit_out_of_band(self.session_id, "peer.host.request", extra=[
    ("request_id", Json::string(request_id)),
    ("request", @cetas_core.peer_request_of(ctx)),
  ])
  let outcome = reply.get() catch {
    error => {
      self.pending.remove(request_id)
      return @kernel.RuntimeFailure(
        error_category="PeerHostCancelled",
        message=error.to_string(),
      )
    }
  }
  self.pending.remove(request_id)
  @cetas_core.parse_peer_host_outcome(
    outcome,
    protocol_category="PeerHostProtocol",
  )
}

///|
pub fn PeerHost::resolve(
  self : PeerHost,
  request_id : String,
  outcome : Json,
) -> Bool {
  match self.pending.get(request_id) {
    Some(queue) => queue.try_put(outcome) catch { _ => false }
    None => false
  }
}

///|
pub fn ConsoleRuntime::peer_inject(
  self : ConsoleRuntime,
  session_id : String,
  envelope : String,
) -> String? noraise {
  if envelope.trim().is_empty() {
    return None
  }
  for _, workspace in self.workspaces {
    match workspace.handles.get(session_id) {
      Some(handle) => {
        if !session_handle_is_busy(handle) {
          return None
        }
        let blocks : Array[@posoco.Content] = [@posoco.Content::Text(envelope)]
        let message : @posoco.Message = @posoco.Message::UserMessage(
          content=blocks,
        )
        return match handle.agent.control().enqueue_steer(message) {
          Accepted(command_id~) => Some(command_id)
          _ => None
        }
      }
      None => ()
    }
  }
  None
}
