///|
fn test_child_spec() -> @subagent.ChildSpec {
  {
    task: "Inspect the workspace",
    kind_name: "explore",
    session_id: "child",
    resuming: false,
    tools: None,
    skills: None,
    mode: @permission.ReadOnly,
    system_prompt: "Child instructions",
    slot: "test/model",
    effort: Some("high"),
    context_files: true,
    observers: [],
  }
}

///|
async test "shared child composition uses the child spec and optional context" {
  let model = @tk.ScriptedModel([
    Respond(@tk.tk_stop_response("ok")),
    Respond(@tk.tk_stop_response("ok without context")),
  ])
  let fs = FakeFs::FakeFs()
  fs.files["/repo/AGENTS.md"] = "Project-only instructions"
  let posture = Ref(@permission.WorkspaceWrite)
  let selections : Array[(String, String?)] = []
  let faces : Array[Array[String]] = []
  let question_faces : Array[Bool] = []
  let skills : Array[Array[String]] = []
  let observer = @tk.RecordingObserver::RecordingObserver()
  let store = CetasChildSessionStore::new()
  let composer = CetasChildComposer::new(
    model_fork=fn(slot, effort) {
      selections.push((slot, effort))
      @tk.tk_ext(id="model", model=Some(model))
    },
    parent_mode=fn() { posture.val },
    child_store=Some(store),
    question=Some(@subagent.QuestionBroker::QuestionBroker().channel()),
    context_fs=fs,
    cwd="/repo",
    home="/home/test",
    default_tools=["read", "ask_question"],
    build_tools=fn(names, question) {
      faces.push(names)
      question_faces.push(question is Some(_))
      []
    },
    build_skills=requested => {
      skills.push(requested)
      None
    },
  )
  assert_eq(
    composer.resolve_child_mode(@permission.WorkspaceWrite),
    @permission.WorkspaceWrite,
  )
  posture.val = @permission.Yolo
  assert_eq(
    composer.resolve_child_mode(@permission.WorkspaceWrite),
    @permission.Yolo,
  )
  assert_eq(
    composer.resolve_child_mode(@permission.ReadOnly),
    @permission.ReadOnly,
  )

  let spec = test_child_spec()
  let agent = @subagent.ChildComposer::compose(composer, {
    ..spec,
    skills: Some(["review"]),
    observers: [observer as &@posoco.Observer],
  })
  ignore(run_prompt(agent, spec.task, spec.session_id))
  let resumed = @subagent.ChildComposer::compose(composer, {
    ..spec,
    resuming: true,
    context_files: false,
    tools: Some([]),
  })
  ignore(run_prompt(resumed, "Continue", spec.session_id))

  assert_eq(selections, [(spec.slot, spec.effort), (spec.slot, spec.effort)])
  assert_eq(faces, [["read", "ask_question"], []])
  assert_eq(question_faces, [true, false])
  assert_eq(skills, [["review"]])
  assert_true(
    observer
    .events()
    .any(fn(event) { event is @posoco.TurnEvent::TurnCompleted }),
  )
  let transcript = store.load(spec.session_id).messages
  assert_true(transcript.contains(@tk.tk_user_msg(spec.task)))
  assert_true(transcript.contains(@tk.tk_user_msg("Continue")))
  assert_true(model.received_messages[1].contains(@tk.tk_user_msg(spec.task)))
  for i in 0..<2 {
    guard model.received_messages[i][0]
      is @posoco.Message::SystemMessage(
        content=[@posoco.Content::Text(prompt), ..],
      ) else {
      fail("expected the child's system prompt")
    }
    assert_true(prompt.contains(spec.system_prompt))
    assert_eq(prompt.contains("Project-only instructions"), i == 0)
  }
}

///|
async test "shared surface runs bounded read-only peer tasks through its composer" {
  let model = @tk.ScriptedModel([
    Respond(@tk.tk_stop_response("x".repeat(PEER_DELEGATE_MAX_OUTPUT + 1))),
  ])
  let selections : Array[(String, String?)] = []
  let faces : Array[Array[String]] = []
  let surface = compose_cetas_subagents(
    catalog=@kind.KindCatalog::builtin(),
    config=@subagent_kit.SubagentConfig::defaults(),
    parent_selection=fn() { ("test/parent", Some("high")) },
    build_composer=fn(question) {
      CetasChildComposer::new(
        model_fork=fn(slot, effort) {
          selections.push((slot, effort))
          @tk.tk_ext(id="child-model", model=Some(model))
        },
        parent_mode=fn() { @permission.Yolo },
        question=Some(question),
        context_fs=FakeFs::FakeFs(),
        cwd="/repo",
        home="/home/test",
        default_tools=["write", "ask_question"],
        build_tools=fn(names, _) {
          faces.push(names)
          []
        },
        build_skills=_ => None,
      )
      as &@subagent.ChildComposer
    },
  )
  let tools = surface.extension.manifest().tools[0].list_tools()
  assert_true(tools.any(fn(def) { def.name.to_string() == "subagent" }))
  assert_eq(
    surface.delegate.run("  ", 5000),
    Err("delegated task must not be empty"),
  )
  guard surface.delegate.run("Inspect the workspace", 5000) is Ok(summary) else {
    fail("expected the peer task to complete")
  }
  assert_eq(summary, "x".repeat(PEER_DELEGATE_MAX_OUTPUT) + "\n…(truncated)")
  assert_eq(selections, [("test/parent", None)])
  assert_eq(faces, [["read", "grep", "glob"]])
}

///|
async test "shared parent question endpoint binds child identity and maps timeouts" {
  let broker = @subagent.QuestionBroker::QuestionBroker(answer_timeout_ms=10L)
  let questions : Array[@subagent.QuestionInfo] = []
  broker.on_queued(fn(info) { questions.push(info) })
  let endpoint : &@askquestion.QuestionEndpoint = CetasParentQuestionEndpoint::new(
    channel=broker.channel(),
    child_session="child-session",
  )
  try
    endpoint.request_with_audience(
      origin_call="child-call",
      audience="unused-host-token",
      req=@posoco.UiRequest::Input(prompt="Which file?", default=None),
    )
  catch {
    @askquestion.QuestionError::TimedOut => ()
    _ => fail("expected a typed timeout")
  } noraise {
    _ => fail("expected an unanswered question to time out")
  }
  guard questions is [info] else {
    fail("expected exactly one parent question")
  }
  assert_eq(info.child_session, "child-session")
  assert_eq(info.origin_call, "child-call")
  assert_true(
    info.req is @posoco.UiRequest::Input(prompt="Which file?", default=None),
  )
}
