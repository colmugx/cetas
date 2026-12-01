///|
/// cetas_js.mbt — JS host assembly for cetas-js.
///
/// Composes the provider-owned model router, generic coding-tool features,
/// cetas-core's session store, and JsCallbackObserver into a Posoco Agent.

///|
/// JS callback type: `(eventJson: string) => void`.
/// Public because JsCallbackObserver exposes it in its constructor.
#external
pub type JsCallback

///|
/// JS callback used by provider OAuth polling to observe host cancellation.
#external
pub type JsCancelCheck

///|
extern "js" fn JsCallback::invoke(self : JsCallback, arg : String) -> Unit =
  #| (cb, arg) => cb(arg)

///|
extern "js" fn JsCancelCheck::is_cancelled(self : JsCancelCheck) -> Bool =
  #| (cb) => cb()

///|
/// Observer that forwards every TurnEvent to a registered JS callback,
/// serialised as JSON. The TS side parses and renders.
pub(all) struct JsCallbackObserver {
  callback : JsCallback
}

///|
pub fn JsCallbackObserver::JsCallbackObserver(
  callback : JsCallback,
) -> JsCallbackObserver {
  { callback, }
}

///|
/// Convert a Content block to its JSON wire form: `{type:"text",text}` or
/// `{type:"image",url,mime}`. Image blocks stay intact on the wire even when
/// a renderer chooses not to display them.
fn content_to_json(c : @posoco.Content) -> Json {
  match c {
    @posoco.Content::Text(t) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("text")),
          ("text", Json::string(t)),
        ]),
      )
    @posoco.Content::Image(media_type~, data~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("image")),
          ("url", Json::string(data)),
          ("mime", Json::string(media_type)),
        ]),
      )
  }
}

///|
/// Build the BridgeMessage payload for message_* events. Push model: every
/// field the UI may want is emitted so the TS side can do a full replace on
/// each `message_update`.
fn message_to_json(msg : @posoco.Message) -> Json {
  let (content_blocks, tool_calls, reasoning_str) = match msg {
    AssistantMessage(content~, tool_calls~, reasoning~, ..) => {
      // Read the inner String directly. `Reasoning`'s custom `Show` impl
      // (domain_message.mbt:117) renders only a length summary
      // ("Reasoning(N chars)"), so `r.to_string()` would leak that Debug form
      // to the wire.
      let r = match reasoning {
        Some(r) => Some(r.content)
        None => None
      }
      (content, tool_calls, r)
    }
    UserMessage(content~) | SystemMessage(content~) => (content, [], None)
    ToolMessage(..) => ([], [], None)
  }
  let content_arr : Array[Json] = []
  for c in content_blocks {
    content_arr.push(content_to_json(c))
  }
  let fields : Array[(String, Json)] = [
    ("role", Json::string("assistant")),
    ("content", Json::array(content_arr)),
  ]
  if tool_calls.length() > 0 {
    let tc_arr : Array[Json] = []
    for tc in tool_calls {
      tc_arr.push(
        Json::object(
          Map::from_array([
            ("id", Json::string(tc.call_id.to_string())),
            ("name", Json::string(tc.name.to_string())),
            ("arguments", Json::string(tc.arguments.stringify())),
          ]),
        ),
      )
    }
    fields.push(("toolCalls", Json::array(tc_arr)))
  }
  match reasoning_str {
    Some(r) => fields.push(("reasoning", Json::string(r)))
    None => ()
  }
  Json::object(Map::from_array(fields))
}

///|
/// Usage payload — omit nullish fields so the TS side can rely on absence.
fn usage_to_json(usage : @posoco.Usage?) -> Json {
  match usage {
    None => Json::null()
    Some(u) => {
      let fields : Array[(String, Json)] = []
      match u.input_tokens {
        Some(v) => fields.push(("input_tokens", Json::number(v.to_double())))
        None => ()
      }
      match u.output_tokens {
        Some(v) => fields.push(("output_tokens", Json::number(v.to_double())))
        None => ()
      }
      match u.total_tokens {
        Some(v) => fields.push(("total_tokens", Json::number(v.to_double())))
        None => ()
      }
      match u.cached_input_tokens {
        Some(v) =>
          fields.push(("cached_input_tokens", Json::number(v.to_double())))
        None => ()
      }
      match u.uncached_input_tokens {
        Some(v) =>
          fields.push(("uncached_input_tokens", Json::number(v.to_double())))
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
  }
}

///|
/// Wire tag for a queued-message delivery boundary: `step` means the message
/// was folded in between model steps of the running turn (mid-turn steering),
/// `turn` means it was held for the turn boundary and opens the next turn.
fn message_delivery_tag(delivery : @posoco.MessageDeliveryKind) -> String {
  match delivery {
    Step => "step"
    Turn => "turn"
  }
}

///|
/// Serialise a TurnEvent to a compact JSON string for TS consumption.
///
/// Tag mapping (posoco → cetas-js wire protocol, see src/events.ts):
///   TurnStarted            → turn_started
///   ModelRequestStarted    → model_request_started (per-step request
///                            anchor; carries no payload — timing hosts
///                            stamp arrival, the router treats it as a
///                            no-op until a consumer opts in)
///   TurnCompleted          → turn_completed
///   TurnCancelled          → turn_cancelled (terminal, not an error: soft
///                            cancellation, hard cancellation and shutdown all
///                            report this; without it the TS side waits for a
///                            terminal that never comes)
///   TurnFailed(msg)        → turn_failed { error_message }
///   ToolCallPending        → tool_call_started { tool_call_id, tool_name, args }
///   ToolCallSucceeded      → tool_call_completed { tool_call_id, result,
///                            is_error:false, structured? } (structured only
///                            when the call carries one — reserved `summary`
///                            field convention)
///   ToolCallFailed         → tool_call_completed { tool_call_id, result,
///                            is_error:true [, structured?] }
///   ToolCallRejected       → tool_call_completed { tool_call_id,
///                            result:"not executed", is_error:true }
///   ToolCallAbandoned      → tool_call_completed { tool_call_id,
///                            result:"abandoned", is_error:true }
///   ToolCallApproved / ToolCallStarted → skipped (Json null sentinel —
///                            committed-stream audit nodes; the UI already
///                            rendered tool_call_started from ToolCallPending)
///   ModelResponseReceived  → message_end { message, usage } +
///                            model_invoked { model:"", usage } (so the UI can
///                            surface token counts even when the model name is
///                            unknown to posoco's core)
///   SessionRedirect        → session_redirect { from, to }
///   StreamChunkReceived    → stream_chunk { raw } (UI may accumulate deltas)
///     ToolCallDelta         → tool_args_delta { index, id?, name?, delta? }
///                             (fragments concatenate into the arguments
///                             JSON string; they always precede
///                             tool_call_started, which carries the
///                             authoritative args)
///   StreamChunksDropped(_) → skipped (Json null sentinel — backpressure
///                             bookkeeping, nothing renderable)
///   UserRequestStarted/Finished → skipped (Json null sentinel — presence
///                             signals; the TS host renders the modal via the
///                             UI bridge and consumes no wire tag)
///   MessageApplied         → message_applied { command_id, delivery }
///                            (delivery is "step" | "turn"; the host settles
///                            its queued submission bubble on this receipt,
///                            the message body arrives via session content)
///   MessageUndelivered     → message_undelivered { command_id, delivery,
///                            reason } (the run ended before the queued
///                            message reached the transcript; the bubble
///                            must say so instead of masquerading as sent)
///   Custom                 → custom { source, label, data }
fn turn_event_to_json(event : @posoco.TurnEvent) -> Json {
  let json : Json = match event {
    @posoco.TurnEvent::TurnStarted =>
      Json::object(Map::from_array([("type", Json::string("turn_started"))]))
    @posoco.TurnEvent::ModelRequestStarted =>
      Json::object(
        Map::from_array([("type", Json::string("model_request_started"))]),
      )
    @posoco.TurnEvent::TurnCompleted =>
      Json::object(Map::from_array([("type", Json::string("turn_completed"))]))
    @posoco.TurnEvent::TurnCancelled =>
      Json::object(Map::from_array([("type", Json::string("turn_cancelled"))]))
    @posoco.TurnEvent::TurnFailed(msg) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("turn_failed")),
          ("error_message", Json::string(msg)),
          ("error_kind", Json::string("unknown")),
        ]),
      )
    @posoco.TurnEvent::ToolCallPending(call) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("tool_call_started")),
          ("tool_call_id", Json::string(call.call_id.to_string())),
          ("tool_name", Json::string(call.name.to_string())),
          ("args", call.arguments),
        ]),
      )
    @posoco.TurnEvent::ToolCallSucceeded(
      call~,
      content~,
      structured~,
      attachments~,
    ) => {
      let fields : Array[(String, Json)] = [
        ("type", Json::string("tool_call_completed")),
        ("tool_call_id", Json::string(call.call_id.to_string())),
        ("result", Json::string(content)),
        ("is_error", Json::boolean(false)),
      ]
      match structured {
        Some(s) => fields.push(("structured", s))
        None => ()
      }
      // Media blocks ride as wire images (base64 + mime); the UI renders
      // chips, the transcript text stays payload-free.
      if !attachments.is_empty() {
        let images : Array[Json] = []
        for block in attachments {
          match block {
            @posoco.Content::Image(media_type~, data~) =>
              images.push(
                Json::object(
                  Map::from_array([
                    ("media_type", Json::string(media_type)),
                    ("data", Json::string(data)),
                  ]),
                ),
              )
            @posoco.Content::Text(_) => ()
          }
        }
        if !images.is_empty() {
          fields.push(("images", Json::array(images)))
        }
      }
      Json::object(Map::from_array(fields))
    }
    @posoco.TurnEvent::ToolCallFailed(call~, failure~) => {
      let (result_text, structured) = match failure {
        ReportedError(content~, structured~) => (content, structured)
        Runtime(message~, ..) => (message, None)
      }
      let fields : Array[(String, Json)] = [
        ("type", Json::string("tool_call_completed")),
        ("tool_call_id", Json::string(call.call_id.to_string())),
        ("result", Json::string(result_text)),
        ("is_error", Json::boolean(true)),
      ]
      match structured {
        Some(s) => fields.push(("structured", s))
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
    @posoco.TurnEvent::ToolCallRejected(call~, reason~) => {
      // PTC-only mode folds the nested face into Deferred; a model emitting
      // a remembered name gets the kernel's NotOffered. The rejection reason
      // stays the teaching moment, naming the run_code route to use instead.
      let result = match reason {
        NotOffered =>
          "'\{call.name.to_string()}' is not offered in the current tool view — in PTC-only mode nested tools must be called through run_code (ctx.call(\"\{call.name.to_string()}\", ...))"
        other => "not executed (\{other})"
      }
      Json::object(
        Map::from_array([
          ("type", Json::string("tool_call_completed")),
          ("tool_call_id", Json::string(call.call_id.to_string())),
          ("result", Json::string(result)),
          ("is_error", Json::boolean(true)),
        ]),
      )
    }
    @posoco.TurnEvent::ToolCallAbandoned(call~, ..) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("tool_call_completed")),
          ("tool_call_id", Json::string(call.call_id.to_string())),
          ("result", Json::string("abandoned")),
          ("is_error", Json::boolean(true)),
        ]),
      )
    // ModelResponseReceived is the closest posoco gives us to a "message_end"
    // event: it fires once per non-streaming assistant message with the full
    // Message struct. We emit both `message_end` (for transcript append) and
    // a synthetic `model_invoked` (for token/usage rendering) so the UI has
    // both shapes without a second bridge.
    @posoco.TurnEvent::ModelResponseReceived(message~, usage~) => {
      let msg_json = message_to_json(message)
      let model_invoked = Json::object(
        Map::from_array([
          ("type", Json::string("model_invoked")),
          ("model", Json::string("")),
          ("usage", usage_to_json(usage)),
        ]),
      )
      // Two events from one source: return an array and let the TS callback
      // iterate. The Observer::on_event contract is synchronous string push;
      // the JS callback handles either an object or an array payload.
      Json::array([
        Json::object(
          Map::from_array([
            ("type", Json::string("message_end")),
            ("message", msg_json),
          ]),
        ),
        model_invoked,
      ])
    }
    @posoco.TurnEvent::ToolCallApproved(..) =>
      // Committed-stream audit node (hook chain finalized, consent scope
      // recorded). The UI already rendered tool_call_started from
      // ToolCallPending; nothing new to project.
      Json::null()
    @posoco.TurnEvent::ToolCallStarted(..) =>
      // The wave launch of an already-announced call; skipping avoids a
      // duplicate tool_call_started line.
      Json::null()
    // 0.24.0 message-delivery facts. The queued submission bubble is host
    // state, so the receipt is what settles it: applied flips it to a normal
    // user row, undelivered says the run ended first and the text must be
    // resent. The message body itself still reaches the transcript through
    // session content, never through these events.
    @posoco.TurnEvent::MessageApplied(command_id~, delivery~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("message_applied")),
          ("command_id", Json::string(command_id)),
          ("delivery", Json::string(message_delivery_tag(delivery))),
        ]),
      )
    @posoco.TurnEvent::MessageUndelivered(command_id~, delivery~, reason~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("message_undelivered")),
          ("command_id", Json::string(command_id)),
          ("delivery", Json::string(message_delivery_tag(delivery))),
          ("reason", Json::string(reason)),
        ]),
      )
    @posoco.TurnEvent::SessionRedirect(from~, to~, ..) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("session_redirect")),
          ("from", Json::string(from)),
          ("to", Json::string(to)),
        ]),
      )
    @posoco.TurnEvent::StreamChunkReceived(chunk~) =>
      // The UI accumulates text/reasoning deltas into a draft message. We
      // pass the raw chunk fields through rather than re-stringifying a
      // nested object so the TS side can read them directly.
      match chunk {
        @posoco.StreamChunk::TextDelta(token~) =>
          Json::object(
            Map::from_array([
              ("type", Json::string("stream_chunk")),
              ("raw", Json::string(token)),
              ("kind", Json::string("text")),
            ]),
          )
        @posoco.StreamChunk::ReasoningDelta(token~) =>
          Json::object(
            Map::from_array([
              ("type", Json::string("stream_chunk")),
              ("raw", Json::string(token)),
              ("kind", Json::string("reasoning")),
            ]),
          )
        @posoco.StreamChunk::Usage(
          input_tokens~,
          output_tokens~,
          total_tokens~,
          cached_input_tokens~,
          uncached_input_tokens~,
        ) => {
          let u : @posoco.Usage = {
            input_tokens: Some(input_tokens),
            output_tokens: Some(output_tokens),
            total_tokens: Some(total_tokens),
            cached_input_tokens,
            uncached_input_tokens,
          }
          Json::object(
            Map::from_array([
              ("type", Json::string("model_invoked")),
              ("model", Json::string("")),
              ("usage", usage_to_json(Some(u))),
            ]),
          )
        }
        @posoco.StreamChunk::ToolCallDelta(index~, id~, name~, arguments_delta~) => {
          // Streamed tool-call argument fragment. Fragments concatenate into
          // the full arguments JSON string; id/name ride the first fragment
          // per OpenAI convention but are carried whenever Some.
          let fields : Array[(String, Json)] = [
            ("type", Json::string("tool_args_delta")),
            ("index", Json::number(index.to_double())),
          ]
          match id {
            Some(v) => fields.push(("id", Json::string(v)))
            None => ()
          }
          match name {
            Some(v) => fields.push(("name", Json::string(v)))
            None => ()
          }
          match arguments_delta {
            Some(d) => fields.push(("delta", Json::string(d)))
            None => ()
          }
          Json::object(Map::from_array(fields))
        }
        @posoco.StreamChunk::Finish(reason~) => {
          let _ = reason
          // Finish reason is already reflected in ModelResponseReceived /
          // the subsequent turn event. No standalone UI action needed.
          Json::null()
        }
      }
    @posoco.TurnEvent::Custom(source~, label~, data~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("custom")),
          ("source", Json::string(source)),
          ("label", Json::string(label)),
          ("data", data),
        ]),
      )
    @posoco.TurnEvent::ConfigChanged(field~, old_value~, new_value~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("config_changed")),
          ("field", Json::string(field)),
          ("old", Json::string(old_value)),
          ("new", Json::string(new_value)),
        ]),
      )
    @posoco.TurnEvent::ConfigWarning(field~, value~, reason~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("config_warning")),
          ("field", Json::string(field)),
          ("value", Json::string(value)),
          ("reason", Json::string(reason)),
        ]),
      )
    @posoco.TurnEvent::StreamChunksDropped(_) =>
      // Backpressure bookkeeping (oldest chunk drops). Nothing renderable;
      // an empty Json object would fail parseCetasEvent's type check, so
      // return the Null skip sentinel.
      Json::null()
    @posoco.TurnEvent::ContextStateUpdated(state~) =>
      // Contract E: the default statusbar renders context occupancy from this
      // snapshot; cumulative request usage never rides this event.
      Json::object(
        Map::from_array([
          ("type", Json::string("context_state")),
          ("state", state.to_metadata_json()),
        ]),
      )
    @posoco.TurnEvent::CompactStarted(trigger~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("compact_started")),
          ("trigger", Json::string(trigger)),
        ]),
      )
    @posoco.TurnEvent::CompactFinished(
      trigger~,
      mode~,
      final_session_id~,
      messages_after~,
    ) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("compact_finished")),
          ("trigger", Json::string(trigger)),
          ("mode", Json::string(mode)),
          ("final_session_id", Json::string(final_session_id)),
          ("messages_after", Json::number(messages_after.to_double())),
        ]),
      )
    @posoco.TurnEvent::OperationFinalized(operation~, outcome~, detail~) =>
      // Single terminal display fact per operation; the UI shows one outcome
      // from this event instead of reconstructing it from stream traces.
      Json::object(
        Map::from_array([
          ("type", Json::string("operation_finalized")),
          ("operation", Json::string(operation)),
          ("outcome", Json::string(outcome)),
          ("detail", Json::string(detail)),
        ]),
      )

    // @posoco.TurnEvent::UserRequestStarted(..) => Json::null()
    // @posoco.TurnEvent::UserRequestFinished(..) => Json::null()
    // @posoco.TurnEvent::ToolChildDeclared(..) => Json::null()
    // @posoco.TurnEvent::ToolCatalogChanged(..) => Json::null()

    _ => Json::null()
  }
  json
}

