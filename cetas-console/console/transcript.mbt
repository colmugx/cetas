///|
/// One replayed tool call whose result is patched in when its ToolMessage
/// arrives later in the transcript.
priv struct ReplayTool {
  turn_id : String
  call_id : String
  name : String
  args : Json
  item_index : Int32
  mut status : String
  mut result : String
}

///|
fn content_text(contents : Array[@kernel.Content]) -> String {
  let builder = StringBuilder()
  let mut first = true
  for content in contents {
    match content {
      @kernel.Content::Text(text) => {
        if first {
          first = false
        } else {
          builder.write_char('\n')
        }
        builder.write_string(text)
      }
      _ => ()
    }
  }
  builder.to_string()
}

///|
fn replay_tool_json(tool : ReplayTool) -> Json {
  Json::object(
    Map::from_array([
      ("kind", Json::string("tool")),
      ("turnId", Json::string(tool.turn_id)),
      ("callId", Json::string(tool.call_id)),
      ("name", Json::string(tool.name)),
      ("status", Json::string(tool.status)),
      ("args", tool.args),
      ("result", Json::string(tool.result)),
    ]),
  )
}

///|
pub fn transcript_empty_json() -> Json {
  Json::object(
    Map::from_array([("items", Json::array([])), ("context", Json::null())]),
  )
}

///|
priv struct SkillActivation {
  name : String
  failed : Bool
  error : String
}

///|
fn skill_unescape_xml(text : String) -> String {
  if !text.contains("&") {
    return text
  }
  text
  .replace_all(old="&lt;", new="<")
  .replace_all(old="&gt;", new=">")
  .replace_all(old="&quot;", new="\"")
  .replace_all(old="&apos;", new="'")
  .replace_all(old="&amp;", new="&")
}

///|
fn skill_envelope_attr(tag : String, name : String) -> String? {
  let needle = name + "=\""
  match tag.find(needle) {
    Some(i) => {
      let start = i + needle.length()
      let rest = tag[start:].to_owned()
      match rest.find("\"") {
        Some(end) => Some(rest[:end].to_owned())
        None => None
      }
    }
    None => None
  }
}

///|
fn collect_skill_activations(
  text : String,
  ns : String,
  found : Array[SkillActivation],
) -> Unit {
  let open_prefix = "<" + ns + "-context"
  let close_marker = "</" + ns + "-context>"
  let mut pos = 0
  while pos < text.length() {
    let rest = text[pos:].to_owned()
    let idx = match rest.find(open_prefix) {
      Some(i) => pos + i
      None => break
    }
    let after = text[idx:].to_owned()
    let gt = match after.find(">") {
      Some(i) => i
      None => break
    }
    let tag = after[:gt + 1].to_owned()
    let kind = skill_envelope_attr(tag, "type").unwrap_or("")
    if kind == "skill_activation" || kind == "skill_activation_error" {
      let source = skill_envelope_attr(tag, "source").unwrap_or("")
      let name = if source.has_prefix("skill:") {
        source[6:].to_owned()
      } else {
        skill_envelope_attr(tag, "name").unwrap_or("")
      }
      let body_start = idx + gt + 1
      let body_after = text[body_start:].to_owned()
      let close_idx = match body_after.find(close_marker) {
        Some(i) => body_start + i
        None => text.length()
      }
      if !name.is_empty() {
        let content = text[body_start:close_idx].to_owned().trim().to_owned()
        let failed = kind == "skill_activation_error"
        found.push({
          name,
          failed,
          error: if failed {
            skill_unescape_xml(content)
          } else {
            ""
          },
        })
      }
      pos = if close_idx < text.length() {
        close_idx + close_marker.length()
      } else {
        text.length()
      }
    } else {
      pos = idx + open_prefix.length()
    }
  }
}

///|
fn parse_host_skill_activations(
  text : String,
) -> (Array[SkillActivation], String) {
  let found : Array[SkillActivation] = []
  let marker = "<activated-skill"
  let close_marker = "</activated-skill>"
  let mut pos = 0
  let mut last_name = ""
  let mut last_end = 0
  while pos < text.length() {
    let rest = text[pos:].to_owned()
    let idx = match rest.find(marker) {
      Some(i) => pos + i
      None => break
    }
    let after = text[idx:].to_owned()
    let gt = match after.find(">") {
      Some(i) => i
      None => break
    }
    let tag = after[:gt + 1].to_owned()
    let name = skill_envelope_attr(tag, "name").unwrap_or("")
    let body_start = idx + gt + 1
    let body_after = text[body_start:].to_owned()
    let close_idx = match body_after.find(close_marker) {
      Some(i) => body_start + i
      None => text.length()
    }
    let end = if close_idx < text.length() {
      close_idx + close_marker.length()
    } else {
      text.length()
    }
    if !name.is_empty() {
      found.push({ name, failed: false, error: "", })
      last_name = name
      last_end = end
    }
    pos = end
  }
  let mut residual = ""
  if last_end < text.length() && !last_name.is_empty() {
    let tail = text[last_end:].to_owned().trim().to_owned()
    if !tail.is_empty() && tail != "Follow the activated skill's instructions." {
      residual = "$" + last_name + " " + tail
    }
  }
  (found, residual)
}

