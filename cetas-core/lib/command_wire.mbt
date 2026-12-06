///|
/// Shared wire serialization for Posoco CommandDef and CommandOutcome across
/// cetas-console and cetas-js.

///|
pub fn command_def_to_json(def : @port.CommandDef) -> Json {
  let params : Array[Json] = []
  for param in def.params {
    let fields : Array[(String, Json)] = [
      ("name", Json::string(param.name)),
      ("label", Json::string(param.label)),
      ("description", Json::string(param.description)),
      (
        "ptype",
        Json::string(
          match param.ptype {
            Str => "str"
            Int => "int"
            Bool => "bool"
            Strs => "strs"
          },
        ),
      ),
      ("required", Json::boolean(param.required)),
      ("positional", Json::boolean(param.positional)),
    ]
    match param.default {
      Some(value) => fields.push(("default", value))
      None => ()
    }
    match param.choices {
      Some(choices) => {
        let items : Array[Json] = []
        for choice in choices {
          items.push(Json::string(choice))
        }
        fields.push(("choices", Json::array(items)))
      }
      None => ()
    }
    params.push(Json::object(Map::from_array(fields)))
  }
  let aliases : Array[Json] = []
  for alternate in def.aliases {
    aliases.push(Json::string(alternate))
  }
  let fields : Array[(String, Json)] = [
    ("id", Json::string(def.id)),
    ("label", Json::string(def.label)),
    ("description", Json::string(def.description)),
    ("category", Json::string(def.category)),
    (
      "ctype",
      Json::string(
        match def.ctype {
          Action => "action"
          Toggle => "toggle"
          Select => "select"
          Input => "input"
          MultiStep => "multi_step"
        },
      ),
    ),
    ("params", Json::array(params)),
    ("aliases", Json::array(aliases)),
    ("visible", Json::boolean(def.visible)),
  ]
  match def.shortcut {
    Some(value) => fields.push(("shortcut", Json::string(value)))
    None => ()
  }
  match def.icon {
    Some(value) => fields.push(("icon", Json::string(value)))
    None => ()
  }
  match def.metadata {
    Some(value) => fields.push(("metadata", value))
    None => ()
  }
  Json::object(Map::from_array(fields))
}

///|
pub fn command_outcome_to_json(outcome : @port.CommandOutcome) -> Json {
  match outcome {
    Success(feedback~, structured~, ui_hint~) => {
      let fields : Array[(String, Json)] = [
        ("type", Json::string("success")),
        ("feedback", Json::string(feedback)),
      ]
      match structured {
        Some(value) => fields.push(("structured", value))
        None => ()
      }
      match ui_hint {
        Some(hint) =>
          fields.push(
            (
              "ui_hint",
              Json::string(
                match hint {
                  RefreshModelList => "refresh_model_list"
                  RefreshSettings => "refresh_settings"
                  ClosePanel => "close_panel"
                  Toast => "toast"
                  None => "none"
                },
              ),
            ),
          )
        None => ()
      }
      Json::object(Map::from_array(fields))
    }
    Failure(reason~) =>
      Json::object({
        "type": Json::string("failure"),
        "reason": Json::string(reason),
      })
    NeedsInput(prompt~) =>
      Json::object({
        "type": Json::string("needs_input"),
        "prompt": Json::string(prompt),
      })
  }
}
