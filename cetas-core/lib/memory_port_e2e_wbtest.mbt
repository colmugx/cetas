///|
fn memory_port_test_exts(
  model : @tk.ScriptedModel,
  memory : @tk.ScriptedMemoryPort,
  store : @fs_session.JsonlSessionStore,
) -> Array[&@posoco.Extension] {
  [
    @tk.tk_ext(id="model", model=Some(model)),
    @tk.tk_ext(id="memory", memory=[memory]),
    store,
  ]
}

///|
async test "MemoryPort snapshot and human title survive JSONL reload and resume" {
  let root = @fs.tmpdir(prefix="cetas-memory-resume-")
  defer @fs.remove(root, recursive=true)
  let session_id = "memory-resume"
  let request = "  Check   the release\n notes  "
  let title = "Check the release notes"
  let body = "Previous release used \"staging\".\nVerify the current target."
  let snapshot = @tk.tk_user_msg(@posoco.MEMORY_INBOUND_LEAD + "\n\n" + body)
  let user = @tk.tk_user_msg(request)
  let system = @posoco.Message::SystemMessage(content=[
    @posoco.Content::Text("Help with releases."),
  ])
  let config = @posoco.agent_config(system_prompt=Some("Help with releases."))
  let memory = @tk.ScriptedMemoryPort(inbounds=[Some(body)])
  let interrupted = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Fail(@posoco.ModelError::Transport("interrupted")),
  ])
  let writer = @fs_session.JsonlSessionStore(root)
  let first = @posoco.Agent(
    exts=memory_port_test_exts(interrupted, memory, writer),
    config~,
    events=@posoco.EventSystem(),
  )
  {
    defer @async.protect_from_cancel(() => first.shutdown())
    // Fail after admission so there is a real interrupted turn on disk.
    try first.run_turn(user, session_id) catch {
      @posoco.AgentError::Model(_) => ()
      error => fail("expected model interruption, got \{error}")
    } noraise {
      _ => fail("expected the first turn to fail")
    }
    assert_eq(memory.received_sessions(), [session_id])
    assert_eq(memory.received_requests(), [request])
    assert_eq(interrupted.received_messages, [[system, snapshot, user]])
  }

  let reopened = @fs_session.JsonlSessionStore(root)
  let persisted = reopened.load(session_id)
  assert_eq(persisted.messages, [system, snapshot, user])
  assert_eq(
    persisted.metadata.get(@posoco.SESSION_TITLE_METADATA_KEY),
    Some(Json::string(title)),
  )
  assert_eq(@fs_session.display_title(reopened.summary(session_id)), title)

  // A fresh agent and provider must replay the frozen snapshot, not use a
  // newer recall or append the default continuation to the trailing user.
  let fresh_memory = @tk.ScriptedMemoryPort(inbounds=[Some("newer recall")])
  let model = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response("resumed")),
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response("followed up")),
  ])
  let resumed = @posoco.Agent(
    exts=memory_port_test_exts(model, fresh_memory, reopened),
    config~,
    events=@posoco.EventSystem(),
  )
  defer @async.protect_from_cancel(() => resumed.shutdown())
  let result = resumed.resume_turn(session_id)
  assert_eq(model.received_messages, [[system, snapshot, user]])
  assert_eq(fresh_memory.call_count(), 0)
  assert_eq(reopened.load(session_id).messages, [
    system,
    snapshot,
    user,
    result.message,
  ])
  assert_eq(@fs_session.display_title(reopened.summary(session_id)), title)

  // Normal admission against the reopened history must also skip recall.
  let follow_up = @tk.tk_user_msg("What changed?")
  ignore(resumed.run_turn(follow_up, session_id))
  assert_eq(model.received_messages[1], [
    system,
    snapshot,
    user,
    result.message,
    follow_up,
  ])
  assert_eq(fresh_memory.call_count(), 0)
}

///|
async fn check_memory_port_builtin_tools(decorated~ : Bool) -> Unit {
  let root = @fs.tmpdir(prefix="cetas-memory-tools-")
  defer @fs.remove(root, recursive=true)
  let memory = @tk.ScriptedMemoryPort(inbounds=[None], search_script=[
    Some("Release checklist found"),
  ])
  let model = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Respond(
      @tk.tk_tool_call_response(
        "memory_search",
        "search-1",
        Json::object({
          "query": Json::string("release checklist"),
          "top_k": Json::number(2),
        }),
      ),
    ),
    @tk.ScriptedModelStep::Respond(
      @tk.tk_tool_call_response(
        "memory_add",
        "add-1",
        Json::object({
          "content": Json::string("Check release notes"),
          "source": Json::string("memory"),
        }),
      ),
    ),
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response("done")),
  ])
  let exts = memory_port_test_exts(
    model,
    memory,
    @fs_session.JsonlSessionStore(root),
  )
  let config = @tk.tk_config()
  let events = @posoco.EventSystem()
  let agent = if decorated {
    // Mirror the ACP runtime path without connecting to any MCP servers.
    let bridge = @mcp.MCPToolBridge()
    exts.push(bridge)
    @posoco.Agent::with_runtime(
      exts~,
      config~,
      events~,
      runtime=@mcp.McpRuntime(bridge~, fallback=@runtime.PortRuntime(model~)),
    )
  } else {
    @posoco.Agent(exts~, config~, events~)
  }
  defer @async.protect_from_cancel(() => agent.shutdown())
  let result = agent.run_turn(
    @tk.tk_user_msg("Review the release"),
    "memory-tools",
  )
  assert_eq(model.call_count(), 3)
  for defs in model.received_tools {
    let names = defs.map(def => def.name.to_string())
    for builtin in ["memory_search", "memory_add"] {
      assert_eq(names.filter(name => name == builtin), [builtin])
    }
  }
  assert_eq(memory.received_searches(), [("release checklist", Some(2))])
  assert_eq(memory.received_stores(), [
    ("Check release notes", Map::from_array([])),
  ])
  assert_eq(result.tool_results, [
    @tk.tk_ok_result("Release checklist found"),
    @tk.tk_ok_result("memory: scripted-0"),
  ])
}

///|
async test "MemoryPort built-in tools are model-visible and executable with Agent" {
  check_memory_port_builtin_tools(decorated=false)
}

///|
async test "MemoryPort built-in tools are model-visible and executable with the MCP runtime decorator" {
  check_memory_port_builtin_tools(decorated=true)
}