///|
/// Inner wire items for one `subagent_event` envelope: the child turn event
/// mapped through the shared `turn_event_to_json` and already unfolded (a
/// fan-out array becomes one item per element, the audit-node null sentinel
/// collapses to nothing).
///
/// Child-local projection facts are dropped before wrapping: the parent UI
/// keys context occupancy by the displayed (parent) session, a child
/// compaction is the child's internal progress, and a child operation's
/// terminal fact already reaches the parent through the subagent lifecycle
/// labels plus the child's own turn events. Wrapping them would only degrade
/// on the parent side as unknown-inner-type noise (the inner `context_state`
/// tag is not in the TS protocol union).
fn subagent_inner_items(event : @posoco.TurnEvent) -> Array[Json] {
  match event {
    @posoco.TurnEvent::ContextStateUpdated(..)
    | @posoco.TurnEvent::CompactStarted(..)
    | @posoco.TurnEvent::CompactFinished(..)
    | @posoco.TurnEvent::OperationFinalized(..) => return []
    _ => ()
  }
  match turn_event_to_json(event) {
    Json::Null => []
    Json::Array(arr) => arr
    single => [single]
  }
}

///|
/// Dispatch one TurnEvent to the JS callback. When `turn_event_to_json`
/// returns an array (ModelResponseReceived fans out into message_end +
/// model_invoked), invoke the callback once per element so the TS event
/// router sees a single event per call.
pub impl @posoco.Observer for JsCallbackObserver with fn on_event(
  self,
  _scope : @posoco.EventScope?,
  event : @posoco.TurnEvent,
) -> Unit {
  // Invoke is `extern "js"` and statically cannot raise; if the JS callback
  // itself throws, MoonBit's js backend surfaces it as an uncaught exception
  // (intentional — observers should not throw, and silencing would hide bugs).
  let parsed = turn_event_to_json(event)
  // Null is the skip sentinel for events with no UI action (Finish chunk /
  // StreamChunksDropped). Do not emit anything — the TS parser would reject
  // an unknown type and crash the turn mid-stream.
  match parsed {
    Json::Null => ()
    Json::Array(items) =>
      for item in items {
        self.callback.invoke(item.stringify())
      }
    single => self.callback.invoke(single.stringify())
  }
}

///|
/// Expose JsCallbackObserver as an Extension so it slots directly into
/// `Agent(exts=[...])` alongside the other cetas parts.
pub impl @posoco.Extension for JsCallbackObserver with fn extension_id(
  _self : JsCallbackObserver,
) -> String {
  "cetas_js_observer"
}

///|
pub impl @posoco.Extension for JsCallbackObserver with fn manifest(
  self : JsCallbackObserver,
) -> @posoco.ExtensionManifest {
  let m = @posoco.ExtensionManifest::default(id="cetas_js_observer")
  { ..m, observers: [self], }
}

///|
pub extend JsCallbackObserver with @posoco.Extension::{extension_id, manifest}

///|
pub extend JsCallbackObserver with @posoco.Observer::{on_event}

///|
/// AuthInteraction adapter for MCP server login: device codes, login URLs,
/// and progress surface as observer Custom events (source "cetas-js.mcp") so
/// the TS host renders them through the normal event channel. This adapter
/// exposes no mid-flow cancellation callback.
struct JsMcpAuthInteraction {
  observer : JsCallbackObserver
}

///|
fn JsMcpAuthInteraction::JsMcpAuthInteraction(
  observer : JsCallbackObserver,
) -> JsMcpAuthInteraction {
  { observer, }
}

///|
pub impl @oauth.AuthInteraction for JsMcpAuthInteraction with fn notify(
  self : JsMcpAuthInteraction,
  message : @oauth.AuthMessage,
) -> Unit {
  let event : @posoco.TurnEvent = match message {
    @oauth.AuthMessage::DeviceCode(uri, code) =>
      Custom(
        source="cetas-js.mcp",
        label="mcp_login_code",
        data=Json::object(
          Map::from_array([
            ("verification_uri", Json::string(uri)),
            ("user_code", Json::string(code)),
            ("hint", Json::string("open the URL and enter the code")),
          ]),
        ),
      )
    @oauth.AuthMessage::AuthUrl(url) =>
      Custom(
        source="cetas-js.mcp",
        label="mcp_login_url",
        data=Json::object(Map::from_array([("url", Json::string(url))])),
      )
    @oauth.AuthMessage::Progress(msg) =>
      Custom(
        source="cetas-js.mcp",
        label="mcp_login_progress",
        data=Json::object(Map::from_array([("message", Json::string(msg))])),
      )
  }
  self.observer.on_event(None, event)
}

///|
pub impl @oauth.AuthInteraction for JsMcpAuthInteraction with fn is_cancelled(
  _self : JsMcpAuthInteraction,
) -> Bool {
  false
}

///|
pub extend JsMcpAuthInteraction with @oauth.AuthInteraction::{
  notify,
  is_cancelled,
}

///|
/// JS callback type for one-way render events: `(eventJson: string) => void`.
#external
pub type JsUiRenderCallback

///|
extern "js" fn JsUiRenderCallback::invoke(
  self : JsUiRenderCallback,
  event_json : String,
) -> Unit =
  #| (callback, eventJson) => callback(eventJson)

///|
/// JS callback type for interactive requests:
/// `(eventJson: string) => Promise<string>`.
///
/// A normal `UiPort` request resolves to the strict `ui_response` JSON shape
/// declared in `src/events.ts`; an `auth_prompt` request resolves to the
/// provider-neutral selected option id or secret text. Rejection is a host
/// failure, never an implicit cancellation.
#external
pub type JsUiRequestCallback

///|
extern "js" fn JsUiRequestCallback::invoke(
  self : JsUiRequestCallback,
  event_json : String,
) -> @js_async.Promise[String] =
  #| (callback, eventJson) => callback(eventJson)

///|
/// JS-backed UiPort. Request IDs are monotonically increasing per port and
/// are checked on the response path, so concurrent requests cannot consume
/// one another's responses.
pub(all) struct JsUiPort {
  render_callback : JsUiRenderCallback
  request_callback : JsUiRequestCallback
  mut next_request_id : Int32
}

///|
/// Construct a JS UI bridge. Both callbacks are required; hosts without an
/// interactive UI must compose `NoopUiPort` instead of installing hidden
/// fallback behavior here.
pub fn JsUiPort::JsUiPort(
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
) -> JsUiPort {
  { render_callback, request_callback, next_request_id: 0, }
}

///|
fn ui_slot_to_json(slot : @port.UiSlot) -> Json {
  let tag = match slot {
    @port.UiSlot::Status => "status"
    @port.UiSlot::Notice => "notice"
    @port.UiSlot::Widget => "widget"
  }
  Json::string(tag)
}

///|
fn ui_body_to_json(body : @port.UiBody) -> Json {
  match body {
    @port.UiBody::Text(text) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("text")),
          ("text", Json::string(text)),
        ]),
      )
    @port.UiBody::Lines(lines) => {
      let values : Array[Json] = []
      for line in lines {
        values.push(Json::string(line))
      }
      Json::object(
        Map::from_array([
          ("type", Json::string("lines")),
          ("lines", Json::array(values)),
        ]),
      )
    }
    @port.UiBody::KeyValue(entries) => {
      let values : Array[Json] = []
      for entry in entries {
        values.push(
          Json::object(
            Map::from_array([
              ("key", Json::string(entry.0)),
              ("value", Json::string(entry.1)),
            ]),
          ),
        )
      }
      Json::object(
        Map::from_array([
          ("type", Json::string("key_value")),
          ("entries", Json::array(values)),
        ]),
      )
    }
    @port.UiBody::Entries(entries) => {
      let values : Array[Json] = []
      for entry in entries {
        let fields : Array[(String, Json)] = [
          ("key", Json::string(entry.key)),
          ("value", Json::string(entry.value)),
        ]
        match entry.color {
          Some(color) => fields.push(("color", Json::string(color)))
          None => ()
        }
        values.push(Json::object(Map::from_array(fields)))
      }
      Json::object(
        Map::from_array([
          ("type", Json::string("entries")),
          ("entries", Json::array(values)),
        ]),
      )
    }
    @port.UiBody::Progress(current) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("progress")),
          ("current", Json::number(current)),
        ]),
      )
    @port.UiBody::Markdown(text) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("markdown")),
          ("text", Json::string(text)),
        ]),
      )
  }
}

///|
fn ui_render_event_to_json(intent : @port.UiRender) -> String {
  let title_val = match intent.title {
    Some(t) => Json::string(t)
    None => Json::string("")
  }
  let render_fields : Array[(String, Json)] = [
    ("slot", ui_slot_to_json(intent.slot)),
    ("key", Json::string(intent.key)),
    ("title", title_val),
    ("body", ui_body_to_json(intent.body)),
  ]
  match intent.ttl_ms {
    Some(value) =>
      render_fields.push(("ttl_ms", Json::number(value.to_double())))
    None => ()
  }
  Json::object(
    Map::from_array([
      ("type", Json::string("ui_render")),
      ("render", Json::object(Map::from_array(render_fields))),
    ]),
  ).stringify()
}

