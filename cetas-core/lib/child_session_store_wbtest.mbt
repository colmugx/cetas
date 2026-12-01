///|
async test "child session stores isolate transcripts and checkpoint metadata" {
  let backend = @tk.RecordingSessionPort::RecordingSessionPort()
  let durable = CetasChildSessionStore::new(durable=Some(backend))
  let memory = CetasChildSessionStore::new()
  let first = @tk.tk_user_msg("first")
  let second = @tk.tk_user_msg("second")
  for store in [memory, durable] {
    let port : &@posoco.SessionPort = store
    let metadata : Map[String, Json] = { "ticket": Json::string("t1") }
    port.checkpoint("child", {
      from_index: 0,
      messages: [first],
      metadata: Some(metadata),
    })
    metadata.clear()
    port.checkpoint("child", {
      from_index: 1,
      messages: [second],
      metadata: None,
    })
    let snapshot = port.load("child")
    assert_eq(snapshot.messages, [first, second])
    assert_eq(snapshot.metadata.get("ticket"), Some(Json::string("t1")))
    snapshot.messages.clear()
    snapshot.metadata.clear()
    assert_eq(port.load("child").messages, [first, second])
    assert_true(port.load("other-child").messages.is_empty())
  }
  let reopened = CetasChildSessionStore::new(durable=Some(backend))
  assert_eq(reopened.load("child").messages, [first, second])
  reopened.clear_session("child")
  assert_true(durable.load("child").messages.is_empty())
  assert_eq(
    durable.load("child").metadata.get("ticket"),
    Some(Json::string("t1")),
  )
  assert_eq(memory.load("child").messages, [first, second])
  memory.clear_session("child")
  assert_true(memory.load("child").messages.is_empty())
}
