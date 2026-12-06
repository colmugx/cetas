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