///|
fn ui_request_to_json(req : @port.UiRequest) -> Json {
  match req {
    @port.UiRequest::Input(prompt~, default~) => {
      let fields : Array[(String, Json)] = [
        ("type", Json::string("input")),
        ("prompt", Json::string(prompt)),
      ]
      match default {
        Some(value) => fields.push(("placeholder", Json::string(value)))
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
    @port.UiRequest::Confirm(prompt~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("confirm")),
          ("prompt", Json::string(prompt)),
          ("default_yes", Json::boolean(true)),
        ]),
      )
    @port.UiRequest::Select(prompt~, options~, default~) => {
      let option_values : Array[Json] = []
      for option in options {
        option_values.push(Json::string(option))
      }
      let fields : Array[(String, Json)] = [
        ("type", Json::string("select")),
        ("title", Json::string(prompt)),
        ("options", Json::array(option_values)),
      ]
      match default {
        Some(value) =>
          fields.push(("default_index", Json::number(value.to_double())))
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
  }
}

///|
fn ui_request_event_to_json(
  request_id : String,
  req : @port.UiRequest,
) -> String {
  Json::object(
    Map::from_array([
      ("type", Json::string("ui_request")),
      ("request_id", Json::string(request_id)),
      ("request", ui_request_to_json(req)),
    ]),
  ).stringify()
}

///|
fn invalid_ui_response(
  message : String,
) -> @port.UiResponse raise @error.UiError {
  raise @error.UiError::InvalidRequest(detail=message)
}

///|
fn decode_ui_response_value(
  response : Json,
  req : @port.UiRequest,
) -> @port.UiResponse raise @error.UiError {
  let fields = match response {
    Json::Object(value) => value
    _ => return invalid_ui_response("ui_response.response must be an object")
  }
  let response_type = match fields.get("type") {
    Some(Json::String(value)) => value
    _ =>
      return invalid_ui_response("ui_response.response.type must be a string")
  }
  match response_type {
    "text" =>
      match (req, fields.get("text")) {
        (@port.UiRequest::Input(_), Some(Json::String(value))) =>
          @port.UiResponse::Text(value)
        (@port.UiRequest::Input(_), _) =>
          invalid_ui_response("ui_response text requires a string text field")
        _ => invalid_ui_response("ui_response text does not match the request")
      }
    "yes" =>
      match req {
        @port.UiRequest::Confirm(_) => @port.UiResponse::Yes
        _ => invalid_ui_response("ui_response yes does not match the request")
      }
    "no" =>
      match req {
        @port.UiRequest::Confirm(_) => @port.UiResponse::No
        _ => invalid_ui_response("ui_response no does not match the request")
      }
    "selected" =>
      match (req, fields.get("index")) {
        (@port.UiRequest::Select(options~, ..), Some(Json::Number(value, ..))) =>
          // Select indices must be integers: a fractional float is malformed.
          if value == value.floor() &&
            value >= 0.0 &&
            value < options.length().to_double() {
            @port.UiResponse::Selected(value.to_int())
          } else {
            invalid_ui_response(
              "ui_response selected index is outside the request options",
            )
          }
        (@port.UiRequest::Select(_), _) =>
          invalid_ui_response(
            "ui_response selected requires an integer index field",
          )
        _ =>
          invalid_ui_response("ui_response selected does not match the request")
      }
    "cancelled" => @port.UiResponse::Cancelled
    _ => invalid_ui_response("ui_response.response.type is unknown")
  }
}

///|
fn raise_ui_response_error(
  error : Json,
) -> @port.UiResponse raise @error.UiError {
  let fields = match error {
    Json::Object(value) => value
    _ => return invalid_ui_response("ui_response.error must be an object")
  }
  let code = match fields.get("code") {
    Some(Json::String(value)) => value
    _ => return invalid_ui_response("ui_response.error.code must be a string")
  }
  match code {
    "cancelled" => raise @error.UiError::Cancelled
    "unsupported" =>
      raise @error.UiError::Unsupported(detail="unsupported UI response error")
    "timeout" => raise @error.UiError::IoFailure(detail="UI request timed out")
    "host_error" => {
      let message = match fields.get("message") {
        Some(Json::String(value)) => value
        _ =>
          return invalid_ui_response(
            "ui_response host_error requires a string message",
          )
      }
      raise @error.UiError::IoFailure(detail=message)
    }
    _ => invalid_ui_response("ui_response.error.code is unknown")
  }
}

///|
fn decode_ui_response_event(
  raw : String,
  expected_request_id : String,
  req : @port.UiRequest,
) -> @port.UiResponse raise @error.UiError {
  let json : Json = @json.parse(raw) catch {
    _ => return invalid_ui_response("ui_response is not valid JSON")
  }
  let fields = match json {
    Json::Object(value) => value
    _ => return invalid_ui_response("ui_response must be an object")
  }
  match fields.get("type") {
    Some(Json::String("ui_response")) => ()
    Some(Json::String(_)) =>
      return invalid_ui_response("ui_response.type must be ui_response")
    _ => return invalid_ui_response("ui_response.type must be a string")
  }
  match fields.get("request_id") {
    Some(Json::String(value)) if value == expected_request_id => ()
    Some(Json::String(_)) =>
      return invalid_ui_response("ui_response.request_id does not match")
    _ => return invalid_ui_response("ui_response.request_id must be a string")
  }
  match (fields.get("response"), fields.get("error")) {
    (Some(response), None) => decode_ui_response_value(response, req)
    (None, Some(error)) => raise_ui_response_error(error)
    (Some(_), Some(_)) =>
      invalid_ui_response(
        "ui_response must contain exactly one of response or error",
      )
    (None, None) =>
      invalid_ui_response(
        "ui_response must contain exactly one of response or error",
      )
  }
}

///|
pub impl @port.UiPort for JsUiPort with fn ui_descriptor(_self : JsUiPort) -> @port.UiDescriptor {
  @port.UiDescriptor::empty()
}

///|
pub impl @port.UiPort for JsUiPort with fn render(
  self : JsUiPort,
  intent : @port.UiRender,
) -> Unit {
  self.render_callback.invoke(ui_render_event_to_json(intent))
}

///|
pub impl @port.UiPort for JsUiPort with fn request(
  self : JsUiPort,
  req : @port.UiRequest,
) -> @port.UiResponse {
  let request_id = "ui-\{self.next_request_id}"
  self.next_request_id = self.next_request_id + 1
  let response_json = self.request_callback
    .invoke(ui_request_event_to_json(request_id, req))
    .wait() catch {
      err =>
        raise @error.UiError::IoFailure(
          detail="UI request callback rejected: \{err.to_string()}",
        )
    }
  decode_ui_response_event(response_json, request_id, req)
}

///|
/// Expose JsUiPort as an Extension so it slots directly into
/// `Agent(exts=[...])` alongside the other cetas parts.
pub impl @posoco.Extension for JsUiPort with fn extension_id(_self : JsUiPort) -> String {
  "cetas_js_ui"
}

///|
pub impl @posoco.Extension for JsUiPort with fn manifest(self : JsUiPort) -> @posoco.ExtensionManifest {
  let m = @posoco.ExtensionManifest::default(id="cetas_js_ui")
  { ..m, ui: [self], }
}

///|
pub extend JsUiPort with @posoco.Extension::{extension_id, manifest}

///|
pub extend JsUiPort with @port.UiPort::{ui_descriptor, request, render}

///|
/// Bridge configuration. Provider settings, endpoints, model ids, and
/// credentials come from the generic settings/credential stores and are
/// interpreted by registered provider extensions; they are not host-owned
/// config.
/// `home` is the user's home directory, injected by the host (Node
/// `os.homedir()`) for AGENTS.md global lookup; this package performs no
/// home-dir resolution of its own.
pub(all) struct CetasJsConfig {
  cwd : String
  max_tool_rounds : Int32
  home : String
  permission_mode : String
  /// Root directory for session transcripts. An empty string (the bridge's
  /// "host did not choose a layout" convention) resolves to the per-project
  /// bucket `project_sessions_dir(home, cwd)` in the constructor below.
  sessions_dir : String
  /// Host-specific /help note (TUI keys and input conventions). Empty string
  /// means no note; cetas-js owns this content because the kernel cannot know
  /// the host's keybindings.
  host_help_note : String
  /// Host distribution and version line (e.g. "0.10.9 (npm)") surfaced
  /// through forme's /help output and cetas-about manual. Empty string means
  /// no version line; the model then reports the version as unknown.
  host_version_note : String
}

///|
/// Plain positional constructor — no labeled, no optional, no defaults.
/// `permission_mode` is `"readonly" | "workspace_write" | "interactive" |
/// "auto" | "yolo"`; an unrecognized value falls back to `"workspace_write"`
/// at policy assembly. `"auto"` requires a composed DecisionPort — the
/// composition fails otherwise. An empty `sessions_dir` falls back to the per-project bucket
/// `project_sessions_dir(home, cwd)` so each project's transcripts stay in
/// their own directory. An empty `host_help_note` contributes no note.
/// An empty `host_version_note` contributes no version line.
#export_name("CetasJsConfig")
pub fn CetasJsConfig::CetasJsConfig(
  cwd : String,
  max_tool_rounds : Int32,
  home : String,
  permission_mode : String,
  sessions_dir : String,
  host_help_note : String,
  host_version_note : String,
) -> CetasJsConfig {
  let resolved_sessions_dir = if sessions_dir == "" {
    @fs_session.project_sessions_dir(home, cwd)
  } else {
    sessions_dir
  }
  {
    cwd,
    max_tool_rounds,
    home,
    permission_mode,
    sessions_dir: resolved_sessions_dir,
    host_help_note,
    host_version_note,
  }
}

///|
/// Private stateful bridge context. It is deliberately separate from the
/// universal `CetasJsConfig`: provider catalog values (which contain opaque
/// ModelPort implementations) live only for one bridge/application instance,
/// never in the host config or renderer and never in a process-global map.
pub(all) struct CetasJsRuntime {
  config : CetasJsConfig
  catalog_cache : Map[String, @llm.ProviderModelCatalog]
  mut model_metadata : @llm.ModelMetadata?
  /// Providers whose last catalog build raised. Surfaced as setup warnings
  /// instead of aborting composition: one misconfigured provider must not
  /// take down the whole host.
  mut catalog_issues : Array[@cetas_core.CatalogBuildIssue]
  /// Process-singleton pi adaptor, created lazily on the first composition
  /// (or the first `cetas_js_pi_load_package`) and reused for the runtime's
  /// lifetime.
  mut pi : @pi.PiAdaptor?
  /// Router of the agent composed on this runtime, set when
  /// `cetas_js_runtime_create_agent` succeeds so the background live catalog
  /// refresh can hot-swap provider slots without recomposition; `None` until
  /// then. JS never reads or writes it directly.
  mut live_router : @llm.RouterModelPort?
  /// Bound Magpie manager, cached so describe-setup reports the Magpie
  /// surface without re-reading settings or credentials. `None` under the
  /// providers manager.
  mut magpie_binding : MagpieBinding?
  // Retain the exact store with the undo record: a rollback must never
  // write an old credential into a newly selected backend.
  mut magpie_credential_undo : (
    &@oauth.ProviderCredentialStore,
    @oauth.ProviderCredential?,
  )?
  mut keychain_callbacks : (JsCancelCheck, JsUiRequestCallback)?
}

///|
/// Positional constructor exported for the JavaScript bridge. The runtime
/// remains opaque to JS; only the bridge functions can inspect its cache.
#export_name("CetasJsRuntime")
pub fn CetasJsRuntime::CetasJsRuntime(config : CetasJsConfig) -> CetasJsRuntime {
  {
    config,
    catalog_cache: Map::from_array([]),
    model_metadata: None,
    catalog_issues: [],
    pi: None,
    live_router: None,
    magpie_binding: None,
    magpie_credential_undo: None,
    keychain_callbacks: None,
  }
}

///|
/// Long-lived cetas-js agent handle. The JS host constructs it once and reuses
/// it across turns so model adapters, UI correlation state, and the persistent
/// session store have one process lifetime.
///
/// The handle is intentionally opaque: JS consumers may only use the exported
/// bridge functions below and cannot bypass the Agent lifecycle boundary. The
/// handle itself does not expose Agent or provider internals.
///
/// The handle retains the provider router so bridge entry points can act on
/// the active model selection without reconstructing composition state.
pub struct CetasJsAgent {
  agent : @posoco.Agent
  manager : ModelManagerFace
  /// The manager-label publisher capability (owner `cetas.model_manager`) on
  /// the session event system: every successful `/model`-class command
  /// republishes the manager segments through it.
  manager_events : @posoco.Events?
  /// Plan-mode extension reference, so the bridge can stamp the session
  /// label onto plan file names when a session starts.
  plan : @plan.PlanMode
  /// Cetas home (`~/.cetas`) for persisting the active-model selection.
  home : String
  /// The live observer channel, so persistence warnings reach the TS host.
  observer : JsCallbackObserver
  /// Rate-limit guard retained for context invalidation and lifecycle shutdown.
  ratelimit : @ratelimit.RateLimitGuard
  /// Non-blocking ask extension: the host answers parked questions through
  /// it (`cetas_js_answer_question`) and subscribes to its lifecycle events.
  askquestion : @askquestion.AskQuestionTools
  /// Tool name → owning extension id, snapshotted once at composition so the
  /// host can render `ext:tool_name` titles without per-event attribution.
  tool_catalog : Map[String, String]
  /// The MCP bridge seam: the intercepted `/mcp login` action drives OAuth
  /// on this instance (the same bridge the composed agent serves tools from).
  mcp : @mcp.MCPToolBridge
  /// Workspace fs handle for the MCP login credential store at command time.
  mcp_fs : &@workspace.WorkspaceFs
  /// Session transcript store, retained so bridge exports can manage
  /// persisted sessions (rewind) without reconstructing composition state.
  store : @fs_session.JsonlSessionStore
  /// The pi runtime seam composed in front of MCP; emissions target this
  /// adaptor instance.
  pi : @pi.PiAdaptor
  /// Last session id that received a pi session_start, so the event fires
  /// once per session rather than once per turn.
  mut pi_session : String?
  /// Host-activated profile submission uses an Agent-owned turn, never store writes.
  profile_sink : @cetas_core.CetasProfileActivationSink
  mut profile_session_id : String
  /// Session whose recorded model selection this process already applied or
  /// attempted, so a later turn on the same session never force-switches over
  /// a user's explicit post-resume `/model` choice.
  mut model_restored_for : String?
  /// Close signal for the serving scope. `cetas_js_shutdown` releases the
  /// parked scope body (see `run_agent_group_session`) through it after
  /// `agent.shutdown()` has completed; scope exit ends the Agent lifetime.
  serve_close : @aqueue.Queue[Unit]
  /// Closed once both background task groups have actually terminated.
  serve_done : @aqueue.Queue[Unit]
  /// M7 peer surface. `None` unless the TS host installed peer callbacks
  /// before composition, so ACP/Web/Run/Memoh never compose it.
  peer_host : JsPeerHost?
  /// Bounded read-only runner behind an inbound `peer_delegate`. Composed
  /// with the subagent surface; the TS host advertises `peer.delegate` only
  /// when it opts into delegation.
  peer_delegate : CetasPeerDelegate?
}

///|
/// Detect a legacy project-local `.cetas` directory and warn loudly once.
/// Durable state (credentials, settings, profiles, sessions) lives under
/// `<home>/.cetas/`; a leftover `<cwd>/.cetas/` from the old project-local
/// layout may hold live credentials while the user appears unconfigured.
/// Emit one `Custom` observer event describing the exposure and the
/// remediation (`mv <cwd>/.cetas ~/.cetas`).
///
/// Warn-only: it never copies or deletes anything — moving secrets across a
/// trust boundary silently is itself risky, and the user must confirm where
/// their credentials land. Best-effort and non-fatal — any filesystem probe
/// failure just suppresses the warning.
async fn warn_legacy_project_cetas(
  fs : &@workspace.WorkspaceFs,
  home : String,
  cwd : String,
  observer : &@posoco.Observer,
) -> Unit noraise {
  let legacy_path = "\{cwd}/.cetas"
  let home_path = "\{home}/.cetas"
  let legacy_present = fs.exists(legacy_path) catch { _ => return }
  if !legacy_present {
    return
  }
  let home_present = fs.exists(home_path) catch { _ => return }
  if home_present {
    return
  }
  let event : @posoco.TurnEvent = Custom(
    source="cetas-js.bridge",
    label="legacy_cetas_warning",
    data=Json::object(
      Map::from_array([
        (
          "message",
          Json::string(
            "Found a project-local .cetas directory at \{legacy_path}. Durable state (credentials, settings, profiles, sessions) now lives under your HOME at \{home_path}. The project-local copy may contain live credentials that are exposed to anyone with read access to this project (it can be committed or packaged). Move it out of the project tree, e.g.: mv \{legacy_path} \{home_path}",
          ),
        ),
        ("legacy_path", Json::string(legacy_path)),
        ("home_path", Json::string(home_path)),
      ]),
    ),
  )
  observer.on_event(None, event)
}

///|
/// Own the serving scope for one composed runtime. `TaskGroup` has no public
/// constructor — the only group is the one `with_task_group` creates — and
/// that scope ends when its body returns, taking attached background tasks
/// with it. So the scope is held open on purpose: `compose` runs inside the
/// group, and `serve` holds ONE `Agent::run_scoped` for the handle's serving
/// lifetime, publishing the finished handle on `ready` only once the scope is
/// active (so background task admission works from turn one) and parking its
/// body on `close` until the JS host retires the session.
/// `cetas_js_shutdown` keeps the acp retirement order — `agent.shutdown()`
/// first, then the close signal — so the parked body returns, scope exit
/// re-enters the idempotent Agent shutdown, and the group exits with its
/// tasks.
///
/// `serve` reports Err only for failures before publication (`ready` not yet
/// consumed): those are forwarded on `ready` and the create promise rejects
/// exactly as for composition failure. Failures after publication are
/// handled inside `serve` itself — the create promise is already resolved
/// and an unobserved JS promise must never reject.
///
/// Two groups: `group` is the I/O scope (MCP connections, provider tool
/// planes, catalog refresh), `lifetime` is the scope the quota guard's
/// recovery runtime (fuwaroid) attaches to. Both end when the scope body
/// returns, so both are held open for the handle's serving lifetime.
async fn[X] run_agent_group_session(
  ready~ : @aqueue.Queue[Result[X, Error]],
  close~ : @aqueue.Queue[Unit],
  compose~ : async (@async.TaskGroup, @async.TaskGroup) -> X,
  serve~ : async (X) -> Result[Unit, Error],
) -> Unit {
  close |> ignore
  @async.with_task_group(async fn(group) {
    // `core_async.with_task_group` bodies cannot raise, so the serve outcome
    // is carried out of it and re-raised in the async scope below: the
    // create promise must still see a pre-publication failure.
    let outcome : Ref[Result[Unit, Error]] = Ref::{ val: Ok(()), }
    @async.with_task_group(async fn(lifetime) {
      let handle = compose(group, lifetime)
      outcome.val = serve(handle)
    })
    match outcome.val {
      Ok(_) => ()
      Err(error) => raise error
    }
  }) catch {
    err => ready.put(Err(err))
  }
}

///|
/// Construct the long-lived cetas-js agent.
///
/// Session transcripts are persisted below `config.sessions_dir`, which
/// defaults to the flat `<home>/.cetas/sessions` root when the host passes
/// an empty value. All UI callbacks are mandatory; malformed callback
/// responses fail the request.
/// All durable state (credentials, settings, profiles, sessions) lives under
/// the user's HOME, never the project working tree.
pub fn cetas_js_create_agent(
  config : CetasJsConfig,
  observer_callback : JsCallback,
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
) -> @js_async.Promise[CetasJsAgent] {
  cetas_js_runtime_create_agent(
    CetasJsRuntime(config),
    observer_callback,
    render_callback,
    request_callback,
    cancel_check,
  )
}

///|
/// Snapshot the tool name → owning extension id mapping from the fully
/// assembled extension list. A provider-set provenance wins when it is
/// non-empty and non-blank; the manifest id is the fallback. The core's
/// `build_tool_routing` already fails composition on duplicate tool names,
/// so entries cannot shadow each other.
fn build_tool_catalog(exts : Array[&@posoco.Extension]) -> Map[String, String] {
  let catalog : Map[String, String] = Map::from_array([])
  for ext in exts {
    let manifest = ext.manifest()
    for provider in manifest.tools {
      for def in provider.list_tools() {
        catalog[def.name.to_string()] = match def.provenance {
          Some(p) => if p.trim().length() > 0 { p } else { manifest.id }
          None => manifest.id
        }
      }
    }
  }
  catalog
}

///|
/// Get or create the runtime's singleton pi adaptor. On first creation the
/// adaptor's cwd is pinned and the user-level `~/.cetas/pi-packages` tree is
/// marked trusted; project-local entries still go through pi's own trust
/// policy.
fn ensure_pi_adaptor(runtime : CetasJsRuntime) -> @pi.PiAdaptor {
  match runtime.pi {
    Some(pi) => pi
    None => {
      let pi = @pi.pi_adaptor_new()
      @pi.pi_adaptor_set_cwd(pi, runtime.config.cwd)
      @pi.pi_adaptor_set_project_trusted(pi, true)
      runtime.pi = Some(pi)
      pi
    }
  }
}

///|
/// Attach String continuations to the adaptor's opaque Promise.
extern "js" fn pi_promise_attach(
  promise : @pi.JsPromise,
  on_ok : (String) -> Unit,
  on_error : (String) -> Unit,
) -> Unit =
  #| (promise, onOk, onError) => promise.then(
  #|   value => onOk(String(value)),
  #|   error => onError(error instanceof Error ? error.message : String(error)),
  #| )

///|
/// @pi.JsPromise and @js_async.Promise are both opaque wrappers of the same
/// JS Promise object, so the identity cast is sound.
fn pi_promise_as_async(promise : @pi.JsPromise) -> @js_async.Promise[String] = "%identity"

///|
/// JS target has no background scheduler pump, so adaptor promises must be
/// awaited through @js_async's waiter (wake + reschedule), never a raw
/// %async.suspend.
async fn pi_wait_string(
  promise : @pi.JsPromise,
) -> String raise @pi.JsPromiseError {
  pi_promise_as_async(promise).wait() catch {
    err => raise @pi.JsPromiseError::Rejected(err.to_string())
  }
}

///|
/// The adaptor's ui callback types are opaque erasures of the same JS function
/// values JsUiPort holds, so the identity casts are sound.
fn js_ui_request_fn_of(callback : JsUiRequestCallback) -> @pi.JsUiRequestFn = "%identity"

///|
fn js_ui_render_fn_of(callback : JsUiRenderCallback) -> @pi.JsUiRenderFn = "%identity"

///|
/// Fire a pi `session_start` into the extension handlers. Fire-and-forget is
/// kept deliberately for turn-hook semantics; awaiting is now safe via the
/// @js_async wait route but unnecessary here.
fn emit_pi_session_start(
  handle : CetasJsAgent,
  session_id : String,
  reason : String,
) -> Unit {
  let payload = Json::object(
    Map::from_array([
      ("id", Json::string(session_id)),
      ("title", Json::string(session_id)),
      ("reason", Json::string(reason)),
    ]),
  ).stringify()
  let promise = @pi.pi_adaptor_emit_event(handle.pi, "session_start", payload)
  pi_promise_attach(promise, fn(_ : String) { () }, fn(_ : String) { () })
}

///|
/// Session.metadata key holding pi custom session entries. The metadata free
/// bag is the whole persistence seam — posoco core stays untouched.
const PI_CUSTOM_ENTRIES_KEY : String = "pi.custom_entries"

///|
/// Seed pi custom entries from the persisted session metadata before
/// session_start so package handlers see restored state via
/// ctx.sessionManager. Best-effort: a missing session or unreadable metadata
/// seeds nothing. Seeded entries never re-persist — the drain queue only
/// sees fresh appendEntry calls.
async fn seed_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  let loaded : Result[@posoco.Session, Error] = Ok(
    (handle.store as &@posoco.SessionPort).load(session_id),
  ) catch {
    err => Err(err)
  }
  let session = match loaded {
    Ok(session) => session
    Err(_) => return
  }
  let items = match session.metadata.get(PI_CUSTOM_ENTRIES_KEY) {
    Some(Json::Array(items)) => items
    _ => return
  }
  for item in items {
    guard item is Json::Object(fields) else { continue }
    let custom_type = match fields.get("customType") {
      Some(Json::String(value)) => value
      _ => continue
    }
    let data = match fields.get("data") {
      Some(value) => value
      None => Json::null()
    }
    @pi.pi_adaptor_seed_entry(handle.pi, custom_type, data.stringify())
  }
}

