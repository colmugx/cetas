///|
/// Registry of UI requests waiting on the browser. The WS handler resolves
/// entries by request id; ask-coroutines block on their one-shot queue.
struct UiRegistry {
  mut next_id : Int32
  pending : Map[String, @aqueue.Queue[String]]
  /// Owning session for each pending request; never trust caller-supplied IDs.
  pending_sessions : Map[String, String]
}

///|
fn UiRegistry::new() -> UiRegistry {
  { next_id: 1, pending: Map([]), pending_sessions: Map([]), }
}

///|
fn UiRegistry::register(
  self : UiRegistry,
  session_id~ : String = "",
) -> (String, @aqueue.Queue[String]) {
  let id = "u-" + self.next_id.to_string()
  self.next_id += 1
  let queue : @aqueue.Queue[String] = Queue(kind=Blocking(1))
  self.pending[id] = queue
  self.pending_sessions[id] = session_id
  (id, queue)
}

///|
fn UiRegistry::resolve(
  self : UiRegistry,
  request_id : String,
  response : String,
) -> Unit {
  match self.pending.get(request_id) {
    Some(queue) => {
      self.pending.remove(request_id)
      self.pending_sessions.remove(request_id)
      ignore(queue.try_put(response) catch { _ => false })
    }
    None => ()
  }
}

///|
/// If a waiting task is cancelled before any host reply arrives, do not keep
/// its one-shot queue in the registry. A late response to that id must never
/// wake a different request.
fn UiRegistry::forget(self : UiRegistry, request_id : String) -> Unit {
  self.pending.remove(request_id)
  self.pending_sessions.remove(request_id)
}

///|
/// A request must still be pending and must belong to the selected session.
fn UiRegistry::belongs_to(
  self : UiRegistry,
  request_id : String,
  session_id : String,
) -> Bool {
  self.pending.contains(request_id) &&
  self.pending_sessions.get(request_id) == Some(session_id)
}

///|
fn UiRegistry::has_session(self : UiRegistry, id : String) -> Bool {
  for _, session in self.pending_sessions {
    if session == id {
      return true
    }
  }
  false
}

///|
/// Fail-closed shutdown: every pending approval, OAuth question and input
/// coroutine must be resumed before the hosting TaskGroup is drained. Never
/// leave a Posoco coroutine waiting for a terminal that has already exited.
fn UiRegistry::cancel_all(self : UiRegistry) -> Unit {
  let ids : Array[String] = []
  for id, _ in self.pending {
    ids.push(id)
  }
  for id in ids {
    self.resolve(id, "{\"cancelled\":true}")
  }
}

///|
pub fn ConsoleRuntime::cancel_pending_ui(self : ConsoleRuntime) -> Unit {
  self.ui_registry.cancel_all()
}

///|
/// The web host's UiPort: renders nothing itself, bridges `UiRequest` to the
/// browser over the event hub and suspends the ask-coroutine on a one-shot
/// queue until the WS response lands.
priv struct HubUiPort {
  hub : EventHub
  session_id : String
  registry : UiRegistry
  secret_inputs : Bool
  /// Explicit opt-in for the native terminal host: the unflattened `UiRender`
  /// shape on `ui.render`, and traceable response-decode diagnostics. Off
  /// keeps the flattened web frame unchanged.
  native_ui : Bool
}

///|
fn HubUiPort::new(
  hub : EventHub,
  registry : UiRegistry,
  session_id : String,
  native_ui~ : Bool = false,
) -> HubUiPort {
  { hub, session_id, registry, secret_inputs: false, native_ui, }
}

///|
/// Authentication owns a separate UiPort; its Input requests are credentials
/// while ordinary Agent/extension Input requests remain visible.
fn HubUiPort::new_secret(
  hub : EventHub,
  registry : UiRegistry,
  session_id : String,
  native_ui~ : Bool = false,
) -> HubUiPort {
  { hub, session_id, registry, secret_inputs: true, native_ui, }
}

///|
impl @posoco.UiPort for HubUiPort with fn ui_descriptor(_self : HubUiPort) -> @posoco.UiDescriptor {
  @posoco.UiDescriptor::empty()
}

