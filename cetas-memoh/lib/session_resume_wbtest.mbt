///|
test "a minted session id is exactly what resume accepts" {
  let id = mint_memoh_session_id()
  assert_true(id.has_prefix("cetas-memoh-"))
  match validate_resume_session_id(id) {
    Ok(_) => ()
    Err(reason) => fail("minted id rejected: " + reason)
  }
}

///|
test "same-millisecond successors stay distinct and resumable" {
  let first = mint_memoh_session_id()
  let second = mint_memoh_session_id()
  assert_true(first != second)
  assert_true(validate_resume_session_id(first) is Ok(_))
  assert_true(validate_resume_session_id(second) is Ok(_))
}

///|
test "resume rejects ids this runtime never minted" {
  // Memoh stores whatever `session/new` answered, so a foreign id means the
  // host is replaying another agent's state; creating a session for it would
  // silently paper over that.
  for foreign in ["", "sess_abc", "cetas-memoh", "other-memoh-123"] {
    match validate_resume_session_id(foreign) {
      Ok(_) => fail("foreign id accepted: " + foreign)
      Err(_) => ()
    }
  }
}

///|
test "resume accepts a stored id shape after a process restart" {
  match validate_resume_session_id("cetas-memoh-1767225600000-3") {
    Ok(_) => ()
    Err(reason) => fail("stored id rejected: " + reason)
  }
}

///|
struct RecordingModelPort {
  seen_messages : Array[Array[@posoco.Message]]
}

///|
pub impl @posoco.ModelPort for RecordingModelPort with fn chat(
  self : RecordingModelPort,
  _scope : @posoco.InvocationScope,
  messages : ArrayView[@posoco.Message],
  _tools : Array[@posoco.ToolDef],
  _options : @posoco.ChatOptions,
  _stream : @posoco.StreamMode,
) -> @posoco.ModelCallResult raise @posoco.ModelError {
  let snapshot : Array[@posoco.Message] = []
  for msg in messages {
    snapshot.push(msg)
  }
  self.seen_messages.push(snapshot)
  let turn_no = self.seen_messages.length()
  {
    completion: @posoco.Completion(
      content=[@posoco.Content::Text("reply-" + turn_no.to_string())],
      tool_calls=[],
      reasoning=None,
      finish_reason=@posoco.FinishReason::Stop,
      usage=None,
    ),
    processed_messages: [],
  }
}

///|
pub impl @posoco.ModelPort for RecordingModelPort with fn compact(
  _self : RecordingModelPort,
  _scope : @posoco.InvocationScope,
  _messages : ArrayView[@posoco.Message],
  _tools : Array[@posoco.ToolDef],
  _options : @posoco.ChatOptions,
  _trigger : @posoco.CompactTrigger,
) -> @posoco.CompactResult raise @posoco.ModelError {
  raise @posoco.ModelError::ResponseParse("compact unused")
}

///|
pub impl @posoco.ModelPort for RecordingModelPort with fn provider_config(
  _self : RecordingModelPort,
) -> @posoco.ProviderConfig {
  @posoco.ProviderConfig::ProviderConfig(reasoning_effort_values=["low", "high"])
}

///|
pub extend RecordingModelPort with @posoco.ModelPort::{
  provider_config,
  chat,
  compact,
}

///|
fn recording_slot(
  id : String,
  port : &@posoco.ModelPort,
  context_window : Int32,
  effort : String,
) -> @llm.ModelSlot {
  @llm.ModelSlot::ModelSlot(
    id~,
    label=id,
    provider_id="test",
    model_id=id,
    port~,
    thinking_efforts=["low", "high"],
    context_window=Some(context_window),
    default_effort=Some(effort),
    rebuild_on_effort=Some(next_effort => {
      recording_slot(id, port, context_window, next_effort)
    }),
  )
}

///|
fn recording_catalog(port : &@posoco.ModelPort) -> @llm.ProviderModelCatalog {
  @llm.ProviderModelCatalog::ProviderModelCatalog(provider_id="test", slots=[
    recording_slot("test/a", port, 128000, "low"),
    recording_slot("test/b", port, 256000, "low"),
  ]) catch {
    _ => abort("test catalog must be valid")
  }
}

