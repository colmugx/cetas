///|
async test "resolve_cetas_shell_wrapper fails closed when Required and helper is missing" {
  let fs = FakeFs()
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper(
    ctx~,
    mode=Some(@fuwabox_kit.Required),
    helper_exe=Some("/nonexistent/fuwabox-helper"),
  )
  match wrapper {
    Some(w) => {
      assert_eq(w.wrapper_name(), "fuwabox-fail-closed")
      let spec = @bash.ShellCommandSpec::for_sh(
        "echo blocked",
        cwd=Some(ctx.cwd),
      )
      assert_true(w.wrap_command(spec) is Err(_))
    }
    None =>
      fail("expected fail-closed wrapper when Required and helper is missing")
  }
}

///|
async test "resolve_cetas_shell_wrapper returns None when Disabled" {
  let fs = FakeFs()
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper(
    ctx~,
    mode=Some(@fuwabox_kit.Disabled),
    helper_exe=Some("/nonexistent/fuwabox-helper"),
  )
  assert_true(wrapper is None)
}

///|
async test "resolve_cetas_shell_wrapper wraps commands when FUWABOX_HELPER is available" {
  let helper_exe = match @env.get_env_vars().get("FUWABOX_HELPER") {
    Some(p) if !p.trim().is_empty() => p.trim().to_owned()
    _ => return
  }
  let fs = FakeFs()
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper(
    ctx~,
    mode=Some(@fuwabox_kit.Required),
    helper_exe=Some(helper_exe),
  )
  match wrapper {
    Some(w) => {
      assert_eq(w.wrapper_name(), "fuwabox")
      let spec = @bash.ShellCommandSpec::for_sh("echo ok", cwd=Some(ctx.cwd))
      match w.wrap_command(spec) {
        Ok(wrapped) => {
          assert_eq(wrapped.program, helper_exe)
          assert_eq(wrapped.args[0], "--run")
        }
        Err(err) => fail("expected live fuwabox wrap to succeed: " + err)
      }
    }
    None => fail("expected live fuwabox wrapper when FUWABOX_HELPER is set")
  }
}

///|
async test "resolve_cetas_shell_wrapper skips fuwabox on Windows in Auto mode" {
  let fs = FakeFs()
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode=Some(@fuwabox_kit.Auto),
    helper_exe=Some("/nonexistent/fuwabox-helper"),
    is_windows=true,
  )
  assert_true(wrapper is None)
}

///|
async test "resolve_cetas_shell_wrapper fails closed on Windows when Required" {
  let fs = FakeFs()
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode=Some(@fuwabox_kit.Required),
    helper_exe=Some("/nonexistent/fuwabox-helper"),
    is_windows=true,
  )
  match wrapper {
    Some(w) => {
      assert_eq(w.wrapper_name(), "fuwabox-fail-closed")
      let spec = @bash.ShellCommandSpec::for_sh(
        "echo blocked",
        cwd=Some(ctx.cwd),
      )
      assert_true(w.wrap_command(spec) is Err(_))
    }
    None => fail("expected fail-closed wrapper on Windows when Required")
  }
}

///|
async test "resolve_sibling_fuwabox_helper finds binary next to argv0" {
  let fs = FakeFs()
  fs.files["/opt/cetas/fuwabox-helper"] = "stub"
  assert_eq(
    resolve_sibling_fuwabox_helper(fs as &@workspace.WorkspaceFs, [
      "/opt/cetas/cetas",
    ]),
    Some("/opt/cetas/fuwabox-helper"),
  )
  assert_eq(
    resolve_sibling_fuwabox_helper(fs as &@workspace.WorkspaceFs, ["cetas"]),
    None,
  )
}
