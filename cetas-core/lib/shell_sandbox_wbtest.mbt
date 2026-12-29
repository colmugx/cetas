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

///|
fn find_arg(args : Array[String], needle : String) -> Int32? {
  for i, arg in args {
    if arg == needle {
      return Some(i)
    }
  }
  None
}

///|
test "InProcessMacosFuwaboxWrapper compiles broad-read env + sandbox-exec SBPL" {
  let ws = match @workspace.WorkspacePolicy::checked(root="/workspace/demo") {
    Ok(w) => w
    Err(err) => fail(err)
  }
  let wrapper = InProcessMacosFuwaboxWrapper::new(
    workspace=ws,
    home="/home/demo",
    env=[("PATH", "/usr/bin:/bin"), ("HOME", "/home/demo")],
  )
  assert_eq(wrapper.wrapper_name(), "fuwabox")
  let spec = @bash.ShellCommandSpec::for_sh(
    "echo ok",
    cwd=Some("/workspace/demo/sub"),
  )
  match wrapper.wrap_command(spec) {
    Ok(wrapped) => {
      assert_eq(wrapped.program, "/usr/bin/env")
      assert_eq(wrapped.cwd, Some("/workspace/demo/sub"))
      assert_eq(wrapped.args[0], "-i")
      assert_true(wrapped.args.contains("PATH=/usr/bin:/bin"))
      assert_true(wrapped.args.contains("HOME=/home/demo"))
      let exec_idx = match find_arg(wrapped.args, "/usr/bin/sandbox-exec") {
        Some(i) => i
        None => fail("expected sandbox-exec in wrapped args")
      }
      assert_eq(wrapped.args[exec_idx + 1], "-p")
      let sbpl = wrapped.args[exec_idx + 2]
      assert_true(sbpl.contains("(allow process-exec)"))
      assert_true(sbpl.contains("(deny network*)"))
      assert_true(
        sbpl.contains("(allow file-read* file-map-executable (subpath \"/\"))"),
      )
      assert_true(sbpl.contains("(deny file-write* (subpath \"/\"))"))
      assert_true(sbpl.contains("/workspace/demo/.git"))
      assert_true(sbpl.contains("/workspace/demo/.env"))
      assert_true(sbpl.contains("/workspace/demo/.env.local"))
      assert_true(sbpl.contains("/home/demo/.ssh"))
      assert_true(sbpl.contains("/home/demo/.aws"))
      assert_eq(wrapped.args[exec_idx + 3], "--")
      assert_eq(wrapped.args[exec_idx + 4], "/bin/sh")
      assert_eq(wrapped.args[exec_idx + 5], "-c")
      assert_eq(wrapped.args[exec_idx + 6], "echo ok")
    }
    Err(err) => fail("expected in-process macos wrap to succeed: " + err)
  }
}

///|
test "sandbox_env_key_is_secret drops credential-bearing names" {
  assert_true(sandbox_env_key_is_secret("OPENAI_API_KEY"))
  assert_true(sandbox_env_key_is_secret("ANTHROPIC_AUTH_TOKEN"))
  assert_true(sandbox_env_key_is_secret("SSH_AUTH_SOCK"))
  assert_true(sandbox_env_key_is_secret("my_secret_value"))
  assert_false(sandbox_env_key_is_secret("PATH"))
  assert_false(sandbox_env_key_is_secret("HOME"))
  assert_false(sandbox_env_key_is_secret("TMPDIR"))
}

///|
test "default_sandbox_hidden_paths covers key and credential locations" {
  let paths = default_sandbox_hidden_paths("/home/demo/")
  assert_true(paths.contains("/home/demo/.ssh"))
  assert_true(paths.contains("/home/demo/.aws"))
  assert_true(paths.contains("/home/demo/.gnupg"))
  assert_true(paths.contains("/home/demo/.cetas"))
  assert_true(paths.contains("/home/demo/.moon/credentials.json"))
  assert_eq(default_sandbox_hidden_paths("").length(), 0)
}

///|
test "InProcessMacosFuwaboxWrapper rejects escaping cwd fail-closed" {
  let ws = match @workspace.WorkspacePolicy::checked(root="/workspace/demo") {
    Ok(w) => w
    Err(err) => fail(err)
  }
  let wrapper = InProcessMacosFuwaboxWrapper::new(workspace=ws)
  let spec = @bash.ShellCommandSpec::for_sh("pwd", cwd=Some("/etc"))
  assert_true(wrapper.wrap_command(spec) is Err(_))
}

