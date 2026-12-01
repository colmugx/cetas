///|
/// Bounded, locally authorized delegation for an inbound `peer_delegate`.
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
