///|
fn subagent_test_slot(
  id : String,
  model : &@posoco.ModelPort,
) -> @llm.ModelSlot {
  @llm.ModelSlot::ModelSlot(
    id~,
    label=id,
    provider_id="test",
    model_id=id,
    port=model,
  )
}

///|
fn subagent_test_composer(
  router : @llm.RouterModelPort,
  parent_mode~ : () -> @permission.PermissionMode = () => @permission.ReadOnly,
  root~ : String = ".",
  extra_exts~ : Array[&@posoco.Extension] = [],
) -> @cetas_core.CetasChildComposer {
  let fs = @workspace.JsWorkspaceFs()
  build_cetas_child_composer(
    parent_manager=Providers(router),
    parent_mode~,
    ctx={ fs, cwd: root, home: root, },
    extra_exts~,
  )
}

///|
fn subagent_test_spec(
  slot : String,
  tools : Array[String]?,
) -> @subagent.ChildSpec {
  {
    task: "inspect the workspace",
    kind_name: "test",
    session_id: "subagent-test",
    resuming: false,
    tools,
    skills: None,
    mode: @permission.PermissionMode::ReadOnly,
    system_prompt: "You are a test child.",
    slot,
    effort: None,
    context_files: false,
    observers: [],
  }
}

///|
async test "subagent child sees only requested core tools and never agent" {
  let model = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response("ok")),
  ])
  let router = @llm.RouterModelPort(
    slots=[subagent_test_slot("test/a", model as &@posoco.ModelPort)],
    default_slot_id="test/a",
  )
  let directory = @board_fixtures.temporary_directory()
  defer @board_fixtures.cleanup(directory)
  let fs = @workspace.JsWorkspaceFs()
  let context_text = "Include the requested subagent context fixture."
  fs.write_file(directory + "/AGENTS.md", context_text)
  let composer = subagent_test_composer(router, root=directory)
  let child = @subagent.ChildComposer::compose(composer, {
    ..subagent_test_spec("test/a", Some(["read", "glob", "grep"])),
    context_files: true,
  })
  ignore(
    child.run_scoped(async fn(agent) {
      agent.run_turn(@tk.tk_user_msg("go"), "subagent-test")
    }),
  )

  assert_eq(model.received_tools.length(), 1)
  assert_true(
    model.received_messages[0].any(message => {
      message_to_json(message).stringify().contains(context_text)
    }),
  )
  let names = model.received_tools[0].map(fn(def) { def.name.to_string() })
  assert_eq(names, ["read", "glob", "grep"])
  assert_false(names.contains("subagent"))
  assert_false(names.contains("activate_skill"))
}

///|
async test "subagent child model selection does not mutate parent router" {
  let a = @tk.ScriptedModel([])
  let b = @tk.ScriptedModel([])
  let router = @llm.RouterModelPort(
    slots=[
      subagent_test_slot("test/a", a as &@posoco.ModelPort),
      subagent_test_slot("test/b", b as &@posoco.ModelPort),
    ],
    default_slot_id="test/a",
  )
  let composer = subagent_test_composer(router)
  ignore(
    @subagent.ChildComposer::compose(
      composer,
      subagent_test_spec("test/b", Some([])),
    ),
  )
  assert_eq(router.active_slot_id(), "test/a")
  assert_true(router.active_effort() is None)
}

///|
async test "subagent composer rejects recursive subagent tool even in malformed spec" {
  let model = @tk.ScriptedModel([])
  let router = @llm.RouterModelPort(
    slots=[subagent_test_slot("test/a", model as &@posoco.ModelPort)],
    default_slot_id="test/a",
  )
  let composer = subagent_test_composer(router)
  let result : Result[@posoco.Agent, @subagent.ComposerError] = Ok(
    @subagent.ChildComposer::compose(
      composer,
      subagent_test_spec("test/a", Some(["subagent"])),
    ),
  ) catch {
    error => Err(error)
  }
  match result {
    Err(@subagent.ComposerError::Failed(reason)) =>
      assert_true(reason.contains("not in the canonical Cetas tool registry"))
    _ => fail("recursive subagent tool must be rejected by the host composer")
  }
}

///|
async test "cetas-js owns the subagent tool at the host boundary" {
  let model = @tk.ScriptedModel([])
  let router = @llm.RouterModelPort(
    slots=[subagent_test_slot("test/a", model as &@posoco.ModelPort)],
    default_slot_id="test/a",
  )
  let fs = @workspace.JsWorkspaceFs()
  let surface = build_cetas_subagents(
    parent_manager=Providers(router),
    parent_mode=fn() { @permission.ReadOnly },
    ctx={ fs, cwd: ".", home: ".", },
  )
  let names : Array[String] = []
  for provider in surface.extension.manifest().tools {
    for def in provider.list_tools() {
      names.push(def.name.to_string())
    }
  }
  assert_true(names.contains("subagent"))
}

///|
test "resolve_child_mode applies the live parent posture" {
  let model = @tk.ScriptedModel([])
  let router = @llm.RouterModelPort(
    slots=[subagent_test_slot("test/a", model as &@posoco.ModelPort)],
    default_slot_id="test/a",
  ) catch {
    _ => abort("test router composition failed")
  }
  let mut mode = @permission.Yolo
  let child = subagent_test_composer(router, parent_mode=() => mode)
  assert_eq(
    child.resolve_child_mode(@permission.WorkspaceWrite),
    @permission.Yolo,
  )
  assert_eq(
    child.resolve_child_mode(@permission.ReadOnly),
    @permission.ReadOnly,
  )
  mode = @permission.WorkspaceWrite
  assert_eq(
    child.resolve_child_mode(@permission.WorkspaceWrite),
    @permission.WorkspaceWrite,
  )
}