///|
impl @posoco.UiPort for HubUiPort with fn render(
  self : HubUiPort,
  render : @posoco.UiRender,
) -> Unit {
  let entries : Array[Json] = match render.body {
    @posoco.UiBody::Entries(items) => {
      let list : Array[Json] = []
      for item in items {
        list.push(
          Json::object(
            Map::from_array([
              ("key", Json::string(item.key)),
              ("value", Json::string(item.value)),
              (
                "color",
                match item.color {
                  Some(color) => Json::string(color)
                  None => Json::null()
                },
              ),
            ]),
          ),
        )
      }
      list
    }
    _ => []
  }
  // Text and Lines bodies carry the payload for the non-statusbar slots (a
  // notice's message, provider-auth URLs and device codes); the host decides
  // how to present them.
  let lines : Array[Json] = match render.body {
    @posoco.UiBody::Lines(items) => {
      let list : Array[Json] = []
      for item in items {
        list.push(Json::string(item))
      }
      list
    }
    _ => []
  }
  let text : Json = match render.body {
    @posoco.UiBody::Text(value) => Json::string(value)
    _ => Json::null()
  }
  let extra : Array[(String, Json)] = [
    ("key", Json::string(render.key)),
    ("slot", Json::string(@debug.to_string(render.slot))),
    (
      "title",
      match render.title {
        Some(title) => Json::string(title)
        None => Json::null()
      },
    ),
    ("entries", Json::array(entries)),
    ("text", text),
    ("lines", Json::array(lines)),
  ]
  if self.native_ui {
    // Additive: the flat fields above stay byte-identical for existing
    // consumers, while the terminal reads the real body/ttl shape.
    extra.push(("render", native_ui_render_json(render)))
  }
  self.hub.emit(self.session_id, "", "ui.render", extra~)
}

///|
/// Tell the terminal that this exact request no longer needs an answer.
/// The UI matches ids, so a delayed close cannot dismiss the next question.
fn HubUiPort::retire_request(self : HubUiPort, request_id : String) -> Unit {
  self.registry.forget(request_id)
  self.hub.emit(self.session_id, "", "ui.dismiss", extra=[
    ("request_id", Json::string(request_id)),
  ])
}

///|
impl @posoco.UiPort for HubUiPort with fn request(
  self : HubUiPort,
  request : @posoco.UiRequest,
) -> @posoco.UiResponse raise {
  let (request_id, queue) = self.registry.register(session_id=self.session_id)
  // Cancellation can unwind a suspended queue.get without executing its
  // catch branch. Synchronous defer is the only common retirement path.
  defer self.retire_request(request_id)
  let kind : String = match request {
    @posoco.UiRequest::Input(..) =>
      if self.secret_inputs {
        "secret"
      } else {
        "input"
      }
    @posoco.UiRequest::Confirm(..) => "confirm"
    @posoco.UiRequest::Select(..) => "select"
  }
  let extra : Array[(String, Json)] = [
    ("request_id", Json::string(request_id)),
    ("kind", Json::string(kind)),
  ]
  match request {
    @posoco.UiRequest::Input(prompt~, default~) => {
      extra.push(("prompt", Json::string(prompt)))
      // Even a future credential provider passing a default must not leak
      // that value through the EventHub trace or PTY protocol.
      let default_json = if self.secret_inputs {
        Json::null()
      } else {
        match default {
          Some(value) => Json::string(value)
          None => Json::null()
        }
      }
      extra.push(("default", default_json))
    }
    @posoco.UiRequest::Confirm(prompt~) =>
      extra.push(("prompt", Json::string(prompt)))
    @posoco.UiRequest::Select(prompt~, options~, default~) => {
      extra.push(("prompt", Json::string(prompt)))
      let option_json : Array[Json] = []
      for option in options {
        option_json.push(Json::string(option))
      }
      extra.push(("options", Json::array(option_json)))
      extra.push(
        (
          "default",
          match default {
            Some(index) => Json::number(index.to_double())
            None => Json::null()
          },
        ),
      )
    }
  }
  self.hub.emit(self.session_id, "", "ui.request", extra~)
  let raw = queue.get() catch { _ => return @posoco.UiResponse::Cancelled }
  let (response, decode_error) = ui_response_decoded(request, raw)
  match decode_error {
    Some(reason) =>
      if self.native_ui {
        // A malformed host reply used to fail closed silently. Natively it
        // leaves one bounded diagnostic; `reason` is a fixed label, never the
        // reply text, so a bad secret answer cannot reach the event trace.
        self.hub.emit(self.session_id, "", "ui.response_error", extra=[
          ("request_id", Json::string(request_id)),
          ("kind", Json::string(kind)),
          ("reason", Json::string(reason)),
        ])
      }
    None => ()
  }
  response
}

