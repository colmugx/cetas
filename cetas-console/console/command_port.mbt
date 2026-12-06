///|
/// The native command catalog is the composed Agent's real CommandPort
/// registry. Keep this wire schema aligned with cetas-js command descriptors:
/// the terminal never invents extension commands or their arguments.
fn console_command_def_json(def : @posoco.CommandDef) -> Json {
  @cetas_core.command_def_to_json(def)
}

///|
fn console_command_outcome_json(outcome : @posoco.CommandOutcome) -> Json {
  @cetas_core.command_outcome_to_json(outcome)
}

///|
/// One snapshot is associated with the active session. An asynchronous
/// response for a previous session cannot replace the new command palette.
pub fn ConsoleRuntime::commands_json(self : ConsoleRuntime) -> Json {
  let session_id = self.active_session_id()
  let handle = self.active().active()
  let defs : Array[Json] = []
  if handle.manager is Magpie(_) {
    defs.push(
      Json::object({
        "id": Json::string("model"),
        "label": Json::string("Model"),
        "description": Json::string("List or select a Magpie model"),
        "category": Json::string("model"),
        "ctype": Json::string("select"),
        "params": Json::array([]),
        "aliases": Json::array([]),
        "visible": Json::boolean(true),
      }),
    )
  }
  for port in handle.agent.commands() {
    for definition in port.commands() {
      defs.push(console_command_def_json(definition))
    }
  }
  Json::object({
    "session_id": Json::string(session_id),
    "commands": Json::array(defs),
  })
}

///|
/// Invoke exactly the command id supplied by the live catalog. The caller
/// must explicitly submit a command; aliases are normalized by the Go shell.
/// Reject sessions changed during asynchronous scheduling before invoking.
pub async fn ConsoleRuntime::invoke_registered_command(
  self : ConsoleRuntime,
  session_id : String,
  id : String,
  args : Json,
) -> Json {
  if self.active_session_id() != session_id {
    return console_command_outcome_json(
      @posoco.CommandOutcome::Failure(
        reason="session changed before command invocation",
      ),
    )
  }
  // `/mcp login <server>` never reaches the ports loop: the bridge's own `mcp`
  // command is read-only and would reject the action.
  match self.mcp_login_outcome(session_id, id, args) {
    Some(outcome) => return console_command_outcome_json(outcome)
    None => ()
  }
  let handle = self.active().active()
  match
    (handle.manager.manager_intercept_model_command(handle.agent, id, args) catch {
      error => Some(@posoco.CommandOutcome::Failure(reason=error.to_string()))
    }) {
    Some(outcome) => {
      if outcome is Success(..) {
        self.sync_handle_model_selection(handle)
      }
      return console_command_outcome_json(outcome)
    }
    None => ()
  }
  let ports = handle.agent.commands()
  for port in ports {
    if port.commands().iter().any(fn(def) { def.id == id }) {
      let outcome = port.invoke(id, args) catch {
        error => @posoco.CommandOutcome::Failure(reason=error.to_string())
      }
      if (
          id == "model" ||
          id == "effort" ||
          id == "decision" ||
          id == "magpie_model"
        ) &&
        outcome is Success(..) {
        self.sync_handle_model_selection(handle)
      }
      return console_command_outcome_json(outcome)
    }
  }
  console_command_outcome_json(
    @posoco.CommandOutcome::Failure(reason="command not found: " + id),
  )
}