///|
fn parse_skill_activations(text : String) -> (Array[SkillActivation], String) {
  let found : Array[SkillActivation] = []
  collect_skill_activations(text, "posoco", found)
  collect_skill_activations(text, "cetas", found)
  if !found.is_empty() {
    return (found, "")
  }
  parse_host_skill_activations(text)
}

///|
fn replay_user_item(turn_id : String, text : String) -> Json {
  Json::object(
    Map::from_array([
      ("kind", Json::string("user")),
      ("turnId", Json::string(turn_id)),
      ("text", Json::string(text)),
    ]),
  )
}

///|
fn replay_skill_activation_item(
  turn_id : String,
  activation : SkillActivation,
) -> Json {
  Json::object(
    Map::from_array([
      ("kind", Json::string("tool")),
      ("turnId", Json::string(turn_id)),
      ("callId", Json::string("")),
      ("name", Json::string("activate_skill")),
      ("status", Json::string(if activation.failed { "error" } else { "done" })),
      (
        "args",
        Json::object(Map::from_array([("name", Json::string(activation.name))])),
      ),
      ("result", Json::string(activation.error)),
    ]),
  )
}

///|
/// Project a persisted session into the exact item shapes the web transcript
/// renders live, so replay and streaming share one rendering path.
fn transcript_json(session : @posoco_types.Session) -> Json {
  let items : Array[Json] = []
  let tools : Array[ReplayTool] = []
  let tool_index : Map[String, Int32] = Map([])
  let mut message_index = 0
  for message in session.messages {
    let turn_id = "r-" + message_index.to_string()
    match message {
      @kernel.Message::SystemMessage(..) => ()
      @kernel.Message::UserMessage(content~) => {
        let text = content_text(content)
        if text != "" {
          let (activations, residual) = parse_skill_activations(text)
          if !activations.is_empty() {
            for activation in activations {
              items.push(replay_skill_activation_item(turn_id, activation))
            }
            if residual != "" {
              items.push(replay_user_item(turn_id, residual))
            }
          } else {
            items.push(replay_user_item(turn_id, text))
          }
        }
      }
      @kernel.Message::AssistantMessage(content~, tool_calls~, reasoning~, ..) => {
        match reasoning {
          Some(reasoning) =>
            if reasoning.content != "" {
              items.push(
                Json::object(
                  Map::from_array([
                    ("kind", Json::string("reasoning")),
                    ("turnId", Json::string(turn_id)),
                    ("text", Json::string(reasoning.content)),
                    ("streaming", Json::boolean(false)),
                  ]),
                ),
              )
            }
          None => ()
        }
        let text = content_text(content)
        if text != "" {
          items.push(
            Json::object(
              Map::from_array([
                ("kind", Json::string("assistant")),
                ("turnId", Json::string(turn_id)),
                ("text", Json::string(text)),
                ("streaming", Json::boolean(false)),
              ]),
            ),
          )
        }
        for call in tool_calls {
          let call_id = call.call_id.to_string()
          tool_index[call_id] = tools.length()
          let tool : ReplayTool = {
            turn_id,
            call_id,
            name: call.name.to_string(),
            args: call.arguments,
            item_index: items.length(),
            status: "running",
            result: "",
          }
          tools.push(tool)
          items.push(replay_tool_json(tool))
        }
      }
      @kernel.Message::ToolMessage(call_id~, outcome~, ..) =>
        match tool_index.get(call_id.to_string()) {
          Some(index) => {
            let tool = tools[index]
            match outcome {
              @kernel.ToolOutcome::Success(content~, ..) => {
                tool.status = "done"
                tool.result = content
              }
              @kernel.ToolOutcome::SuccessWithAttachments(content~, ..) => {
                tool.status = "done"
                tool.result = content
              }
              @kernel.ToolOutcome::ToolReportedError(content~, ..) => {
                tool.status = "error"
                tool.result = content
              }
              @kernel.ToolOutcome::RuntimeFailure(..) as outcome => {
                tool.status = "error"
                tool.result = outcome.to_string()
              }
              @kernel.ToolOutcome::NotExecuted(reason~, ..) => {
                tool.status = "error"
                tool.result = "not executed: \{@debug.to_string(reason)}"
              }
            }
            items[tool.item_index] = replay_tool_json(tool)
          }
          None => ()
        }
    }
    message_index += 1
  }
  let context = session.metadata.get("posoco.context_state")
  Json::object(
    Map::from_array([
      ("items", Json::array(items)),
      (
        "context",
        match context {
          Some(value) => value
          None => Json::null()
        },
      ),
    ]),
  )
}
