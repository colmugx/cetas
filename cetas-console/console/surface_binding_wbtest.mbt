///|
/// Two WebSocket-equivalent subscribers must keep independent Session
/// selections even when the process-global active Session changes.
async test "two surfaces attach independently and scope UI responses" {
  @async.with_task_group(group => {
    let cwd = @fs.tmpdir(prefix="cetas-surface-bind-")
    let (runtime, _native_frames, home) = permission_mount(
      @permission.WorkspaceWrite,
      cwd,
      group,
    )
    let first_session = runtime.active_session_id()
    let second_session = "cetas-17943000999"
    match runtime.switch_session(second_session) {
      Ok(_) => ()
      Err(reason) => fail("fixture session switch: " + reason)
    }
    let frames_a : Array[String] = []
    let frames_b : Array[String] = []
    let a = runtime.subscribe_events(fn(frame) { frames_a.push(frame) })
    let b = runtime.subscribe_events(fn(frame) { frames_b.push(frame) })
    match runtime.attach_surface(a, None, Some(first_session)) {
      Ok(id) => assert_eq(id, first_session)
      Err(reason) => fail("attach surface A: " + reason)
    }
    match runtime.attach_surface(b, None, Some(second_session)) {
      Ok(id) => assert_eq(id, second_session)
      Err(reason) => fail("attach surface B: " + reason)
    }
    // Attaches must neither mutate the global picker nor reset the other tab.
    assert_eq(runtime.active_session_id(), second_session)
    assert_eq(runtime.surface_session_id(a), Some(first_session))
    assert_eq(runtime.surface_session_id(b), Some(second_session))
    let count_a = frames_a.length()
    let count_b = frames_b.length()
    runtime.emit_event(first_session, "t-1", "turn.accepted")
    assert_eq(frames_a.length(), count_a + 1)
    assert_eq(frames_b.length(), count_b)
    runtime.emit_event(second_session, "t-2", "turn.accepted")
    assert_eq(frames_a.length(), count_a + 1)
    assert_eq(frames_b.length(), count_b + 1)
    let (request_id, _) = runtime.ui_registry.register(session_id=first_session)
    match runtime.resolve_ui_for_surface(b, request_id, "{\"yes\":true}") {
      Ok(_) => fail("other Session was allowed to answer UI request")
      Err(_) => ()
    }
    assert_true(runtime.ui_registry.pending.contains(request_id))
    match runtime.resolve_ui_for_surface(a, request_id, "{\"yes\":true}") {
      Ok(_) => ()
      Err(reason) => fail("owner Session UI reply rejected: " + reason)
    }
    assert_false(runtime.ui_registry.pending.contains(request_id))
    // A detached subscriber must not invalidate B's Session.
    runtime.unsubscribe_events(a)
    assert_eq(runtime.surface_session_id(a), None)
    assert_eq(runtime.surface_session_id(b), Some(second_session))
    runtime.unsubscribe_events(b)
    runtime.shutdown_all()
    permission_fixture_cleanup(cwd)
    permission_fixture_cleanup(home)
  })
}

///|
/// Symmetric same-session full-duplex sharing: any number of surfaces can enter
/// the same session concurrently without master/slave distinction, both see all
/// session events and can answer UI prompts, and the session handle is retained
/// above the retention ceiling until all occupants leave that session.
async test "same-session full-duplex sharing retains handle until all surfaces leave" {
  @async.with_task_group(group => {
    let cwd = @fs.tmpdir(prefix="cetas-surface-shared-")
    let (runtime, _native_frames, home) = permission_mount(
      @permission.WorkspaceWrite,
      cwd,
      group,
    )
    let shared_session = runtime.active_session_id()
    let frames_a : Array[String] = []
    let frames_b : Array[String] = []
    let a = runtime.subscribe_events(fn(frame) { frames_a.push(frame) })
    let b = runtime.subscribe_events(fn(frame) { frames_b.push(frame) })
    match runtime.attach_surface(a, None, Some(shared_session)) {
      Ok(id) => assert_eq(id, shared_session)
      Err(reason) => fail("surface A attach to shared session: " + reason)
    }
    match runtime.attach_surface(b, None, Some(shared_session)) {
      Ok(id) => assert_eq(id, shared_session)
      Err(reason) => fail("surface B attach to shared session: " + reason)
    }
    // Primary sink + surface A + surface B = 3 occupants initially.
    assert_eq(runtime.session_occupant_count(cwd, shared_session), 3)
    let base_a = frames_a.length()
    let base_b = frames_b.length()
    runtime.emit_event(shared_session, "t-shared", "turn.accepted", extra=[
      ("prompt", Json::string("hello from peer")),
    ])
    assert_eq(frames_a.length(), base_a + 1)
    assert_eq(frames_b.length(), base_b + 1)

    // Move the primary console through MAX_RETAINED_SESSION_HANDLES + 2 new
    // sessions: without A and B occupying `shared_session` (which is at the
    // very head of the insertion map), `shared_session` would be the first
    // handle evicted. With A and B inside, `shared_session` must survive.
    for index = 0; index < MAX_RETAINED_SESSION_HANDLES + 2; index = index + 1 {
      let id = "cetas-1794300060" + index.to_string()
      match runtime.switch_session(id) {
        Ok(_) => ()
        Err(reason) => fail("pressure switch failed: " + reason)
      }
    }
    assert_eq(runtime.session_occupant_count(cwd, shared_session), 2)
    assert_true(runtime.active().handles.contains(shared_session))

    // Surface A leaves `shared_session` for a new session, pushing the handle
    // count above the ceiling, while Surface B is still inside `shared_session`:
    // `shared_session` remains occupied (count == 1) and must NOT be evicted.
    match runtime.attach_surface(a, None, Some("cetas-17943000701")) {
      Ok(_) => ()
      Err(reason) => fail("surface A switch failed: " + reason)
    }
    assert_eq(runtime.session_occupant_count(cwd, shared_session), 1)
    assert_true(runtime.active().handles.contains(shared_session))

    // Surface B now leaves `shared_session` for a new session as well: all
    // occupants have left `shared_session` (count == 0), so it is now retired!
    match runtime.attach_surface(b, None, Some("cetas-17943000702")) {
      Ok(_) => ()
      Err(reason) => fail("surface B switch failed: " + reason)
    }
    assert_eq(runtime.session_occupant_count(cwd, shared_session), 0)
    assert_false(runtime.active().handles.contains(shared_session))

    runtime.unsubscribe_events(a)
    runtime.unsubscribe_events(b)
    runtime.shutdown_all()
    permission_fixture_cleanup(cwd)
    permission_fixture_cleanup(home)
  })
}
