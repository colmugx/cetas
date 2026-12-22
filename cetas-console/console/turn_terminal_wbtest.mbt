///|
/// Regression tests verifying that `ConsoleObserver` emits terminal wire
/// events (`turn.completed`, `turn.failed`, `turn.cancelled`) and an
/// authoritative `session.snapshot(busy=false)` for autonomous turns
/// (e.g. wakeup or rate-limit resume) without duplicating terminals for
/// host-initiated turns.
test "autonomous turn emits turn.completed and idle snapshot" {
  let hub = EventHub::new()
  let frames : Array[String] = []
  hub.attach(fn(line) { frames.push(line) })
  let observer = ConsoleObserver::new(
    hub,
    None,
    "sess-auto",
    "cetas-web/0.1",
    native_ui=true,
  )
  observer.set_autonomous_settled_hook(fn() {
    observer.emit_snapshot("gpt-5", "medium", "/tmp/ws", false, "ask")
  })
  let obs = observer as &@posoco.Observer
  obs.on_event(None, @posoco.TurnEvent::TurnStarted)
  obs.on_event(
    None,
    @posoco.TurnEvent::StreamChunkReceived(
      chunk=@posoco.StreamChunk::TextDelta(token="resumed "),
    ),
  )
  obs.on_event(
    None,
    @posoco.TurnEvent::StreamChunkReceived(
      chunk=@posoco.StreamChunk::TextDelta(token="reply"),
    ),
  )
  obs.on_event(None, @posoco.TurnEvent::TurnCompleted)
  let types : Array[String] = []
  let mut completed_text = ""
  let mut snapshot_busy : Bool? = None
  for raw in frames {
    let json = @json.parse(raw)
    guard json is Object(obj) else { continue }
    if obj.get("type") is Some(String(t)) {
      types.push(t)
      if t == "turn.completed" && obj.get("text") is Some(String(txt)) {
        completed_text = txt
      }
      if t == "session.snapshot" && obj.get("busy") is Some(True) {
        snapshot_busy = Some(true)
      } else if t == "session.snapshot" && obj.get("busy") is Some(False) {
        snapshot_busy = Some(false)
      }
    }
  }
  inspect(
    types.join(","),
    content="turn.started,assistant.text_delta,assistant.text_delta,turn.completed,session.snapshot",
  )
  inspect(completed_text, content="resumed reply")
  inspect(snapshot_busy == Some(false), content="true")
}

///|
test "autonomous turn failure and cancellation emit terminals and idle snapshot" {
  let hub = EventHub::new()
  let frames : Array[String] = []
  hub.attach(fn(line) { frames.push(line) })
  let observer = ConsoleObserver::new(
    hub,
    None,
    "sess-auto-2",
    "cetas-web/0.1",
    native_ui=true,
  )
  observer.set_autonomous_settled_hook(fn() {
    observer.emit_snapshot("gpt-5", "medium", "/tmp/ws", false, "ask")
  })
  let obs = observer as &@posoco.Observer
  obs.on_event(None, @posoco.TurnEvent::TurnStarted)
  obs.on_event(None, @posoco.TurnEvent::TurnFailed("upstream 502"))
  obs.on_event(None, @posoco.TurnEvent::TurnStarted)
  obs.on_event(None, @posoco.TurnEvent::TurnCancelled)
  let types : Array[String] = []
  for raw in frames {
    let json = @json.parse(raw)
    guard json is Object(obj) else { continue }
    if obj.get("type") is Some(String(t)) {
      types.push(t)
    }
  }
  inspect(
    types.join(","),
    content="turn.started,turn.failed,session.snapshot,turn.started,turn.cancelled,session.snapshot",
  )
}

///|
test "host-initiated turn does not emit duplicate turn.completed" {
  let hub = EventHub::new()
  let frames : Array[String] = []
  hub.attach(fn(line) { frames.push(line) })
  let observer = ConsoleObserver::new(
    hub,
    None,
    "sess-host",
    "cetas-web/0.1",
    native_ui=true,
  )
  let mut auto_hook_calls = 0
  observer.set_autonomous_settled_hook(fn() { auto_hook_calls += 1 })
  observer.begin_turn("t-1")
  let obs = observer as &@posoco.Observer
  obs.on_event(None, @posoco.TurnEvent::TurnStarted)
  obs.on_event(
    None,
    @posoco.TurnEvent::StreamChunkReceived(
      chunk=@posoco.StreamChunk::TextDelta(token="hello"),
    ),
  )
  obs.on_event(None, @posoco.TurnEvent::TurnCompleted)
  observer.finish_host_turn(Ok("hello"))
  let mut completed_count = 0
  for raw in frames {
    let json = @json.parse(raw)
    guard json is Object(obj) else { continue }
    if obj.get("type") is Some(String("turn.completed")) {
      completed_count += 1
    }
  }
  inspect(completed_count, content="1")
  inspect(auto_hook_calls, content="0")
}