///|
async test "resolve_cetas_shell_wrapper uses in-process macOS Seatbelt without helper" {
  let fs = FakeFs()
  fs.files["/usr/bin/sandbox-exec"] = "stub"
  fs.files["/usr/bin/env"] = "stub"
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let wrapper = resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode=Some(@fuwabox_kit.Auto),
    helper_exe=None,
    is_windows=false,
  )
  match wrapper {
    Some(w) => {
      assert_eq(w.wrapper_name(), "fuwabox")
      let spec = @bash.ShellCommandSpec::for_sh("echo hi", cwd=Some(ctx.cwd))
      match w.wrap_command(spec) {
        Ok(wrapped) => {
          assert_eq(wrapped.program, "/usr/bin/env")
          assert_true(wrapped.args.contains("/usr/bin/sandbox-exec"))
        }
        Err(err) => fail("expected in-process macOS wrap to succeed: " + err)
      }
    }
    None =>
      fail(
        "expected in-process macOS Seatbelt wrapper when /usr/bin/sandbox-exec exists",
      )
  }
}

///|
async test "read_experimental_sandbox_enabled defaults true and respects false" {
  let fs = FakeFs()
  let home = "/home/demo"
  assert_true(read_experimental_sandbox_enabled(fs, home))
  fs.files["/home/demo/.cetas/experimental.json"] = "{\"bun_runtime\":true}"
  assert_true(read_experimental_sandbox_enabled(fs, home))
  fs.files["/home/demo/.cetas/experimental.json"] = "not json"
  assert_true(read_experimental_sandbox_enabled(fs, home))
  fs.files["/home/demo/.cetas/experimental.json"] = "{\"sandbox\":false}"
  assert_false(read_experimental_sandbox_enabled(fs, home))
  fs.files["/home/demo/.cetas/experimental.json"] = "{\"sandbox\":true}"
  assert_true(read_experimental_sandbox_enabled(fs, home))
}

///|
async test "resolve_cetas_shell_wrapper honors experimental.json sandbox false" {
  let fs = FakeFs()
  fs.files["/usr/bin/sandbox-exec"] = "stub"
  fs.files["/usr/bin/env"] = "stub"
  fs.files["/home/demo/.cetas/experimental.json"] = "{\"sandbox\":false}"
  let ctx : HostContext = { fs, cwd: "/workspace/demo", home: "/home/demo", }
  let auto_off = resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode=None,
    helper_exe=None,
    is_windows=false,
  )
  assert_true(auto_off is None)
  let explicit_on = resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode=Some(@fuwabox_kit.Required),
    helper_exe=None,
    is_windows=false,
  )
  assert_true(explicit_on is Some(_))
}

///|
test "InProcessLinuxFuwaboxWrapper compiles bwrap argv with conditional .git RO" {
  let ws = match @workspace.WorkspacePolicy::checked(root="/workspace/demo") {
    Ok(w) => w
    Err(err) => fail(err)
  }
  let with_git = InProcessLinuxFuwaboxWrapper::new(
    workspace=ws,
    helper_exe="/usr/local/bin/cetas",
    bwrap_path="/usr/bin/bwrap",
    classify_path=fn(p) {
      if p == "/workspace/demo" || p == "/workspace/demo/.git" || p == "/tmp" {
        @fuwabox.PathTargetKind::Directory
      } else if p == "/workspace/demo/.env" {
        @fuwabox.PathTargetKind::File
      } else {
        @fuwabox.PathTargetKind::Missing
      }
    },
  )
  assert_eq(with_git.wrapper_name(), "fuwabox")
  let spec = @bash.ShellCommandSpec::for_sh(
    "echo ok",
    cwd=Some("/workspace/demo/sub"),
  )
  match with_git.wrap_command(spec) {
    Ok(wrapped) => {
      assert_eq(wrapped.program, "/usr/bin/bwrap")
      assert_eq(wrapped.cwd, None)
      assert_true(
        wrapped.args.length() > 0 && wrapped.args[0] != "/usr/bin/bwrap",
      )
      assert_true(wrapped.args.contains("--inner-exec"))
      assert_true(wrapped.args.contains("/usr/local/bin/cetas"))
      assert_true(wrapped.args.contains("/run/fuwabox/helper"))
      assert_true(wrapped.args.contains("/workspace/demo/.git"))
      assert_true(wrapped.args.contains("/workspace/demo/.env"))
      assert_true(wrapped.args.contains("/workspace/demo/sub"))
    }
    Err(err) =>
      fail("expected in-process linux wrap with .git to succeed: " + err)
  }

  let without_git = InProcessLinuxFuwaboxWrapper::new(
    workspace=ws,
    helper_exe="/usr/local/bin/cetas",
    bwrap_path="/usr/bin/bwrap",
    classify_path=fn(p) {
      if p == "/workspace/demo" || p == "/tmp" {
        @fuwabox.PathTargetKind::Directory
      } else {
        @fuwabox.PathTargetKind::Missing
      }
    },
  )
  match without_git.wrap_command(spec) {
    Ok(wrapped) => assert_false(wrapped.args.contains("/workspace/demo/.git"))
    Err(err) =>
      fail("expected in-process linux wrap without .git to succeed: " + err)
  }

  let escaping = @bash.ShellCommandSpec::for_sh("pwd", cwd=Some("/etc"))
  assert_true(with_git.wrap_command(escaping) is Err(_))
}