///|
/// Merge the turn's fresh pi custom entries into the persisted session's
/// metadata["pi.custom_entries"] (load → merge → full save, the same legal
/// whole-session path compact uses; later turns load the updated metadata so
/// nothing is clobbered). Best-effort: failures emit one observer Custom
/// warning and never sink the turn; a failed turn's entries stay queued for
/// the next successful one.
async fn persist_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  let drained = match
    @json.parse(@pi.pi_adaptor_take_custom_entries_json(handle.pi)) {
    Json::Array(items) => items
    _ => return
  }
  if drained.is_empty() {
    return
  }
  let stored : Array[Json] = []
  for item in drained {
    guard item is Json::Object(fields) else { continue }
    let custom_type = match fields.get("customType") {
      Some(value) => value
      None => Json::null()
    }
    let data = match fields.get("data") {
      Some(value) => value
      None => Json::null()
    }
    stored.push(
      Json::object(
        Map::from_array([("customType", custom_type), ("data", data)]),
      ),
    )
  }
  let loaded : Result[@posoco.Session, Error] = Ok(
    (handle.store as &@posoco.SessionPort).load(session_id),
  ) catch {
    err => Err(err)
  }
  let session = match loaded {
    Ok(session) => session
    Err(err) => {
      warn_pi_custom_entries(handle, session_id, err.to_string())
      return
    }
  }
  let merged : Array[Json] = match session.metadata.get(PI_CUSTOM_ENTRIES_KEY) {
    Some(Json::Array(items)) => items
    _ => []
  }
  for item in stored {
    merged.push(item)
  }
  let metadata = session.metadata.copy()
  metadata[PI_CUSTOM_ENTRIES_KEY] = Json::array(merged)
  let saved : Result[Unit, Error] = Ok(
    (handle.store as &@posoco.SessionPort).save(session_id, {
      messages: session.messages,
      metadata,
    }),
  ) catch {
    err => Err(err)
  }
  match saved {
    Ok(_) => ()
    Err(err) => warn_pi_custom_entries(handle, session_id, err.to_string())
  }
}

///|
/// One observer Custom warning for a failed pi custom-entry persist.
fn warn_pi_custom_entries(
  handle : CetasJsAgent,
  session_id : String,
  cause : String,
) -> Unit {
  let event : @posoco.TurnEvent = Custom(
    source="cetas-js.bridge",
    label="pi_custom_entries_persist_failed",
    data=Json::object(
      Map::from_array([
        ("session_id", Json::string(session_id)),
        ("cause", Json::string(cause)),
      ]),
    ),
  )
  handle.observer.on_event(None, event)
}

