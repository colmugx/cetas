///|
fn rewind_error(message : String) -> Json {
  Json::object(Map::from_array([("error", Json::string(message))]))
}

///|
/// The UI addresses physical lines (zero-based, excluding the header slot),
/// but SessionPort::truncate counts decoded messages. Validate with the store's
/// codec so complete corruption fails and a torn tail never becomes a target.
fn fs_rewind_indices(
  jsonl : String,
) -> Map[Int32, Int32] raise @posoco.SessionError {
  // An unterminated blank tail must not let the codec recover away the
  // preceding nonblank line: that line was already newline-terminated.
  let journal = match jsonl.rev_split_once("\n") {
    Some((_, tail)) if !tail.is_empty() && tail.trim(chars=" \t\r").is_empty() =>
      jsonl + "\n"
    _ => jsonl
  }
  let message_count = match @fs_session.session_from_jsonl(journal) {
    Ok(session) => session.messages.length()
    Err(error) => raise error
  }
  let indices : Map[Int32, Int32] = Map([])
  // Like the codec, skip blank lines and take the first nonblank as metadata.
  let mut canonical = -1
  for physical, line in jsonl.split("\n").iter2() {
    if canonical == message_count {
      break
    }
    if line.trim(chars=" \t\r").is_empty() {
      continue
    }
    if canonical >= 0 {
      indices[physical - 1] = canonical
    }
    canonical += 1
  }
  indices
}

///|
pub async fn ConsoleRuntime::rewind_points_json(self : ConsoleRuntime) -> Json {
  let workspace = self.active()
  let handle = workspace.active()
  if handle.busy {
    return rewind_error("cannot rewind while a turn is running")
  }
  if workspace.backend is Some(_) {
    return database_rewind_points(workspace.catalog, handle.session_id)
  }
  let path = @fs_session.jsonl_session_path(
    workspace.platform.session_store.root_dir,
    handle.session_id,
  )
  let jsonl = @fs.read_text(path) catch {
    _ => return Json::object(Map::from_array([("points", Json::array([]))]))
  }
  let indices = fs_rewind_indices(jsonl) catch {
    error => return rewind_error("cannot read JSONL: " + error.to_string())
  }
  let points : Array[Json] = []
  for point in @cetas_core.list_persisted_rewind_points(jsonl) {
    if !indices.contains(point.message_index) {
      continue
    }
    points.push(
      Json::object(
        Map::from_array([
          ("message_index", Json::number(point.message_index.to_double())),
          ("preview", Json::string(point.preview)),
        ]),
      ),
    )
  }
  Json::object(Map::from_array([("points", Json::array(points))]))
}

///|
/// Rewind persists first, then discards the old Agent and composes a new
/// SessionHandle from the truncated history. Otherwise the old Agent could
/// answer with context that the UI believes was removed.
pub async fn ConsoleRuntime::rewind_active_session(
  self : ConsoleRuntime,
  index : Int32,
) -> Json {
  let workspace = self.active()
  let handle = workspace.active()
  if handle.busy {
    return rewind_error("cannot rewind while a turn is running")
  }
  let (text, truncate_index) = match workspace.backend {
    Some(_) => {
      let message = database_rewind_user_message(
        workspace.catalog,
        handle.session_id,
        index,
      ) catch {
        error =>
          return rewind_error("cannot read session: " + error.to_string())
      }
      match message {
        Some(value) => (value, index)
        None => return rewind_error("invalid rewind address")
      }
    }
    None => {
      let path = @fs_session.jsonl_session_path(
        workspace.platform.session_store.root_dir,
        handle.session_id,
      )
      let data = @fs.read_text(path) catch {
        error => return rewind_error("cannot read JSONL: " + error.to_string())
      }
      let indices = fs_rewind_indices(data) catch {
        error => return rewind_error("rewind failed: " + error.to_string())
      }
      match
        (
          indices.get(index),
          @cetas_core.read_persisted_rewind_user_message(data, index),
        ) {
        (Some(canonical), Some(value)) => (value, canonical)
        _ => return rewind_error("invalid rewind address")
      }
    }
  }
  @cetas_core.rewind_session(
    handle.session_port,
    handle.session_id,
    truncate_index,
  ) catch {
    error => return rewind_error("rewind failed: " + error.to_string())
  }
  release_handle_scope(handle)
  workspace.handles.remove(handle.session_id)
  let restored = self.compose_handle(workspace, handle.session_id)
  match restored {
    Err(detail) =>
      return rewind_error(
        "rewind applied but session recompose failed: " + detail,
      )
    Ok(next) => emit_workspace_snapshot(workspace, next)
  }
  Json::object(
    Map::from_array([
      ("text", Json::string(text)),
      ("message_index", Json::number(index.to_double())),
      ("session_id", Json::string(handle.session_id)),
    ]),
  )
}
