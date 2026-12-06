///|
/// Bounded, locally authorized delegation for an inbound `peer_delegate`, plus
/// shared peer host tool request/response framing across cetas-console and
/// cetas-js.
///
/// One read-only child runs through the same composer the `subagent` tool
/// uses, so the parent's permission posture, workspace anchor, approval
/// source, and context loader still apply. The task never enters the target's
/// main transcript and never waits on a human: a delegate that outlives its
/// budget is cancelled with an explicit failure.
pub struct CetasPeerDelegate {
  priv composer : &@subagent.ChildComposer
  priv slot : String
  priv mut counter : Int32
}

///|
/// Hard ceiling for one delegated summary handed back over the peer wire. The
/// transport bound is 1 MiB; 16 KiB keeps a remote request from turning into
/// an unbounded transcript copy.
pub const PEER_DELEGATE_MAX_OUTPUT : Int32 = 16384

///|
fn peer_delegate_prompt() -> String {
  "You are running one bounded task delegated by another Cetas session. " +
  "Use read-only tools, do not modify the workspace, do not ask questions, " +
  "and finish with a concise summary of findings and the files you read."
}

///|
pub async fn CetasPeerDelegate::run(
  self : CetasPeerDelegate,
  task : String,
  timeout_ms : Int32,
) -> Result[String, String] noraise {
  if task.trim().is_empty() {
    return Err("delegated task must not be empty")
  }
  self.counter += 1
  let session_id = "peer-delegate-" + self.counter.to_string()
  let spec : @subagent.ChildSpec = {
    task,
    kind_name: "explore",
    session_id,
    resuming: false,
    // The face itself is read-only: the kind prompt is advisory, the tool
    // list and permission mode are the enforced boundary.
    tools: Some(["read", "grep", "glob"]),
    skills: None,
    mode: @permission.PermissionMode::ReadOnly,
    system_prompt: peer_delegate_prompt(),
    slot: self.slot,
    effort: None,
    context_files: true,
    observers: [],
  }
  let agent = self.composer.compose(spec) catch {
    @subagent.ComposerError::Failed(reason) =>
      return Err("delegate composition failed: " + reason)
  }
  let limited : Int32 = if timeout_ms <= 0 {
    600000
  } else if timeout_ms > 600000 {
    600000
  } else {
    timeout_ms
  }
  let outcome : String? = @async.with_timeout_opt(limited, () => {
    run_prompt(agent, task, session_id)
  }) catch {
    error => return Err("delegate run failed: " + error.to_string())
  }
  match outcome {
    Some(text) =>
      if text.length() > PEER_DELEGATE_MAX_OUTPUT {
        Ok(text[:PEER_DELEGATE_MAX_OUTPUT].to_owned() + "\n…(truncated)")
      } else {
        Ok(text)
      }
    None => Err("delegate exceeded its \{limited} ms budget")
  }
}

///|
/// The wire request is `{op, ...arguments}`. `op` is derived from the tool
/// name, never from model-supplied JSON, so a crafted argument object cannot
/// turn `peer_list` into a send.
pub fn peer_request_of(ctx : @posoco.ToolCallContext) -> Json {
  let name = ctx.name.to_string()
  let op = if name.has_prefix("peer_") { name[5:].to_owned() } else { name }
  let fields = match ctx.arguments {
    Json::Object(entries) => entries.copy()
    _ => Map::from_array([])
  }
  fields["op"] = Json::string(op)
  Json::object(fields)
}

///|
/// Decode a peer host tool outcome JSON object (`{content, is_error, structured}`)
/// into a `@kernel.ToolOutcome`.
pub fn parse_peer_host_outcome(
  outcome : Json,
  protocol_category~ : String,
) -> @kernel.ToolOutcome {
  match outcome {
    Json::Object(fields) => {
      let text = match fields.get("content") {
        Some(Json::String(value)) => value
        _ => ""
      }
      let is_error = fields.get("is_error") is Some(Json::True)
      let structured = match fields.get("structured") {
        Some(Json::Null) | None => None
        Some(value) => Some(value)
      }
      if is_error {
        @kernel.ToolReportedError(content=text, structured~)
      } else {
        @kernel.Success(content=text, structured~)
      }
    }
    _ =>
      @kernel.RuntimeFailure(
        error_category=protocol_category,
        message="peer host returned a non-object result",
      )
  }
}