///|
/// Stateful-runtime variant used by the TypeScript application. All provider
/// catalog construction for one application instance shares this runtime's
/// private repository; no host config or renderer stores provider internals.
#export_name("cetas_js_runtime_create_agent")
pub fn cetas_js_runtime_create_agent(
  runtime : CetasJsRuntime,
  observer_callback : JsCallback,
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
) -> @js_async.Promise[CetasJsAgent] {
  @js_async.Promise::from_async() <| () => {
    let ready : @aqueue.Queue[Result[CetasJsAgent, Error]] = Queue(
      kind=Unbounded,
    )
    let close : @aqueue.Queue[Unit] = Queue(kind=Unbounded)
    let done : @aqueue.Queue[Unit] = Queue(kind=Unbounded)
    // The owner coroutine holds ONE run_scoped open for the handle's serving
    // lifetime (see run_agent_group_session); its promise is intentionally
    // unobserved — failures reach the JS host through `ready` as the create
    // rejection.
    ignore(
      @js_async.Promise::from_async() <| () => {
        defer done.close()
        run_agent_group_session(
          ready~,
          close~,
          compose=async fn(group, lifetime) {
            let cred_store = credential_store(runtime)
            let auth_interaction = JsAuthInteraction(
              observer_callback, request_callback, cancel_check,
            )
            let observer = JsCallbackObserver(observer_callback)
            // Session-private posoco event system: every cross-extension
            // protocol payload (status ops, tool exemptions, model/selection
            // facts) travels here, and the composed agent takes ownership of
            // it at the end of the assembly. Created before any reporting or
            // subscribing extension so no report is dropped (fire-and-forget).
            let events = @posoco.EventSystem()
            // Provider model ports and other below-composition publishers
            // reach this session's system by process identity.
            @devkit.events_system_register(events)
            // Codex quota reaches the router by host injection, not registry
            // registration (push-shaped publisher; see build_provider_router).
            // One binding holds the tracker so the & borrow stays alive for the call.
            let codex_quota_source = @openai.codex_shared_quota_tracker()
            let codex_quota_borrowed : &@devkit.QuotaSource = codex_quota_source
            let magpie_host = read_magpie_host_settings(
              @workspace.JsWorkspaceFs(),
              home=runtime.config.home,
              cred_store~,
              warn=fn(message) {
                active_model_warning(
                  observer, "magpie_settings_warning", message,
                )
              },
            )
            let model = match magpie_host {
              Some(settings) => {
                let binding = bind_magpie_manager(settings)
                Magpie(binding)
              }
              None => {
                let router = build_provider_router(
                  runtime,
                  cred_store,
                  auth_interaction,
                  observer,
                  // The router publishes model/selection status below the
                  // composition layer, so it takes an owner-bound capability.
                  events=@cetas_core.mint_events_publisher(
                    events,
                    owner="posoco_ext_llm",
                  ),
                  extra_quota_sources=Map::from_array([
                    ("openai", codex_quota_borrowed),
                  ]),
                  background=Some(group),
                )
                Providers(router)
              }
            }
            let store = @fs_session.JsonlSessionStore(
              runtime.config.sessions_dir,
              selection_control=Some(model.manager_control()),
              // Record the project directory in every persisted session:
              // `/sessions` → All needs it to label and re-open sessions from
              // other buckets, whose names only carry a one-way hash.
              cwd=Some(@fs_session.normalize_cwd(runtime.config.cwd)),
            )
            let ui = JsUiPort(render_callback, request_callback)
            // Load AGENTS.md / CLAUDE.md context files from home + cwd ancestor
            // chain through the shared workspace fs boundary. Failures are swallowed
            // (empty bundle); context is best-effort.
            let context_fs = @workspace.JsWorkspaceFs()
            // Warn once if a legacy project-local `.cetas` (pre-HOME-relocation,
            // potentially holding live credentials) is still present. Best-effort and
            // non-fatal; never copies or deletes anything.
            warn_legacy_project_cetas(
              context_fs,
              runtime.config.home,
              runtime.config.cwd,
              observer,
            )
            let loader = @context.ContextLoader(
              context_fs,
              home=runtime.config.home,
            )
            let bundle = loader.load(runtime.config.cwd) catch {
              _ => @context.ContextBundle::empty()
            }
            let context_contributor = @context.ContextPromptContributor(
              bundle~,
              ns="cetas",
            )
            // Cetas product extension: identity + system-prompt assembly.
            let cetas = @cetas_core.Cetas(
              context_contributor=Some(
                context_contributor as &@posoco.SystemPromptContributor,
              ),
            )
            // Permission policy: gates write/shell/unknown tools through a UI confirm.
            // ReadOnly rejects every non-read tool without a prompt; the other modes
            // bridge through BlockingApprovalSource → composed UiPort::request
            // (.wait()). The source's UI cell is filled by the UiBridge at
            // composition, so asks ride the aggregated port (request events).
            // Subscribed to the channel BEFORE plan mode constructs so the
            // enter/exit tools are exempt from approval asks — their decision
            // is the plan approval flow (plan.approve / plan.reject), not a
            // tool-permission prompt.
            let mode = parse_permission_mode(runtime.config.permission_mode)
            let approval_source : BlockingApprovalSource? = match mode {
              @permission.ReadOnly => None
              _ => Some(BlockingApprovalSource())
            }
            let permission_events = @cetas_core.mint_events_publisher(
              events,
              owner="posoco_ext_permission",
            )
            let policy = match approval_source {
              Some(source) =>
                @permission.PermissionPolicy(
                  mode,
                  approval=Some(source as &@permission.ApprovalSource),
                  events=permission_events,
                )
              None =>
                @permission.PermissionPolicy(mode, events=permission_events)
            }
            // Plan mode: a write gate — only writes outside the writable
            // areas are blocked while planning (workspace .md files and
            // /tmp scratch pass; everything else lands in the plan);
            // every other tool passes to the permission gate above.
            // Toggled via /plan or shift+tab (declared on the command's
            // shortcut), model entry via enter_plan_mode, exit only via
            // plan.approve. Its enter/exit tools are reported as typed
            // exemptions and skip the permission gate above.
            let plan_review = PlanApprovalSource()
            let plan_mode = @plan.PlanMode(
              config=@plan.PlanModeConfig::{
                ..@plan.PlanModeConfig::default(),
                allow_model_entry: true,
              },
              review=Some(plan_review as &@plan.PlanReviewSource),
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_plan",
              ),
              // Plan-file persistence: planning narrative + named final plans go
              // to .cetas/plan/ through the workspace boundary.
              fs=Some(context_fs as &@workspace.WorkspaceFs),
              // Lets the gate prove a target is inside the workspace
              // (workspace .md writes) — the same anchoring the recipe
              // gives the write/edit tools.
              anchor=Some(
                @devkit.WorkspaceAnchor::WorkspaceAnchor(runtime.config.cwd),
              ),
            )
            // Status bar bridge: renders peer-published status segments over the
            // shared JsUiPort (slot Status); the host mounts that key in whichever
            // region its layout provides. It listens on the session event
            // system the publishers below push their typed ops onto — the
            // bridge never polls the router.
            let statusbar = @statusbar.StatusBar(events=Some(events))
            // Speed metrics (ttft/tps/avg) derived from core turn events; publishes
            // through the same status ops the bridge above renders, on the session
            // event system registered above.
            let stats = @stats.Stats()
            // Codex 5h/weekly usage segments; the process-shared tracker inside the
            // provider extension is fed by chat response headers and the usage
            // endpoint probe, this publisher renders it onto the bar.
            let codex_quota = @openai.CodexQuotaStatus(
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_openai",
              ),
            )
            let exts : Array[&@posoco.Extension] = [
              cetas,
              model.manager_extension(),
              store as &@posoco.Extension,
              observer as &@posoco.Extension,
              ui as &@posoco.Extension,
              plan_mode,
              statusbar,
              stats,
              policy,
            ]
            // Provider-owned tool planes (the plan's official remote MCP
            // servers and, later, vendor search): each provider extension
            // announces its own group while one of its models is active.
            // Cetas-core owns the provider knowledge; the host supplies only
            // the task group and the current selection (their protocol events
            // ride the composed agent's `Capability::Events`).
            for
              ext in @cetas_core.provider_tool_extensions(
                context_fs,
                home=runtime.config.home,
                group~,
                initial_slot_id=model.manager_control().active_selection().model_id,
              ) {
              exts.push(ext)
            }
            // The quota publisher belongs to the provider-router composition.
            // Its independent status segments must not survive a manager switch.
            match model {
              Providers(_) => exts.push(codex_quota as &@posoco.Extension)
              Magpie(_) => ()
            }
            // Fill the approval/plan sources from the composed view: their
            // asks then ride the aggregated UiPort (request-event seam).
            exts.push(
              UiBridge::{ blocking: approval_source, plan: Some(plan_review), }
              as &@posoco.Extension,
            )
            // Rate-limit guard: records quota verdicts (ModelError::RateLimited) per
            // session through its Observer/PipelineHook views. The TypeScript
            // application owns its cancellable monitor lifetime.
            // Magpie reports transient gateway failures as RateLimited without
            // a provider reset timestamp. Probe at the same one-minute
            // starting interval as Magpie's own fallback cooldown, with a
            // ten-minute cap. True provider deadlines still take precedence.
            // Other model managers retain their existing 15-minute policy.
            let transient_probe_ms : Int64 = match model {
              Magpie(_) => 60000L
              Providers(_) => 900000L
            }
            let max_probe_ms : Int64 = match model {
              Magpie(_) => 600000L
              Providers(_) => 3600000L
            }
            let ratelimit = @ratelimit.RateLimitGuard(
              probe_interval_ms=transient_probe_ms,
              max_probe_interval_ms=max_probe_ms,
              trace=fn(message : String) {
                observer.on_event(
                  None,
                  @posoco.TurnEvent::Custom(
                    source="posoco_ext_ratelimit",
                    label="recovery_trace",
                    data=Json::object(
                      Map::from_array([("message", Json::string(message))]),
                    ),
                  ),
                )
              },
            )
            exts.push(ratelimit as &@posoco.Extension)
            let profile_sink = @cetas_core.CetasProfileActivationSink()
            // Concrete capabilities are selected by the host-owned compiled
            // recipe; cetas-core still owns the agent/session semantics.
            for
              feature in build_compiled_recipe_features(
                ctx={
                  fs: context_fs,
                  cwd: runtime.config.cwd,
                  home: runtime.config.home,
                },
                host_group=Some(group),
                profile_activation_sink=Some(profile_sink),
                // The MCP bridge joins `exts` below (its transport is
                // host-specific), so declare its owner here: every tool it
                // publishes is deferred without a second composition pass.
                extra_deferred_owners=["posoco_ext_mcp"],
                host_help_note=if runtime.config.host_help_note == "" {
                  None
                } else {
                  Some(runtime.config.host_help_note)
                },
                host_version_note=if runtime.config.host_version_note == "" {
                  None
                } else {
                  Some(runtime.config.host_version_note)
                },
              ) {
              exts.push(feature)
            }

            // The Board shares the host's MCP bridge so ticket children use
            // the servers the user actually configured. The bridge is created
            // before workflow agents; its live tools still join `exts` only
            // after the base catalog snapshot below.
            let mcp_bridge = match
              @mcp.MCPToolBridge::discover(
                cwd=runtime.config.cwd,
                user_mcp_json="\{runtime.config.home}/.cetas/mcp.json",
                mode=@mcp.LoadMode::Lazy,
              ) {
              Ok(bridge) => bridge
              Err(message) =>
                raise @posoco.CompositionError::ManifestSchemaError(
                  manifest_id="cetas-js.mcp",
                  detail=message,
                )
            }
            mcp_bridge.attach(group, lifetime~)
            group.spawn_bg(() => {
              @mcp_host.cetas_mcp_inject_stored_tokens(
                mcp_bridge,
                context_fs,
                runtime.config.home,
                @oauth.DefaultOAuthHttpTransport::DefaultOAuthHttpTransport(),
                // @async.now() is epoch milliseconds; OAuth wants epoch seconds.
                (@async.now() / 1000L).to_int(),
              )
              mcp_bridge.start_probes()
            })
            // Subagents inherit only the reconstructable Cetas core face.
            // Dynamic Pi/herdr providers remain parent-only; MCP is
            // passed explicitly as a filtered Board face.
            let child_approval : &@permission.ApprovalSource? = match
              approval_source {
              Some(source) => Some(source as &@permission.ApprovalSource)
              None => None
            }
            if build_cetas_workflows(
                manager=model,
                parent_mode=() => policy.mode(),
                approval=child_approval,
                ctx={
                  fs: context_fs,
                  cwd: runtime.config.cwd,
                  home: runtime.config.home,
                },
                group~,
                lifetime~,
                mcp_bridge~,
              )
              is Some(workflows) {
              exts.push(workflows)
            }
            // Child-run events ride the same JS callback as parent events,
            // wrapped so the TS router can tell them apart. `turn_event_to_json`
            // is the parent mapping reused verbatim for the child event; it
            // maps audit-only variants (ToolCallApproved/ToolCallStarted) to
            // Json::null() — those carry nothing to project, so the wrapper
            // drops them instead of emitting an unparseable envelope.
            // `subagent_inner_items` additionally drops child-local
            // projection facts (context_state/compact_*/operation_finalized):
            // the parent UI has no surface for them, and wrapping would
            // degrade as unknown-inner-type noise on every child model step.
            // ModelResponseReceived fans out into message_end + model_invoked
            // (a Json array); each element rides in its own envelope, mirroring
            // the parent observer's array dispatch — wrapping the bare array
            // as "ev" would fail the TS parser's object check and drop every
            // child assistant message as a malformed event.
            // Nested run_code calls ride the same JS callback: one
            // `bunraku_call` envelope per settled guest ctx.call, hanging
            // beneath the enclosing run_code call id. The BunrakuRuntime
            // records the wiring; the extension emits after each call.
            // Since nested calls re-enter the kernel child pipeline these
            // envelopes are a SECOND, guest-view stream on top of the
            // kernel's own ToolCall* child events: the terminal drops the
            // envelopes by design (row spam); scena keeps them for flow
            // rendering with parent linkage.
            let bunraku_call_observers : Array[
              (@bunraku.NestedCallEvent) -> Unit,
            ] = [
              fn(event) {
                let payload = Json::object(
                  Map::from_array([
                    ("type", Json::string("bunraku_call")),
                    ("parent_call", Json::string(event.parent_call)),
                    (
                      "ev",
                      Json::object(
                        Map::from_array([
                          (
                            "request_id",
                            Json::number(event.request_id.to_double()),
                          ),
                          ("name", Json::string(event.name)),
                          ("arguments", event.arguments),
                          ("outcome", event.outcome),
                        ]),
                      ),
                    ),
                  ]),
                )
                observer_callback.invoke(payload.stringify())
              },
            ]
            let subagent_observers : Array[
              (@subagent_kit.SubagentEvent) -> Unit,
            ] = [
              fn(event) {
                for item in subagent_inner_items(event.event) {
                  let payload = Json::object(
                    Map::from_array([
                      ("type", Json::string("subagent_event")),
                      ("child_session", Json::string(event.child_session)),
                      ("kind", Json::string(event.kind)),
                      ("parent_call", Json::string(event.parent_call)),
                      ("ev", item),
                    ]),
                  )
                  observer_callback.invoke(payload.stringify())
                }
              },
            ]
            let subagents = build_cetas_subagents(
              parent_manager=model,
              parent_mode=fn() { policy.mode() },
              approval=child_approval,
              ui=Some(ui as &@posoco.UiPort),
              observers=subagent_observers,
              ctx={
                fs: context_fs,
                cwd: runtime.config.cwd,
                home: runtime.config.home,
              },
              host_group=Some(group),
            )
            exts.push(subagents.extension)
            let peer_host = match js_peer_callbacks.val {
              Some(callbacks) => {
                let host = JsPeerHost::new(callbacks)
                exts.push(host as &@posoco.Extension)
                Some(host)
              }
              None => None
            }

            // Non-blocking asks (`notify_user`): the host owns display and
            // answer routing, so the extension is built here — its
            // lifecycle events ride the same JS callback as every other
            // host event, and `cetas_js_answer_question` below holds the
            // instance. The compiled recipe deliberately does not build it
            // (see recipe.mbt "askquestion"). Async questions never expire:
            // the human may answer long after the asking turn ended, and
            // the reply rides the next model call's envelope.
            let askquestion = @askquestion.AskQuestionTools::with_async_timeout(
              async_timeout_ms=0L,
            )
            askquestion.subscribe(fn(event) {
              observer_callback.invoke(
                question_event_to_json(event).stringify(),
              )
            })
            exts.push(askquestion as &@posoco.Extension)

            // cetas-bun reports presence to herdr when running inside a pane.
            // Env-gated — absent env → absent ext.
            match @herdr.HerdrReporter::detect() {
              Some(reporter) => exts.push(reporter as &@posoco.Extension)
              None => ()
            }
            let base_defs : Array[@posoco.ToolDef] = []
            for ext in exts {
              for provider in ext.manifest().tools {
                for def in provider.list_tools() {
                  base_defs.push(def)
                }
              }
            }
            exts.push(mcp_bridge as &@posoco.Extension)
            // The pi adaptor joins the composition as a real extension so its
            // manifest observer rides along and its tools join the title catalog.
            // The pi adaptor publishes its live tools as its own contribution
            // group, so manifest-derived defs must not double-add them.
            let pi = ensure_pi_adaptor(runtime)
            // Base wins: pi tools named like a base tool are hidden before composition
            // so the core's manifest-aggregate ToolCollision check keeps the base
            // tool. Live-MCP names cannot collide at composition (lazy connect);
            // the bridge's published group replaces lazily at the next boundary.
            let protected_names = [
              for def in base_defs => Json::string(def.name.to_string())
            ]
            let core_tool_names : Array[String] = []
            if store.supports_search() {
              core_tool_names.push("session_search")
              core_tool_names.push("session_read")
            }
            if exts.any(ext => !ext.manifest().memory.is_empty()) {
              core_tool_names.push("memory_search")
              core_tool_names.push("memory_add")
            }
            for name in core_tool_names {
              protected_names.push(Json::string(name))
            }
            @pi.pi_adaptor_set_hidden_tools_json(
              pi,
              Json::array(protected_names).stringify(),
            )
            exts.push(pi as &@posoco.Extension)
            let tool_catalog = build_tool_catalog(exts)
            for name in core_tool_names {
              tool_catalog[name] = "posoco.core"
            }
            // The JS FFI seam carries a plain Int (no optional arguments); the
            // bridge convention is `<= 0` = unbounded.
            let max_tool_rounds : Int32? = if runtime.config.max_tool_rounds <=
              0 {
              None
            } else {
              Some(runtime.config.max_tool_rounds)
            }
            // Lazy MCP activation changes the tool set mid-life, so live MCP
            // tools enter the catalog as the bridge's own contribution group
            // (reserved names below keep static tools winning name
            // collisions). Pi does the same for its live tools. Shell
            // cancellation is port-level now: the composed ShellTools
            // registers a ToolCancellable facet, so an aborted turn kills the
            // spawned `sh -c` child without a host-side runtime decorator.
            @mcp.mcp_bridge_set_reserved_tools_json(
              mcp_bridge,
              Json::array(protected_names).stringify(),
            )
            let model_port : &@posoco.ModelPort = match model {
              Providers(router) => router as &@posoco.ModelPort
              Magpie(binding) =>
                binding.runtime.model_port() as &@posoco.ModelPort
            }
            let base_runtime = @runtime.PortRuntime(model=model_port)
            let mcp_runtime = @mcp.McpRuntime(
              bridge=mcp_bridge,
              fallback=base_runtime as &@runtime.Runtime,
            )
            // PTC: run_code is an ordinary manifest tool whose fixed binding
            // the kernel captures per operation; nested guest calls go
            // through the kernel child pipeline — schema validation, the
            // owner gate from bunraku's manifest `tool_call_owners`, the
            // composed hook chain (policy/plan_mode are regular extension
            // hooks), budget/depth, cancellation, attribution. The host owns
            // no name lists and hands no providers.
            let ptc_runtime = @bunraku.BunrakuRuntime(
              fallback=mcp_runtime as &@runtime.Runtime,
              call_observers=bunraku_call_observers,
              home=runtime.config.home,
            )
            // The mode owns the "ptc" status segment under bunraku's
            // namespace, the attribution the bar has always seen.
            let ptc_mode = CetasPtcMode(
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_bunraku",
              ),
            )
            let pi_runtime = @pi.PiRuntime(
              adaptor=pi,
              fallback=ptc_runtime as &@runtime.Runtime,
            )
            exts.push(ptc_runtime.extension())
            exts.push(ptc_mode as &@posoco.Extension)
            let agent = @posoco.Agent::with_runtime(
              exts~,
              config=@cetas_core.default_agent_config(
                max_tool_rounds~,
                system_prompt=Some(
                  @cetas_core.cetas_system_prompt(cwd=runtime.config.cwd),
                ),
              ),
              // The agent takes ownership of the session event system:
              // listeners registered before composition keep receiving in
              // registration order, and capabilities minted earlier stay
              // valid.
              events~,
              runtime=pi_runtime as &@runtime.Runtime,
            )
            profile_sink.bind(agent)
            pi_runtime.attach_control(agent.control())
            // pi custom session entries: every appendEntry projects as an observer
            // Custom event (source "pi", label = customType) at emission time.
            // Persistence rides Session.metadata["pi.custom_entries"] at turn end
            @pi.pi_adaptor_set_custom_entry_callback(pi, fn(
              custom_type,
              data_json,
            ) {
              let event : @posoco.TurnEvent = Custom(
                source="pi",
                label=custom_type,
                data=@json.parse(data_json) catch { _ => Json::null() },
              )
              observer.on_event(None, event)
            })
            // Pi ui bridge: ctx.ui rides the same TS callback pair JsUiPort uses, so
            // ui_request/ui_response/ui_render wire shapes match byte for byte and the
            // TS ask/render layer needs no new code. The adaptor consults the
            // callbacks only after this attach — earlier package-load or event-time
            // ui calls degrade to the adaptor's no-op defaults (confirm=false,
            // select/input=undefined, renders dropped) instead of crashing.
            @pi.pi_adaptor_set_ui_callbacks(
              pi,
              js_ui_request_fn_of(request_callback),
              js_ui_render_fn_of(render_callback),
            )
            // Recovery state/effects live for exactly the owning task-group
            // lifetime — the core-async one the guard and fuwaroid run on; the
            // The TypeScript host owns no scheduler loop.
            ratelimit.start(group=lifetime, agent~)
            // Publish the live router on the runtime so the background catalog
            // refresh can hot-swap provider slots in place (see
            // refresh_model_lists_live); the handle keeps the same instance.
            // Magpie managers are not hot-swapped: switching managers is a
            // recomposition.
            match model {
              Providers(router) => {
                runtime.live_router = Some(router)
                runtime.magpie_binding = None
              }
              Magpie(binding) => {
                runtime.magpie_binding = Some(binding)
                runtime.live_router = None
              }
            }
            // Manager segments are attributed to the host, so the capability
            // carries that owner.
            let manager_events = @cetas_core.mint_events_publisher(
              events,
              owner="cetas.model_manager",
            )
            model.manager_publish_status(manager_events)
            {
              agent,
              manager: model,
              manager_events,
              plan: plan_mode,
              home: runtime.config.home,
              observer,
              ratelimit,
              askquestion,
              tool_catalog,
              mcp: mcp_bridge,
              mcp_fs: context_fs,
              store,
              pi,
              pi_session: None,
              profile_sink,
              profile_session_id: "",
              model_restored_for: None,
              serve_close: close,
              serve_done: done,
              peer_host,
              peer_delegate: Some(subagents.delegate),
            }
          },
          serve=async fn(handle) {
            // Hold ONE run_scoped for the handle's serving lifetime; publish
            // only once the scope is active so background task admission works
            // from turn one. The scope body parks on the close queue until
            // cetas_js_shutdown retires the session.
            let published = Ref::{ val: false, }
            let outcome : Result[Unit, Error] = Ok(
              handle.agent.run_scoped(async fn(_agent) {
                published.val = true
                ready.put(Ok(handle))
                ignore(close.get())
              }),
            ) catch {
              error => Err(error)
            }
            match outcome {
              Ok(_) => Ok(())
              Err(error) =>
                match published.val {
                  // Startup failure: the create promise is still waiting on
                  // `ready` — reject it through the same seam as composition
                  // failure.
                  false => Err(error)
                  // After publication the create promise is already resolved
                  // and this owner promise is unobserved: it must never
                  // reject. Surface the failure through the observer channel
                  // and retire best-effort so the group still ends.
                  true => {
                    let event : @posoco.TurnEvent = Custom(
                      source="cetas-js.bridge",
                      label="serve_scope_failed",
                      data=Json::object(
                        Map::from_array([
                          ("message", Json::string(error.to_string())),
                        ]),
                      ),
                    )
                    handle.observer.on_event(None, event)
                    cetas_js_herdr_release()
                    Ok(())
                  }
                }
            }
          },
        )
      },
    )
    match ready.get() {
      Ok(handle) => handle
      Err(err) => raise err
    }
  }
}

