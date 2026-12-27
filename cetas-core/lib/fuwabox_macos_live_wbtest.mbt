///|
async test "live ShellTools with InProcessMacosFuwaboxWrapper enforces Seatbelt" {
  let has_seatbelt = (@fs.exists("/usr/bin/sandbox-exec") catch { _ => false }) &&
    (@fs.exists("/usr/bin/env") catch { _ => false })
  if !has_seatbelt {
    return
  }
  let raw_ws = @fs.tmpdir(prefix="cetas-fuwabox-inproc-")
  defer (@fs.remove(raw_ws, recursive=true) catch { _ => () })
  let ws_dir = @fs.realpath(raw_ws)
  @fs.mkdir(ws_dir + "/.git", permission=0o755)
  @fs.write_text(
    ws_dir + "/.git/HEAD",
    "ref: refs/heads/main\n",
    create_mode=@fs.CreateMode::CreateOrTruncate,
    permission=0o644,
  )
  @fs.write_text(
    ws_dir + "/.env",
    "SECRET_TOKEN=top_secret_123\n",
    create_mode=@fs.CreateMode::CreateOrTruncate,
    permission=0o644,
  )
  let ws = match @workspace.WorkspacePolicy::checked(root=ws_dir) {
    Ok(w) => w
    Err(err) => fail(err)
  }
  let wrapper = InProcessMacosFuwaboxWrapper::new(workspace=ws)
  let shell = @bash.ShellTools(
    anchor=Some(@devkit.WorkspaceAnchor::WorkspaceAnchor(ws_dir)),
    wrapper=Some(wrapper as &@bash.ShellCommandWrapper),
  )

  let ctx_ok : @posoco.ToolCallContext = @posoco.ToolCallContext(
    effect_id=@kernel.EffectId::{ value: 201, },
    call_id=@posoco.CallId::unchecked("inproc_ok"),
    name=@posoco.ToolName::unchecked("bash"),
    arguments=Json::object(Map::from_array([("cmd", Json::string("echo ok"))])),
    register_cancel=fn(_ : &@posoco.ToolCancellable) { () },
  )
  match shell.execute(ctx_ok) {
    @posoco.ToolOutcome::Success(content~, ..) =>
      assert_eq(content.trim().to_owned(), "ok")
    other => fail("expected sandboxed echo ok to succeed: " + other.to_string())
  }

  let ctx_env : @posoco.ToolCallContext = @posoco.ToolCallContext(
    effect_id=@kernel.EffectId::{ value: 202, },
    call_id=@posoco.CallId::unchecked("inproc_env"),
    name=@posoco.ToolName::unchecked("bash"),
    arguments=Json::object(Map::from_array([("cmd", Json::string("cat .env"))])),
    register_cancel=fn(_ : &@posoco.ToolCancellable) { () },
  )
  match shell.execute(ctx_env) {
    @posoco.ToolOutcome::ToolReportedError(content~, ..) =>
      assert_false(content.contains("top_secret_123"))
    @posoco.ToolOutcome::Success(content~, ..) =>
      assert_false(content.contains("top_secret_123"))
    _ => ()
  }

  let ctx_git : @posoco.ToolCallContext = @posoco.ToolCallContext(
    effect_id=@kernel.EffectId::{ value: 203, },
    call_id=@posoco.CallId::unchecked("inproc_git"),
    name=@posoco.ToolName::unchecked("bash"),
    arguments=Json::object(
      Map::from_array([("cmd", Json::string("touch .git/blocked"))]),
    ),
    register_cancel=fn(_ : &@posoco.ToolCancellable) { () },
  )
  match shell.execute(ctx_git) {
    @posoco.ToolOutcome::ToolReportedError(..) => ()
    other =>
      fail(
        "expected .git write to be blocked by Seatbelt: " + other.to_string(),
      )
  }
}
