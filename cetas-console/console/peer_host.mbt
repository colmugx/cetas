///|
/// peer_host.mbt — the native terminal's M7 tool surface.
///
/// The Go host owns the registry, the authenticated local transport, policy,
/// and the session scheduler. This extension owns only the model-facing tool
/// definitions and the correlated request/reply channel to that host, exactly
/// like the native Pi guest bridge: a foreign executor never owns the Agent,
/// its permissions, or its journal.
///
/// The surface is composed only when the host opted in (`CETAS_PEER_ENABLED=1`)
/// AND the process is the native terminal projection. Web, ACP, Run, and
/// Memoh therefore never see these tools.
const PEER_HOST_OWNER : String = "cetas_peer_host"

///|
/// Explicit host opt-in. Reading it here keeps the Web host (which composes
/// the same console with `native_ui=false`) from gaining M7 by accident.
fn peer_enabled() -> Bool {
  @env.get_env_var("CETAS_PEER_ENABLED") is Some("1")
}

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
pub impl @posoco.Extension for PeerHost with fn extension_id(
  _self : PeerHost,
) -> String {
  PEER_HOST_OWNER
}

///|
pub impl @posoco.Extension for PeerHost with fn manifest(
  self : PeerHost,
) -> @posoco.ExtensionManifest {
  @posoco.ExtensionManifest(id=PEER_HOST_OWNER, tools=[self])
}

///|
pub impl @posoco.ToolProvider for PeerHost with fn list_tools(
  self : PeerHost,
) -> Array[@posoco.ToolDef] {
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
/// The wire request is `{op, ...arguments}`. `op` is derived from the tool
/// name, never from model-supplied JSON, so a crafted argument object cannot
/// turn `peer_list` into a send.
fn peer_request_of(ctx : @posoco.ToolCallContext) -> Json {
  let name = ctx.name.to_string()
  let op = if name.has_prefix("peer_") {
    name[5:].to_owned()
  } else {
    name
  }
  let fields = match ctx.arguments {
    Json::Object(fields) => fields.copy()
    _ => Map::from_array([])
  }
  fields["op"] = Json::string(op)
  Json::object(fields)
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
    ("request", peer_request_of(ctx)),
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
  match outcome {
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
        error_category="PeerHostProtocol",
        message="peer host returned a non-object result",
      )
  }
}

///|
/// Settle exactly one pending call. Unknown, duplicate, or foreign request ids
/// return `false` instead of touching the Agent.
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
/// Inject one accepted inbound peer envelope into the turn this session is
/// already running.
///
/// The envelope is queued as a step-scoped control message, so the Agent folds
/// it in at the next step boundary — before the next model call — and never in
/// the middle of a running tool. The returned command id is the correlation the
/// host needs: an accepted step message is not a delivery, and the turn may
/// still end first. `message.applied` / `message.undelivered` report the real
/// outcome, and the caller keeps the envelope until one of them arrives.
///
/// `None` means the session is idle or the Agent refused the admission (no
/// active step target, or a full queue); the caller then keeps the envelope for
/// a legal scheduling point instead of pretending it was delivered.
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
        if !handle.busy {
          return None
        }
        let blocks : Array[@posoco.Content] = [
          @posoco.Content::Text(envelope),
        ]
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
