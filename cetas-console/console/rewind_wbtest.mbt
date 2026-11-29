///|
async fn with_fs_rewind_fixture(
  body : async (ConsoleRuntime, String, String) -> Unit,
) -> Unit {
  @async.with_task_group(group => {
    let cwd = @fs.tmpdir(prefix="cetas-rewind-")
    defer @async.protect_from_cancel(() => permission_fixture_cleanup(cwd))
    let (runtime, _, home) = permission_mount(
      @permission.WorkspaceWrite,
      cwd,
      group,
      native_ui=true,
    )
    defer @async.protect_from_cancel(() => {
      runtime.shutdown_all()
      permission_fixture_cleanup(home)
    })
    let id = runtime.active_session_id()
    let root = runtime.active().platform.session_store.root_dir
    @fs.mkdir(root, recursive=true, allow_existing=true)
    body(runtime, id, @fs_session.jsonl_session_path(root, id))
  })
}

///|
fn rewind_test_user(text : String) -> String {
  Json::object({
    "role": Json::string("user"),
    "content": Json::array([
      Json::object({ "type": Json::string("text"), "text": Json::string(text) }),
    ]),
  }).stringify()
}

///|
async test "fs rewind keeps physical UI addresses but truncates decoded messages" {
  with_fs_rewind_fixture((runtime, id, path) => {
    let jsonl = [
      "",
      "{\"marker\":\"keep metadata\"}",
      rewind_test_user("keep prompt"),
      " \t\r",
      "{\"role\":\"assistant\",\"content\":[]}",
      "",
      rewind_test_user("edit\nthis"),
      rewind_test_user("discard later prompt"),
      "",
    ].join("\n")
    @fs.write_text(path, jsonl)
    assert_eq(
      runtime.rewind_points_json(),
      @json.parse(
        "{\"points\":[{\"message_index\":1,\"preview\":\"keep prompt\"}," +
        "{\"message_index\":5,\"preview\":\"edit this\"}," +
        "{\"message_index\":6,\"preview\":\"discard later prompt\"}]}",
      ),
    )
    assert_eq(
      runtime.rewind_active_session(4),
      rewind_error("invalid rewind address"),
    )
    assert_eq(@fs.read_text(path), jsonl)
    assert_eq(
      runtime.rewind_active_session(5),
      Json::object({
        "text": Json::string("edit\nthis"),
        "message_index": Json::number(5),
        "session_id": Json::string(id),
      }),
    )
    let session = runtime.active().catalog.load(id)
    assert_eq(
      session.metadata.get("marker"),
      Some(Json::string("keep metadata")),
    )
    assert_true(
      session.messages
      is [
        @kernel.UserMessage(content=[@kernel.Text("keep prompt")]),
        @kernel.AssistantMessage(content=[], ..),
      ],
    )
  })
}

///|
async test "fs rewind reports complete malformed rows without rewriting the journal" {
  with_fs_rewind_fixture((runtime, _, path) => {
    // Exercise syntax errors and valid JSON that is not a valid message.
    for malformed in ["{broken\n", "{\"role\":\"user\",\"content\":null}\n \t"] {
      let jsonl = "{}\n" + rewind_test_user("before") + "\n" + malformed
      @fs.write_text(path, jsonl)
      assert_true(
        replay_test_error(runtime.rewind_points_json()).contains(
          "SessionError::Load",
        ),
      )
      assert_true(
        replay_test_error(runtime.rewind_active_session(0)).contains(
          "SessionError::Load",
        ),
      )
      assert_eq(@fs.read_text(path), jsonl)
    }
  })
}

///|
async test "fs rewind recovers past a torn tail without offering it as a target" {
  with_fs_rewind_fixture((runtime, id, path) => {
    // The picker can read the text in this last row, but the store rejects
    // its invalid image. With no final newline it is recoverable, not stored.
    let jsonl = "{}\n\n" +
      rewind_test_user("edit") +
      "\n" +
      "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"tail\"},{\"type\":\"image\"}]}"
    @fs.write_text(path, jsonl)
    assert_eq(
      runtime.rewind_points_json(),
      @json.parse("{\"points\":[{\"message_index\":1,\"preview\":\"edit\"}]}"),
    )
    assert_eq(
      runtime.rewind_active_session(2),
      rewind_error("invalid rewind address"),
    )
    assert_eq(@fs.read_text(path), jsonl)
    assert_eq(
      replay_test_string(runtime.rewind_active_session(1), "text"),
      "edit",
    )
    assert_true(runtime.active().catalog.load(id).messages.is_empty())
  })
}