///|
/// Async JS export for setup discovery.  It has no Agent side effects.
pub fn cetas_js_describe_setup(
  config : CetasJsConfig,
) -> @js_async.Promise[String] {
  cetas_js_runtime_describe_setup(CetasJsRuntime(config))
}

///|
#export_name("cetas_js_runtime_describe_setup")
pub fn cetas_js_runtime_describe_setup(
  runtime : CetasJsRuntime,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => { provider_setup_json(runtime) }
}

///|
/// Explicit provider-neutral model catalog refresh. An empty provider selector
/// refreshes all registered providers; a JSON array refreshes only those ids.
/// The process-lifetime cache is updated before setup JSON is returned, so a
/// subsequent `describe_setup` or Agent recomposition only reads cached data.
pub fn cetas_js_refresh_model_catalogs(
  config : CetasJsConfig,
  provider_ids_json : String,
) -> @js_async.Promise[String] {
  cetas_js_runtime_refresh_model_catalogs(
    CetasJsRuntime(config),
    provider_ids_json,
  )
}

///|
#export_name("cetas_js_runtime_refresh_model_catalogs")
pub fn cetas_js_runtime_refresh_model_catalogs(
  runtime : CetasJsRuntime,
  provider_ids_json : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    refresh_model_catalogs(runtime, provider_ids_json)
  }
}

///|
/// Background-safe live model-catalog refresh. Unlike the blocking
/// login-flow refresh above, this never evicts a provider on failure:
/// success updates the process and disk caches and hot-swaps the composed
/// agent's router slots in place (the router preserves the active
/// selection); failure keeps the current slots and records a warning
/// surfaced by `describe_setup`. Every non-cancelled outcome rides the
/// returned summary JSON `{"results":[{"provider","status","slots"?,"reason"?}]}`.
/// The caller's AbortSignal cancels the refresh coroutine — shutdown uses it
/// so a stalled provider fetch cannot outlive the host's exit drain.
#export_name("cetas_js_runtime_refresh_model_lists_live")
pub fn cetas_js_runtime_refresh_model_lists_live(
  runtime : CetasJsRuntime,
  provider_ids_json : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    refresh_model_lists_live(runtime, provider_ids_json)
  }
}

///|
/// Run provider-owned OAuth before composing an Agent. The app state machine
/// invokes this only from NeedsSetup; provider endpoint and credential details
/// stay inside the extension bridge.
pub fn cetas_js_login_provider(
  config : CetasJsConfig,
  provider_id : String,
  observer_callback : JsCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
  http_method : String,
) -> @js_async.Promise[String] {
  cetas_js_runtime_login_provider(
    CetasJsRuntime(config),
    provider_id,
    observer_callback,
    request_callback,
    cancel_check,
    http_method,
  )
}

///|
#export_name("cetas_js_runtime_login_provider")
pub fn cetas_js_runtime_login_provider(
  runtime : CetasJsRuntime,
  provider_id : String,
  observer_callback : JsCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
  http_method : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    login_provider(
      runtime, provider_id, observer_callback, request_callback, cancel_check, http_method,
    )
  }
}

///|
/// Validate Gateway discovery without mutating credentials or settings.
/// Errors deliberately omit URLs, authorization headers and response bodies.
#export_name("cetas_js_runtime_connect_magpie")
pub fn cetas_js_runtime_connect_magpie(
  _runtime : CetasJsRuntime,
  base_url : String,
  key : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let config = @magpie.MagpieConfig::MagpieConfig(
      base_url~,
      credential=if key == "" { None } else { Some(key) },
    ) catch {
      _ =>
        raise @posoco.CommandError::InvalidArgs(
          reason="invalid gateway address",
        )
    }
    let manager = @magpie.MagpieManager::MagpieManager(
      config~,
      transport=@magpie.magpie_http_transport(),
    )
    let _ = manager.refresh() catch {
      _ =>
        raise @posoco.CommandError::ExecutionFailed(
          "gateway connection or authentication failed",
        )
    }
    Json::object({ "connected": Json::boolean(true) }).stringify()
  }
}

///|
/// Stage the key after the host has persisted the new Gateway origin. The
/// previous value stays inside the MoonBit runtime and never reaches JS.
#export_name("cetas_js_runtime_commit_magpie_credential")
pub fn cetas_js_runtime_commit_magpie_credential(
  runtime : CetasJsRuntime,
  key : String,
) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    if runtime.magpie_credential_undo is Some(_) {
      raise @posoco.CommandError::ExecutionFailed(
        "gateway credential transaction is already pending",
      )
    }
    let store = credential_store(runtime)
    let previous = store.read(MAGPIE_PROVIDER_ID) catch {
      _ =>
        raise @posoco.CommandError::ExecutionFailed(
          "previous gateway credential cannot be read",
        )
    }
    runtime.magpie_credential_undo = Some((store, previous))
    errdefer {
      runtime.magpie_credential_undo = None
    }
    if key == "" {
      store.delete(MAGPIE_PROVIDER_ID) catch {
        _ =>
          raise @posoco.CommandError::ExecutionFailed(
            "gateway credential cannot be cleared",
          )
      }
    } else {
      store.write(
        MAGPIE_PROVIDER_ID,
        @oauth.ProviderCredential::ApiKey(
          @oauth.ApiKeyCredential::ApiKeyCredential(secret=key),
        ),
      ) catch {
        _ =>
          raise @posoco.CommandError::ExecutionFailed(
            "gateway credential cannot be saved",
          )
      }
    }
  }
}

///|
/// Finish a successful transaction or restore the previous credential.
/// A failed rollback retains its undo state for a later recovery attempt.
#export_name("cetas_js_runtime_finish_magpie_credential")
pub fn cetas_js_runtime_finish_magpie_credential(
  runtime : CetasJsRuntime,
  rollback : Bool,
) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    if runtime.magpie_credential_undo is Some((store, previous)) {
      if rollback {
        match previous {
          Some(credential) =>
            store.write(MAGPIE_PROVIDER_ID, credential) catch {
              _ =>
                raise @posoco.CommandError::ExecutionFailed(
                  "previous gateway credential could not be restored",
                )
            }
          None =>
            store.delete(MAGPIE_PROVIDER_ID) catch {
              _ =>
                raise @posoco.CommandError::ExecutionFailed(
                  "previous gateway credential could not be cleared",
                )
            }
        }
      }
      runtime.magpie_credential_undo = None
    }
  }
}

///|
extern "js" fn js_signal_on_abort(
  signal : @js_async.AbortSignal,
  cb : () -> Unit,
) -> Unit =
  #| (signal, cb) => {
  #|   if (!signal.aborted) signal.addEventListener("abort", cb, { once: true });
  #| }

///|
extern "js" fn js_signal_remove_abort_listener(
  signal : @js_async.AbortSignal,
  cb : () -> Unit,
) -> Unit =
  #| (signal, cb) => signal.removeEventListener("abort", cb)

///|
fn[T] promise_from_cancellable_async(
  signal : @js_async.AbortSignal,
  f : async () -> T,
) -> @js_async.Promise[T] {
  @js_async.Promise::from_async(abort_signal=signal) <| () => {
    // from_async registers cancellation before running this body, but its
    // listener only marks the coroutine runnable. Pump the scheduler after it.
    fn wake() {
      ignore(@js_async.Promise::from_async(() => ()))
    }
    js_signal_on_abort(signal, wake)
    defer js_signal_remove_abort_listener(signal, wake)
    f()
  }
}

///|
/// Parse the host-supplied image attachment JSON: an array of
/// `{"media_type": "...", "data": "<base64|url>"}` objects. An empty string
/// means no attachments. Malformed entries are skipped, not fatal — the
/// `@path` text mention still reaches the model either way.
fn parse_image_attachments(images_json : String) -> Array[@posoco.Content] {
  let images : Array[@posoco.Content] = []
  if images_json.trim().length() == 0 {
    return images
  }
  let parsed = @json.parse(images_json) catch { _ => return images }
  match parsed {
    Json::Array(items) =>
      for item in items {
        match item {
          Json::Object(fields) => {
            let media_type = match fields.get("media_type") {
              Some(Json::String(value)) => value
              _ => continue
            }
            let data = match fields.get("data") {
              Some(Json::String(value)) => value
              _ => continue
            }
            images.push(@posoco.Content::Image(media_type~, data~))
          }
          _ => ()
        }
      }
    _ => ()
  }
  images
}