///|
fn prompt_with_turn_context(
  user_text : String,
  context_text : String,
) -> Array[@acp.ContentBlock] {
  [
    @acp.ContentBlock::Text({
      annotations: Omitted,
      text: user_text,
      meta: Omitted,
    }),
    @acp.ContentBlock::Resource({
      annotations: Omitted,
      resource: @acp.EmbeddedResourceResource::Text({
        mime_type: Value("text/markdown"),
        text: context_text,
        uri: "memoh://context/current-turn",
        meta: Omitted,
      }),
      meta: Omitted,
    }),
  ]
}

///|
async test "multi-turn history and model selection persist across session/resume without duplicating memoh-context" {
  @async.with_task_group(group => {
    let home = "/tmp/cetas-memoh-resume-test-" + @async.now().to_string()
    let recorder = RecordingModelPort::{ seen_messages: [], }
    let catalog = recording_catalog(recorder as &@posoco.ModelPort)
    let host1 = gate_host_with_home(group, catalog, home)
    let context = gate_context()
    let created = host1.handle_new_session(context, {
      cwd: "/",
      additional_directories: Omitted,
      mcp_servers: [],
      meta: Omitted,
    })
    let session_id = created.session_id

    let _ = host1.handle_prompt(context, {
      session_id,
      prompt: prompt_with_turn_context("turn one question", "# context turn 1"),
      meta: Omitted,
    })
    assert_eq(recorder.seen_messages.length(), 1)

    // Switch model and effort on host1, then simulate a process restart by
    // creating host2 pointed at the same home directory and calling
    // handle_resume_session.
    let _ = host1.handle_set_config_option(context, {
      session_id,
      config_id: "model",
      value: @acp.SessionConfigValue::ValueId("test/b"),
      meta: Omitted,
    })
    let _ = host1.handle_set_config_option(context, {
      session_id,
      config_id: "effort",
      value: @acp.SessionConfigValue::ValueId("high"),
      meta: Omitted,
    })
    host1.shutdown()

    let host2 = gate_host_with_home(group, catalog, home)
    let _resumed = host2.handle_resume_session(context, {
      session_id,
      cwd: "/",
      additional_directories: Omitted,
      mcp_servers: Omitted,
      meta: Omitted,
    })
    match host2.sessions.get(session_id) {
      Some(resumed_session) => {
        assert_eq(resumed_session.router.active_slot_id(), "test/b")
        assert_eq(resumed_session.router.active_effort(), Some("high"))
      }
      None => fail("resumed session missing on host2")
    }

    let _ = host2.handle_prompt(context, {
      session_id,
      prompt: prompt_with_turn_context("turn two follow-up", "# context turn 2"),
      meta: Omitted,
    })
    assert_eq(recorder.seen_messages.length(), 2)
    let turn2_messages = recorder.seen_messages[1]
    let mut memoh_context_count = 0
    let mut saw_turn1_user = false
    let mut saw_turn1_reply = false
    let mut saw_turn2_user = false
    for msg in turn2_messages {
      if is_memoh_context_message(msg) {
        memoh_context_count += 1
      }
      match msg {
        @posoco.Message::UserMessage(content~) =>
          for part in content {
            if part is @posoco.Content::Text(t) {
              if t == "turn one question" {
                saw_turn1_user = true
              }
              if t == "turn two follow-up" {
                saw_turn2_user = true
              }
            }
          }
        @posoco.Message::AssistantMessage(content~, ..) =>
          for part in content {
            if part is @posoco.Content::Text(t) && t == "reply-1" {
              saw_turn1_reply = true
            }
          }
        _ => ()
      }
    }
    assert_eq(memoh_context_count, 1)
    assert_true(saw_turn1_user)
    assert_true(saw_turn1_reply)
    assert_true(saw_turn2_user)
    host2.shutdown()
  })
}