///|
test "subagent settings accepts UTF-8 BOM and CRLF" {
  let (config, kinds) = @cetas_core.subagent_settings_from_json(
    "\uFEFF{\r\n\"subagent\": {\"default_model\": \"test/model\"}\r\n}",
  )
  assert_eq(config.default_model, Some("test/model"))
  assert_eq(kinds.length(), 0)
}

///|
test "subagent settings still rejects malformed BOM JSON and invalid schemas" {
  for
    (text, expected) in [
      ("\uFEFF{broken", "is not valid JSON: "),
      ("\uFEFF[]", "must be an object"),
      ("\uFEFF{\"subagent\":42}", "settings.subagent:"),
    ] {
    try @cetas_core.subagent_settings_from_json(text) catch {
      error => {
        assert_true(error.to_string().contains("cetas.subagent"))
        assert_true(error.to_string().contains(expected))
      }
    } noraise {
      _ => fail("expected invalid subagent settings to fail")
    }
  }
}

///|
fn subagent_test_durable_store(
  root : String,
) -> @cetas_core.CetasChildSessionStore {
  @cetas_core.CetasChildSessionStore::new(
    durable=Some(@fs_session.JsonlSessionStore(root) as &@posoco.SessionPort),
  )
}

///|
async test "durable child session store survives a new store instance and clears" {
  let directory = @board_fixtures.temporary_directory()
  defer @board_fixtures.cleanup(directory)
  let root = directory + "/sessions"
  let id = "ticket-durable"
  let store = subagent_test_durable_store(root)
  let session : @posoco.Session = {
    messages: [@tk.tk_user_msg("hello")],
    metadata: Map::from_array([("ticket", Json::string("t1"))]),
  }
  @posoco.SessionPort::save(store, id, session) catch {
    error => fail("durable save failed: " + error.to_string())
  }
  let reopened = subagent_test_durable_store(root)
  let loaded = @posoco.SessionPort::load(reopened, id) catch {
    error => fail("durable load failed: " + error.to_string())
  }
  assert_eq(loaded.messages.length(), 1)
  assert_eq(loaded.metadata.get("ticket"), Some(Json::string("t1")))
  reopened.clear_session(id) catch {
    error => fail("durable clear failed: " + error.to_string())
  }
  let cleared = @posoco.SessionPort::load(reopened, id) catch {
    error => fail("durable reload failed: " + error.to_string())
  }
  assert_eq(cleared.messages.length(), 0)
  assert_eq(cleared.metadata, session.metadata)
}

///|
async test "child checkpoints append messages and persist metadata together" {
  let directory = @board_fixtures.temporary_directory()
  defer @board_fixtures.cleanup(directory)
  let root = directory + "/sessions"
  let durable = subagent_test_durable_store(root)
  let memory = @cetas_core.CetasChildSessionStore::new()
  let id = "ticket-checkpoint"
  let first = @tk.tk_user_msg("first")
  let second = @tk.tk_user_msg("second")
  for store in [durable, memory] {
    let port : &@posoco.SessionPort = store
    port.checkpoint(id, {
      from_index: 0,
      messages: [first],
      metadata: Some({ "ticket": Json::string("t1") }),
    })
    port.checkpoint(id, { from_index: 1, messages: [second], metadata: None, })
  }
  for store in [subagent_test_durable_store(root), memory] {
    let loaded = @posoco.SessionPort::load(store, id)
    assert_eq(loaded.messages, [first, second])
    assert_eq(loaded.metadata.get("ticket"), Some(Json::string("t1")))
    let port : &@posoco.SessionPort = store
    port.checkpoint(id, {
      from_index: 2,
      messages: [],
      metadata: Some(Map([])),
    })
    let updated = @posoco.SessionPort::load(store, id)
    assert_eq(updated.messages, [first, second])
    assert_eq(updated.metadata.get("ticket"), None)
  }
}

///|
async test "peer delegate runs a read-only child and bounds the summary" {
  let builder = StringBuilder()
  for _ in 0..<4100 {
    builder.write_string("0123456789")
  }
  let long_summary = builder.to_string()
  assert_true(long_summary.length() > @cetas_core.PEER_DELEGATE_MAX_OUTPUT)
  let model = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response(long_summary)),
  ])
  let router = @llm.RouterModelPort(
    slots=[subagent_test_slot("test/a", model as &@posoco.ModelPort)],
    default_slot_id="test/a",
  )
  let fs = @workspace.JsWorkspaceFs()
  let surface = build_cetas_subagents(
    parent_manager=Providers(router),
    parent_mode=() => @permission.ReadOnly,
    ctx={ fs, cwd: ".", home: ".", },
  )
  let result = surface.delegate.run("summarize the workspace", 5000)
  match result {
    Ok(text) => {
      assert_true(text.has_suffix("…(truncated)"))
      assert_true(text.length() <= @cetas_core.PEER_DELEGATE_MAX_OUTPUT + 32)
    }
    Err(reason) => fail("peer delegate failed: " + reason)
  }
  assert_eq(model.received_tools.length(), 1)
  let names = model.received_tools[0].map(fn(def) { def.name.to_string() })
  assert_eq(names, ["read", "grep", "glob"])
  assert_false(names.contains("write"))
  assert_false(names.contains("bash"))
}