///|
/// Reject replies for a different prompt kind or an invalid option index.
/// When a stale/incorrect UI message reaches a suspended approval coroutine,
/// the only safe result is Cancelled (upstream maps this to Deny).
///
/// The second component is a bounded decode-error label (`None` = valid
/// answer, including a host that dismissed the prompt). It never carries any
/// of the reply text: a malformed credential answer must not leak.
fn ui_response_decoded(
  request : @posoco.UiRequest,
  raw : String,
) -> (@posoco.UiResponse, String?) {
  let parsed = @json.parse(raw) catch {
    _ => return (@posoco.UiResponse::Cancelled, Some("invalid_json"))
  }
  let fields = match parsed {
    Json::Object(fields) => fields
    _ => return (@posoco.UiResponse::Cancelled, Some("not_an_object"))
  }
  if fields.get("cancelled") is Some(Json::True) {
    // An explicit dismissal is a valid answer, not a decode failure.
    return (@posoco.UiResponse::Cancelled, None)
  }
  match request {
    @posoco.UiRequest::Input(..) =>
      match fields.get("text") {
        Some(Json::String(value)) => (@posoco.UiResponse::Text(value), None)
        Some(_) => (@posoco.UiResponse::Cancelled, Some("text_not_string"))
        None => (@posoco.UiResponse::Cancelled, Some("text_missing"))
      }
    @posoco.UiRequest::Confirm(..) =>
      if fields.get("yes") is Some(Json::True) {
        (@posoco.UiResponse::Yes, None)
      } else if fields.get("no") is Some(Json::False) {
        (@posoco.UiResponse::No, None)
      } else if fields.get("yes") is Some(_) || fields.get("no") is Some(_) {
        (@posoco.UiResponse::Cancelled, Some("confirm_not_boolean"))
      } else {
        (@posoco.UiResponse::Cancelled, Some("confirm_field_missing"))
      }
    @posoco.UiRequest::Select(options~, ..) =>
      match fields.get("selected") {
        Some(Json::Number(index, ..)) => {
          let choice = index.to_int()
          if index != index.floor() {
            (@posoco.UiResponse::Cancelled, Some("selected_not_integer"))
          } else if choice >= 0 &&
            choice < options.length() &&
            choice.to_double() == index {
            (@posoco.UiResponse::Selected(choice), None)
          } else {
            (@posoco.UiResponse::Cancelled, Some("selected_out_of_range"))
          }
        }
        Some(_) => (@posoco.UiResponse::Cancelled, Some("selected_not_number"))
        None => (@posoco.UiResponse::Cancelled, Some("selected_missing"))
      }
  }
}

///|
/// Seed the harness counters so the statusbar shows them from the start;
/// the observer publishes updates as turns run.
fn seed_status(events : @posoco.Events?) -> Unit {
  match events {
    Some(events) => {
      ignore(
        events.publish(
          @kit_events.StatusChanged(
            @kit_events.Register(
              segment="turns",
              label=Some("turns"),
              priority=30,
              value=Some("0"),
              color=None,
            ),
          ),
        ),
      )
      ignore(
        events.publish(
          @kit_events.StatusChanged(
            @kit_events.Register(
              segment="steps",
              label=Some("steps"),
              priority=31,
              value=Some("0"),
              color=None,
            ),
          ),
        ),
      )
    }
    None => ()
  }
}
