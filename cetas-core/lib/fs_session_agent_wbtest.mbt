///|
async test "fs session Agent checkpoints preserve a rename and enable session recall" {
  let root = @fs.tmpdir(prefix="cetas-fs-session-agent-")
  defer @fs.remove(root, recursive=true)
  let store = @fs_session.JsonlSessionStore(root)
  store.save("past", {
    messages: [@tk.tk_user_msg("prior migration decision")],
    metadata: Map([]),
  })
  let model = @tk.ScriptedModel([
    Respond(@tk.tk_stop_response("first answer")),
    Respond(
      @tk.tk_tool_call_response(
        "session_search",
        "search",
        Json::object({ "query": Json::string("prior migration decision") }),
      ),
    ),
    Respond(
      @tk.tk_tool_call_response(
        "session_read",
        "read",
        Json::object({
          "session_id": Json::string("past"),
          "from_index": Json::number(0.0),
        }),
      ),
    ),
    Respond(@tk.tk_stop_response("second answer")),
  ])
  let agent = @posoco.Agent(
    exts=[@tk.tk_ext(id="model", model=Some(model)), store],
    config=@tk.tk_config(),
    events=@posoco.EventSystem(),
  )
  defer @async.protect_from_cancel(() => agent.shutdown())
  ignore(agent.run_turn(@tk.tk_user_msg("initial prompt"), "active"))
  @fs_session.JsonlSessionStore(root).set_session_name("active", "Manual name")
  let result = agent.run_turn(
    @tk.tk_user_msg("Find the prior migration decision"),
    "active",
  )
  assert_eq(result.tool_results.length(), 2)
  guard result.tool_results[0] is Success(content~, ..) else {
    fail("session search failed")
  }
  assert_true(content.contains("session_id=\"past\" message_index=0"))
  assert_false(content.contains("active"))
  guard result.tool_results[1] is Success(content~, ..) else {
    fail("session read failed")
  }
  assert_true(content.contains("prior migration decision"))
  let reopened = @fs_session.JsonlSessionStore(root)
  let persisted = reopened.load("active")
  assert_eq(persisted.metadata.get("name"), Some(Json::string("Manual name")))
  assert_eq(
    persisted.metadata.get(@posoco.SESSION_TITLE_METADATA_KEY),
    Some(Json::string("initial prompt")),
  )
  assert_true(persisted.messages.length() > 2)
  ignore(
    agent.fork_session("active", new_session_id="fork", at_message_index=1),
  )
  let forked = reopened.load("fork")
  assert_eq(
    forked.metadata.get(@posoco.PARENT_THREAD_ID_KEY),
    Some(Json::string("active")),
  )
  assert_true(forked.messages == persisted.messages[:1].to_owned())
  assert_true(reopened.load("active").messages == persisted.messages)
}