///|
/// Whether the active model slot advertises the `image_in` capability. The
/// TS host calls this before attaching `@path` images: a "false" answer
/// means attach nothing and warn (switch model via /model), matching the
/// Codex CLI attach-time gate.
#export_name("cetas_js_active_model_supports_images")
pub fn cetas_js_active_model_supports_images(handle : CetasJsAgent) -> String {
  if handle.manager.manager_supports_images() {
    "true"
  } else {
    "false"
  }
}

///|
/// Discriminated outcome of one Agent turn at the JS boundary. `Busy` carries
/// the incumbent operation identity so a losing caller can wait for that exact
/// operation's settled boundary and re-attempt admission — nothing core
/// already admitted is ever rerun.
priv enum RunTurnOutcome {
  Transcript(String)
  Busy(String, String)
}

///|
/// A Busy admission loss leaves the incumbent operation's pi display intact
/// and reports who holds the agent instead of raising a stringified error.
async fn run_turn_outcome(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
  session_id : String,
) -> RunTurnOutcome {
  let images = parse_image_attachments(images_json)
  handle.plan.set_session_name(session_id)
  // Pi session_start fires once per session id: the first turn that names
  // a session emits it (fire-and-forget, never awaited), later turns skip.
  // pi's reason: a fresh session is "new", a switch away from a previously
  // started session is "resume"; previousSessionFile has no cetas
  // equivalent and stays omitted.
  let pi_new_session = match handle.pi_session {
    Some(id) => id != session_id
    None => true
  }
  if pi_new_session {
    let reason = match handle.pi_session {
      Some(_) => "resume"
      None => "new"
    }
    // Existing journals may also be opened as the process's first session.
    // Fresh sessions have no saved selection and leave the manager unchanged.
    // A session the host already eager-restored at switch time is skipped, so
    // the user's explicit post-resume /model choice is never overridden here.
    if handle.model_restored_for != Some(session_id) {
      ignore(restore_session_model_selection(handle, session_id))
    }
    // Restore persisted pi custom entries before handlers see session_start
    // so package state (e.g. pi-web-access search caches) survives restarts.
    seed_pi_custom_entries(handle, session_id)
    emit_pi_session_start(handle, session_id, reason)
    handle.pi_session = Some(session_id)
  }
  let result : Result[String, Error] = Ok(
    @cetas_core.run_prompt(handle.agent, prompt, session_id, images~),
  ) catch {
    err => Err(err)
  }
  match result {
    Ok(text) => {
      // Persist pi custom entries appended during the turn(s) before the
      // agent boundary (agent_end handlers may still appendEntry; those
      // ride the next turn's save).
      persist_pi_custom_entries(handle, session_id)
      // Pi agent boundary: agent_end/agent_settled fire only when no
      // queued follow-up will continue the run (pi loop-drain semantics).
      if handle.agent.control().pending_follow_ups() == 0 {
        handle.pi.events.emit_agent_boundary()
      }
      Transcript(text)
    }
    // Structured busy boundary: from_async rejects with err.to_string(),
    // which would erase the operation identity. A Busy admission loss is
    // reported to the TS bridge as the incumbent's operation identity, and
    // the in-flight core operation (e.g. a wakeup turn) keeps its own pi
    // display untouched.
    Err(@posoco.AgentError::Busy(operation_id~, session~)) =>
      Busy(operation_id, session)
    Err(err) => {
      handle.pi.events.reset_agent_run()
      raise err
    }
  }
}

///|
/// The envelope distinguishes a transcript from a competing core operation
/// without interpreting the assistant's text.
#export_name("cetas_js_run_turn_result")
pub fn cetas_js_run_turn_result(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    match run_turn_outcome(handle, prompt, images_json, session_id) {
      Transcript(text) =>
        Json::object(
          Map::from_array([
            ("kind", Json::string("transcript")),
            ("transcript", Json::string(text)),
          ]),
        ).stringify()
      Busy(operation_id, session) =>
        Json::object(
          Map::from_array([
            ("kind", Json::string("busy")),
            ("operation_id", Json::string(operation_id)),
            ("session", Json::string(session)),
          ]),
        ).stringify()
    }
  }
}

///|
/// Resume a session's interrupted turn from its persisted transcript. The
/// pi session bookkeeping matches `cetas_js_run_turn_result` (session naming,
/// session_start reason, persisted custom entries); only the Agent entry
/// differs — `resume_turn` instead of a fresh user prompt.
#export_name("cetas_js_resume_turn")
pub fn cetas_js_resume_turn(
  handle : CetasJsAgent,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    handle.plan.set_session_name(session_id)
    let pi_new_session = match handle.pi_session {
      Some(id) => id != session_id
      None => true
    }
    if pi_new_session {
      let reason = match handle.pi_session {
        Some(_) => "resume"
        None => "new"
      }
      // Same guard as the turn path: a session the host already
      // eager-restored at switch time is never force-switched again here.
      if handle.model_restored_for != Some(session_id) {
        ignore(restore_session_model_selection(handle, session_id))
      }
      seed_pi_custom_entries(handle, session_id)
      emit_pi_session_start(handle, session_id, reason)
      handle.pi_session = Some(session_id)
    }
    let result : Result[String, Error] = Ok(
      @cetas_core.run_resume(handle.agent, session_id),
    ) catch {
      err => Err(err)
    }
    match result {
      Ok(text) => {
        persist_pi_custom_entries(handle, session_id)
        if handle.agent.control().pending_follow_ups() == 0 {
          handle.pi.events.emit_agent_boundary()
        }
        text
      }
      Err(err) => {
        handle.pi.events.reset_agent_run()
        raise err
      }
    }
  }
}

///|
/// Permanently invalidate recoveries recorded before a host context change.
#export_name("cetas_js_cancel_pending_ratelimit")
pub fn cetas_js_cancel_pending_ratelimit(handle : CetasJsAgent) -> Unit {
  handle.ratelimit.cancel_pending()
}

///|
/// Give the Agent's own scheduler one round on the JS target.
///
/// The js target runs no background scheduler (the same fact `pi_wait_string`
/// above depends on): a coroutine woken by a `Cond` broadcast is only marked
/// ready, and nothing runs it until some MoonBit async operation reschedules
/// the loop. A host callback that admits core work has to ask for that round
/// itself, or the work waits for unrelated async traffic to tick the loop.
/// `Promise::from_async` reschedules the loop when it is created, which is
/// exactly the round this needs; its result is discarded.
fn js_host_scheduling_round() -> Unit {
  ignore(@js_async.Promise::from_async() <| () => { () })
}

///|
/// Hand one accepted inbound peer envelope to the session's WakeupPort. The
/// Agent's pump runs the turn; this entry point never interrupts a running
/// tool and never mutates the transcript directly.
///
/// Admission only marks the pump coroutine ready, so an accepted envelope also
/// asks for a scheduling round right here: nothing else would run the pump of
/// an idle session on the js target, and the sender would time out with its
/// ticket still pending. The transport keeps its synchronous admission verdict.
#export_name("cetas_js_peer_deliver")
pub fn cetas_js_peer_deliver(
  handle : CetasJsAgent,
  session : String,
  tag : String,
  envelope : String,
) -> Bool {
  let admitted = match handle.peer_host {
    Some(host) => host.deliver(session, tag, envelope)
    None => false
  }
  if admitted {
    js_host_scheduling_round()
  }
  admitted
}

///|
/// Run one bounded, read-only inbound `peer_delegate` task through this
/// session's child composer and resolve the summary envelope
/// (`{"ok":true,"text":…}` or `{"ok":false,"error":…}`). The task runs in its
/// own child session: it never enters the main transcript, never approves
/// anything, and is cancelled when the deadline expires.
#export_name("cetas_js_peer_delegate")
pub fn cetas_js_peer_delegate(
  handle : CetasJsAgent,
  task : String,
  timeout_ms : Int32,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let (ok, text) = match handle.peer_delegate {
      Some(delegate) =>
        match delegate.run(task, timeout_ms) {
          Ok(summary) => (true, summary)
          Err(reason) => (false, reason)
        }
      None => (false, "peer delegation is not composed for this session")
    }
    let fields : Map[String, Json] = Map::from_array([("ok", Json::boolean(ok))])
    if ok {
      fields["text"] = Json::string(text)
    } else {
      fields["error"] = Json::string(text)
    }
    Json::object(fields).stringify()
  }
}

///|
/// Bind the host's active window session for Wakeup admission (the empty
/// string clears). Synchronous and safe while idle: never raises, never
/// cancels an admitted operation, and a real change drops the previous
/// window's pending tickets. The host binds at Agent creation — before any
/// pump turn can run — on every session switch and redirect, and clears at
/// teardown.
#export_name("cetas_js_set_active_session")
pub fn cetas_js_set_active_session(
  handle : CetasJsAgent,
  session_id : String,
) -> Unit {
  handle.agent.set_active_session(
    if session_id == "" {
      None
    } else {
      Some(session_id)
    },
  )
  // The non-blocking ask extension addresses its turn-end wakeup request at
  // one session; keep it in step with the Agent's bound window.
  handle.askquestion.set_session(session=session_id)
  handle.profile_session_id = session_id
}

///|
/// Shut down the long-lived agent. Cleanup failures reject the returned
/// Promise and remain visible to the JS host.
#export_name("cetas_js_shutdown")
pub fn cetas_js_shutdown(handle : CetasJsAgent) -> @js_async.Promise[Unit] {
  @js_async.Promise::from_async() <| () => {
    // acp retirement order: agent shutdown first — extensions' on_shutdown
    // runs there, stopping flushers and doing the final drain — then the
    // close signal wakes the parked serving scope, whose exit re-enters the
    // idempotent Agent shutdown and ends the lifetime group with its tasks.
    handle.agent.shutdown()
    handle.serve_close.put(())
    // Queue closure is the broadcast completion signal: retirement must
    // also drain background tasks before the host can switch credentials.
    ignore(handle.serve_done.get() catch { _ => () })
  }
}

///|
/// Best-effort herdr authority release for exits that never reach Agent
/// shutdown (composition failure after the reporter's initial idle report).
/// Env-gated like detect(); the spawn seam never raises.
#export_name("cetas_js_herdr_release")
pub fn cetas_js_herdr_release() -> Unit {
  match @herdr.HerdrReporter::from_env() {
    Some(reporter) => reporter.release()
    None => ()
  }
}

///|
/// Request an abort of the active run (the JS host's ESC interrupt).
/// Synchronous and idempotent: the abort is enqueued into the control
/// mailbox and the loop observes it at its next safe point, so the pending
/// `cetas_js_run_turn_result` Promise then resolves with the partial transcript
/// instead of rejecting. The returned `EnqueueOutcome` string tells the host
/// which case fired (`Accepted`, `AbortAlreadyRequested`, `RejectedStale`).
#export_name("cetas_js_abort_turn")
pub fn cetas_js_abort_turn(handle : CetasJsAgent) -> String {
  handle.agent.control().abort_active(Some("user interrupt (esc)")).to_string()
}

///|
/// Run the Agent-level server compaction for one session (the host's
/// `/compact` entry). The caller's AbortSignal cancels the coroutine and its
/// in-flight compact request. Never rejects — the JSON envelope keeps
/// outcomes typed across the FFI: `ok:true` carries the committed outcome,
/// `ok:false` carries a machine-readable `error_kind` (`cancelled` when the
/// operation was cancelled — detected from coroutine cancellation state, not
/// provider text — `auto_compact_failed`, or `error`) plus a `detail`.
#export_name("cetas_js_compact_session")
pub fn cetas_js_compact_session(
  handle : CetasJsAgent,
  session_id : String,
  signal : @js_async.AbortSignal,
) -> @js_async.Promise[String] {
  promise_from_cancellable_async(signal) <| () => {
    let attempted = Ok(@cetas_core.run_compact(handle.agent, session_id)) catch {
      err => Err(err)
    }
    match attempted {
      Ok(outcome) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(true)),
            ("final_session_id", Json::string(outcome.final_session_id)),
            ("mode", Json::string(outcome.mode)),
            ("messages_after", Json::number(outcome.messages_after.to_double())),
          ]),
        ).stringify()
      Err(@posoco.AgentError::Cancelled(detail)) =>
        compact_error_envelope("cancelled", detail)
      Err(@posoco.AgentError::AutoCompactFailed(detail)) =>
        compact_error_envelope("auto_compact_failed", detail)
      Err(other) => {
        // A signal-driven cancel surfaces as whatever typed error the inner
        // layers replaced the coroutine cancellation with; the coroutine
        // state is the authoritative classifier.
        let kind = if @async.is_being_cancelled() {
          "cancelled"
        } else {
          "error"
        }
        compact_error_envelope(kind, other.to_string())
      }
    }
  }
}

///|
fn compact_error_envelope(kind : String, detail : String) -> String {
  Json::object(
    Map::from_array([
      ("ok", Json::boolean(false)),
      ("error_kind", Json::string(kind)),
      ("detail", Json::string(detail)),
    ]),
  ).stringify()
}

///|
/// Queue a user message as a follow-up on the active run. The Agent drains
/// queued follow-ups one at a time at turn boundaries, driving a full new
/// turn per message; the host renders each drained turn via its normal
/// TurnStarted observer events. Returns the `EnqueueOutcome` string
/// (`Accepted(...)` / `RejectedStale(...)` / `RejectedQueueFull(depth=...)`)
/// so the host can fall back to a fresh turn when the run just ended.
#export_name("cetas_js_enqueue_follow_up")
pub fn cetas_js_enqueue_follow_up(
  handle : CetasJsAgent,
  prompt : String,
  images_json : String,
) -> String {
  let blocks : Array[@posoco.Content] = [@posoco.Content::Text(prompt)]
  for image in parse_image_attachments(images_json) {
    blocks.push(image)
  }
  let message : @posoco.Message = @posoco.Message::UserMessage(content=blocks)
  handle.agent.control().enqueue_follow_up(message).to_string()
}

///|
/// Rewind a persisted session: drop stored messages at `from_index` and
/// after, keeping `[0, from_index)` (SessionStore::truncate semantics — the
/// metadata line is preserved and out-of-range indexes are clamped). Returns
/// `{"ok":true}` on success; storage failures are encoded as
/// `{"ok":false,"error":"SessionError::..."}` instead of a Promise rejection
/// so the host can render them like command outcomes.
#export_name("cetas_js_rewind")
pub fn cetas_js_rewind(
  handle : CetasJsAgent,
  session_id : String,
  from_index : Int32,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let outcome : Result[Unit, Error] = Ok(
      ignore(handle.agent.rewind_session(session_id, from_index)),
    ) catch {
      err => Err(err)
    }
    match outcome {
      Ok(_) =>
        Json::object(Map::from_array([("ok", Json::boolean(true))])).stringify()
      Err(err) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(false)),
            ("error", Json::string(err.to_string())),
          ]),
        ).stringify()
    }
  }
}

