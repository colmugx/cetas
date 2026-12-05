// run_prompt: the `images~` parameter must land as Image blocks appended
// after the prompt Text block, so hosts can attach `@path`-resolved images
// without any host-side message surgery.

///|
fn run_prompt_test_agent(
  model : @tk.ScriptedModel,
  store : @tk.RecordingSessionPort,
) -> @posoco.Agent raise {
  @posoco.Agent(
    exts=[
      @tk.ManifestOnly::ManifestOnly(
        @posoco.ExtensionManifest(
          id="model",
          models=[model as &@posoco.ModelPort],
          sessions=[store as &@posoco.SessionPort],
        ),
      ),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(2)),
    events=@posoco.EventSystem(),
  )
}

///|
async test "run_prompt appends image blocks after the prompt text" {
  let model = @tk.ScriptedModel([
    @tk.ScriptedModelStep::Respond(@tk.tk_stop_response("ok")),
  ])
  let store = @tk.RecordingSessionPort::RecordingSessionPort()
  let agent = run_prompt_test_agent(model, store)
  let image : @posoco.Content = @posoco.Content::Image(
    media_type="image/png",
    data="aW1hZ2UtYnl0ZXM=",
  )
  let reply = run_prompt(agent, "what is @shot.png", "s1", images=[image])
  inspect(reply, content="ok\n")
  assert_true(model.received_messages.length() > 0)
  let msgs = model.received_messages[0]
  let mut user_seen = false
  for msg in msgs {
    match msg {
      @posoco.Message::UserMessage(content~) => {
        user_seen = true
        match content {
          [@posoco.Content::Text(t), @posoco.Content::Image(media_type~, data~)] => {
            inspect(t, content="what is @shot.png")
            inspect(media_type, content="image/png")
            inspect(data, content="aW1hZ2UtYnl0ZXM=")
          }
          _ => fail("user message should be [Text, Image]")
        }
      }
      _ => ()
    }
  }
  assert_true(user_seen)
}

///|
test "default_agent_config sets a bounded memory inbound timeout" {
  let cfg = default_agent_config()
  debug_inspect(cfg.memory_inbound_timeout_ms, content="Some(1500)")
}