///|
fn command_type_to_json(ctype : @port.CommandType) -> Json {
  let tag = match ctype {
    Action => "action"
    Toggle => "toggle"
    Select => "select"
    Input => "input"
    MultiStep => "multi_step"
  }
  Json::string(tag)
}

///|
fn param_type_to_json(ptype : @port.ParamType) -> Json {
  let tag = match ptype {
    Str => "str"
    Int => "int"
    Bool => "bool"
    Strs => "strs"
  }
  Json::string(tag)
}

///|
fn ui_hint_to_json(hint : @port.UiHint) -> Json {
  let tag = match hint {
    RefreshModelList => "refresh_model_list"
    RefreshSettings => "refresh_settings"
    ClosePanel => "close_panel"
    Toast => "toast"
    None => "none"
  }
  Json::string(tag)
}

///|
fn command_param_to_json(p : @port.CommandParam) -> Json {
  let fields : Array[(String, Json)] = [
    ("name", Json::string(p.name)),
    ("label", Json::string(p.label)),
    ("description", Json::string(p.description)),
    ("ptype", param_type_to_json(p.ptype)),
    ("required", Json::boolean(p.required)),
    ("positional", Json::boolean(p.positional)),
  ]
  match p.default {
    Some(v) => fields.push(("default", v))
    None => ()
  }
  match p.choices {
    Some(cs) => {
      let arr : Array[Json] = []
      for c in cs {
        arr.push(Json::string(c))
      }
      fields.push(("choices", Json::array(arr)))
    }
    None => ()
  }
  Json::object(Map::from_array(fields))
}

///|
fn command_def_to_json(def : @port.CommandDef) -> Json {
  let params_arr : Array[Json] = []
  for p in def.params {
    params_arr.push(command_param_to_json(p))
  }
  let aliases_arr : Array[Json] = []
  for a in def.aliases {
    aliases_arr.push(Json::string(a))
  }
  let fields : Array[(String, Json)] = [
    ("id", Json::string(def.id)),
    ("label", Json::string(def.label)),
    ("description", Json::string(def.description)),
    ("category", Json::string(def.category)),
    ("ctype", command_type_to_json(def.ctype)),
    ("params", Json::array(params_arr)),
    ("aliases", Json::array(aliases_arr)),
    ("visible", Json::boolean(def.visible)),
  ]
  match def.shortcut {
    Some(s) => fields.push(("shortcut", Json::string(s)))
    None => ()
  }
  match def.icon {
    Some(i) => fields.push(("icon", Json::string(i)))
    None => ()
  }
  match def.metadata {
    Some(m) => fields.push(("metadata", m))
    None => ()
  }
  Json::object(Map::from_array(fields))
}

///|
fn command_outcome_to_json(outcome : @port.CommandOutcome) -> Json {
  match outcome {
    Success(feedback~, structured~, ui_hint~) => {
      let fields : Array[(String, Json)] = [
        ("type", Json::string("success")),
        ("feedback", Json::string(feedback)),
      ]
      match structured {
        Some(s) => fields.push(("structured", s))
        None => ()
      }
      match ui_hint {
        Some(h) => fields.push(("ui_hint", ui_hint_to_json(h)))
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
    Failure(reason~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("failure")),
          ("reason", Json::string(reason)),
        ]),
      )
    NeedsInput(prompt~) =>
      Json::object(
        Map::from_array([
          ("type", Json::string("needs_input")),
          ("prompt", Json::string(prompt)),
        ]),
      )
  }
}

///|
/// Enumerate all commands (built-in + extension) as a JSON array string.
/// Each entry is a serialized CommandDef. Synchronous: Agent::commands() does
/// no IO and returns the composed command ports.
#export_name("cetas_js_list_commands")
pub fn cetas_js_list_commands(handle : CetasJsAgent) -> String {
  let ports = handle.agent.commands()
  let defs : Array[Json] = []
  // The neutral `/model` entry stays first under every manager: Magpie
  // managers serve it through the bridge's aliasing, not a port command.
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
  for port in ports {
    for def in port.commands() {
      defs.push(command_def_to_json(def))
    }
  }
  Json::array(defs).stringify()
}

///|
/// The tool-name → extension-id catalog as a JSON object string, e.g.
/// `{"read_file":"posoco_ext_read", ...}`; `"{}"` when the
/// composition contributes no tools. Synchronous: the catalog is a
/// composition-time snapshot (see `cetas_js_runtime_create_agent`), so the
/// TS host can render `ext:tool_name` titles without per-event attribution.
#export_name("cetas_js_tool_catalog")
pub fn cetas_js_tool_catalog(handle : CetasJsAgent) -> String {
  let entries : Map[String, Json] = Map::from_array([])
  for name, ext_id in handle.tool_catalog {
    entries[name] = Json::string(ext_id)
  }
  Json::object(entries).stringify()
}

///|
/// Persist the router's current selection into `~/.cetas/settings.json` after
/// a successful `/model`, `/effort`, or `/decision` so it survives restarts.
/// The conversation keys (`model`, `reasoning_effort`) and the decision key
/// (`decision_model`) are written independently; each merge preserves the
/// other's key. A persistence failure never overturns the already-committed
/// in-memory switch: it surfaces as one observer `Custom` warning and the
/// command result stands.
async fn persist_active_model_selection(handle : CetasJsAgent) -> Unit noraise {
  @cetas_core.write_active_model_selection(
    @workspace.JsWorkspaceFs(),
    home=handle.home,
    @cetas_core.ActiveModelSelection::from_current(
      handle.manager.manager_active_model_id(),
      handle.manager.manager_active_effort(),
    ),
  ) catch {
    _ =>
      handle.observer.on_event(
        None,
        Custom(
          source="cetas-js.bridge",
          label="active_model_persist_failed",
          data=Json::object(
            Map::from_array([
              (
                "message",
                Json::string(
                  "Failed to persist the active model selection to ~/.cetas/settings.json; the change is active for this session only.",
                ),
              ),
            ]),
          ),
        ),
      )
  }
  // The decision selection exists only on the providers manager; a Magpie
  // session never touches the key, so the providers decision choice survives
  // a Magpie `/model` persist untouched.
  match handle.manager {
    Providers(router) =>
      @cetas_core.write_active_decision_model_selection(
        @workspace.JsWorkspaceFs(),
        home=handle.home,
        match router.active_decision_slot_id() {
          "" => None
          slot_id => Some(@cetas_core.ActiveDecisionSelection(slot_id))
        },
      ) catch {
        _ =>
          handle.observer.on_event(
            None,
            Custom(
              source="cetas-js.bridge",
              label="active_model_persist_failed",
              data=Json::object(
                Map::from_array([
                  (
                    "message",
                    Json::string(
                      "Failed to persist the decision model selection to ~/.cetas/settings.json; the change is active for this session only.",
                    ),
                  ),
                ]),
              ),
            ),
          )
      }
    Magpie(_) => ()
  }
}

///|
/// The `/mcp` command with `action:"login"` handled host-side: the
/// interactive OAuth chain needs the host's credential store and observer
/// wiring, which the bridge's read-only status command knows nothing about.
/// Returns None for every other shape (including other `mcp` actions) so
/// dispatch falls through to the owning port unchanged.
async fn mcp_login_command_outcome(
  handle : CetasJsAgent,
  id : String,
  args : Json,
) -> @port.CommandOutcome? noraise {
  if id != "mcp" {
    return None
  }
  let fields = match args {
    Json::Object(fields) => fields
    _ => return None
  }
  match fields.get("action") {
    Some(Json::String("login")) => ()
    _ => return None
  }
  let server = match fields.get("server") {
    Some(Json::String(server)) if server.trim().length() > 0 => server
    _ =>
      return Some(
        @port.CommandOutcome::Failure(reason="login requires a server name"),
      )
  }
  // Login is one-shot: the store, transport, and UI adapter are built here,
  // not retained on the handle.
  let outcome = @mcp_host.cetas_mcp_login(
    handle.mcp,
    server,
    handle.mcp_fs,
    handle.home,
    @oauth.DefaultOAuthHttpTransport::DefaultOAuthHttpTransport(),
    JsMcpAuthInteraction(handle.observer),
  )
  Some(
    match outcome {
      Ok(feedback) =>
        @port.CommandOutcome::Success(
          feedback~,
          structured=None,
          ui_hint=Some(@port.UiHint::None),
        )
      Err(reason) => @port.CommandOutcome::Failure(reason~)
    },
  )
}

///|
/// Invoke a command by id. Routes to the first CommandPort that declares it.
/// Returns a CommandOutcome as JSON. Unknown ids yield Failure (not a Promise
/// rejection) so the TS host can render uniformly. Errors raised by invoke
/// (CommandError::InvalidArgs / ExecutionFailed) become Promise rejections.
#export_name("cetas_js_invoke_command")
pub fn cetas_js_invoke_command(
  handle : CetasJsAgent,
  id : String,
  args_json : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let args = @json.parse(args_json) catch {
      _ =>
        raise @posoco.CommandError::InvalidArgs(
          reason="command arguments must be valid JSON",
        )
    }
    // Profile commands are session-scoped. Inject the host-bound current
    // session id, never ask the user to supply an internal identifier.
    let args = if id == "profiles" || id == "profile" {
      let fields : Map[String, Json] = match args {
        Json::Object(fields) => fields
        _ => Map::from_array([])
      }
      fields["session_id"] = Json::string(handle.profile_session_id)
      Json::object(fields)
    } else {
      args
    }
    // `/mcp login <server>` never reaches the ports loop: the bridge's own
    // `mcp` command is read-only and would reject the action.
    match mcp_login_command_outcome(handle, id, args) {
      Some(outcome) => return command_outcome_to_json(outcome).stringify()
      None => ()
    }
    if id == "quota" {
      match handle.manager {
        Magpie(binding) => {
          let refresh = match args {
            Json::Object(fields) => fields.get("refresh") is Some(Json::True)
            _ => false
          }
          let intelligence = binding.runtime.intelligence()
          let snapshot = try {
            if refresh {
              intelligence.refresh_quota_cards()
            } else {
              intelligence.quota_snapshot(kept=true)
            }
          } catch {
            _ =>
              return command_outcome_to_json(
                @port.CommandOutcome::Failure(
                  reason="Magpie quota unavailable or forbidden",
                ),
              ).stringify()
          }
          let cards = snapshot.cards.map(fn(card) {
            let windows : Array[Json] = match card.windows {
              Some(values) =>
                values.map(fn(w) {
                  Json::object({
                    "name": Json::string(w.name),
                    "used": match w.used {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "remaining": match w.remaining {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "display": match w.display {
                      Some(v) => Json::string(v)
                      None => Json::null()
                    },
                    "resets_at": match w.resets_at {
                      Some(v) => Json::string(v)
                      None => Json::null()
                    },
                    "amount": match w.amount {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                    "limit": match w.limit {
                      Some(v) => Json::number(v)
                      None => Json::null()
                    },
                  })
                })
              None => []
            }
            Json::object({
              "provider": Json::string(card.provider),
              "name": match card.name {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "plan": match card.plan {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "error": match card.error {
                Some(_) => Json::string("unavailable")
                None => Json::null()
              },
              "read_at": match card.read_at {
                Some(v) => Json::string(v)
                None => Json::null()
              },
              "windows": Json::array(windows),
            })
          })
          return command_outcome_to_json(
            @port.CommandOutcome::Success(
              feedback="Magpie quota snapshot",
              structured=Some(
                Json::object({
                  "manager": Json::string("magpie"),
                  "kept": Json::boolean(snapshot.kept),
                  "cards": Json::array(cards),
                }),
              ),
              ui_hint=None,
            ),
          ).stringify()
        }
        Providers(_) =>
          return command_outcome_to_json(
            @port.CommandOutcome::Success(
              feedback="Provider quota details are available in /model quick-pick where supported",
              structured=Some(
                Json::object({
                  "manager": Json::string("providers"),
                  "cards": Json::array([]),
                }),
              ),
              ui_hint=None,
            ),
          ).stringify()
      }
    }
    // Interactive manager-specific semantics are confined to the adapter.
    // Persist and publish successful neutral model/effort commands equally.
    match
      handle.manager.manager_intercept_model_command(handle.agent, id, args) {
      Some(outcome) => {
        match outcome {
          Success(..) => {
            persist_active_model_selection(handle)
            handle.manager.manager_publish_status(handle.manager_events)
          }
          _ => ()
        }
        return command_outcome_to_json(outcome).stringify()
      }
      None => ()
    }
    let ports = handle.agent.commands()
    let mut result_json = ""
    let mut found = false
    for port in ports {
      if !found {
        let owns = port.commands().iter().any(fn(def) { def.id == id })
        if owns {
          let outcome = port.invoke(id, args)
          result_json = command_outcome_to_json(outcome).stringify()
          if id == "model" || id == "effort" || id == "decision" {
            match outcome {
              Success(..) => {
                persist_active_model_selection(handle)
                handle.manager.manager_publish_status(handle.manager_events)
              }
              _ => ()
            }
          }
          found = true
        }
      }
    }
    if !found {
      let miss = @port.CommandOutcome::Failure(
        reason="command not found: \{id}",
      )
      result_json = command_outcome_to_json(miss).stringify()
    }
    result_json
  }
}

///|
/// Load one pi extension entry (file URL) into the runtime's singleton
/// adaptor. Resolves `{"ok":true,"total_tools":N}` or
/// `{"ok":false,"error":...}` and never rejects, so the host can aggregate
/// per-package failures. Runs on from_async's own coroutine, so the load
/// Promise is suspended properly here (unlike the turn path, where adaptor
/// Promises must stay fire-and-forget).
#export_name("cetas_js_pi_load_package")
pub fn cetas_js_pi_load_package(
  runtime : CetasJsRuntime,
  entry_file_url : String,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let pi = ensure_pi_adaptor(runtime)
    let outcome : Result[String, @pi.JsPromiseError] = Ok(
      pi_wait_string(@pi.pi_adaptor_load(pi, entry_file_url)),
    ) catch {
      err => Err(err)
    }
    match outcome {
      Ok(_) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(true)),
            (
              "total_tools",
              Json::number(@pi.pi_adaptor_tool_count(pi).to_double()),
            ),
          ]),
        ).stringify()
      Err(@pi.JsPromiseError::Rejected(reason)) =>
        Json::object(
          Map::from_array([
            ("ok", Json::boolean(false)),
            ("error", Json::string(reason)),
          ]),
        ).stringify()
    }
  }
}

///|
/// The adaptor's live pi tool catalog as JSON; `[]` before any load.
#export_name("cetas_js_pi_catalog_json")
pub fn cetas_js_pi_catalog_json(runtime : CetasJsRuntime) -> String {
  match runtime.pi {
    Some(pi) => @pi.pi_adaptor_catalog_json(pi)
    None => "[]"
  }
}
