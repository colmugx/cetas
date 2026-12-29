///|
#borrow(path_z)
extern "c" fn cetas_fuwabox_classify_path_ffi(path_z : Bytes) -> Int32 = "fuwabox_classify_path"

///|
fn cetas_to_c_string(s : String) -> Bytes {
  let encoded = @utf8.encode(s)
  let n = encoded.length()
  Bytes::makei(n + 1, fn(i) { if i < n { encoded[i] } else { b'\x00' } })
}

///|
fn native_classify_path(path : String) -> @fuwabox.PathTargetKind {
  match cetas_fuwabox_classify_path_ffi(cetas_to_c_string(path)) {
    1 => @fuwabox.PathTargetKind::File
    2 => @fuwabox.PathTargetKind::Directory
    _ => @fuwabox.PathTargetKind::Missing
  }
}

///|
async fn find_absolute_bwrap_path(
  fs : &@workspace.WorkspaceFs,
) -> String? noraise {
  for candidate in ["/usr/bin/bwrap", "/bin/bwrap"] {
    let exists = fs.exists(candidate) catch { _ => false }
    if exists {
      return Some(candidate)
    }
  }
  match @env.get_env_vars().get("PATH") {
    Some(path_env) =>
      for part in path_env.split(":") {
        let dir = part.trim().to_owned()
        if dir.is_empty() || !dir.has_prefix("/") {
          continue
        }
        let candidate = if dir.has_suffix("/") {
          dir + "bwrap"
        } else {
          dir + "/bwrap"
        }
        let exists = fs.exists(candidate) catch { _ => false }
        if exists {
          return Some(candidate)
        }
      }
    None => ()
  }
  None
}

///|
async fn resolve_self_exe_for_linux(
  fs : &@workspace.WorkspaceFs,
  cwd : String,
) -> String? noraise {
  let self_exe = fs.realpath("/proc/self/exe") catch { _ => "" }
  if self_exe.has_prefix("/") {
    return Some(self_exe)
  }
  let args = @env.args()
  if args.is_empty() {
    return None
  }
  let argv0 = args[0].trim().to_owned()
  if argv0.has_prefix("/") {
    return Some(argv0)
  }
  if argv0.contains("/") {
    let base = cwd.trim().to_owned()
    let joined = if base.has_suffix("/") {
      base + argv0
    } else {
      base + "/" + argv0
    }
    if joined.has_prefix("/") {
      return Some(joined)
    }
  }
  None
}

///|
/// Construct an in-process Linux bubblewrap wrapper using the host binary
/// itself as Stage 2 (`--inner-exec`) when `fuwabox_rt::probe_backend()` reports
/// `LinuxBwrap` enabled.
async fn try_inprocess_linux_fuwabox(
  ctx : HostContext,
  workspace : @workspace.WorkspacePolicy,
) -> &@bash.ShellCommandWrapper? noraise {
  let backend = @fuwabox_rt.probe_backend()
  if backend.kind != @fuwabox.BackendKind::LinuxBwrap || !backend.run_enabled {
    return None
  }
  let bwrap_path = match find_absolute_bwrap_path(ctx.fs) {
    Some(p) => p
    None => return None
  }
  let helper_exe = match resolve_self_exe_for_linux(ctx.fs, ctx.cwd) {
    Some(p) => p
    None => return None
  }
  Some(
    InProcessLinuxFuwaboxWrapper::new(
      workspace~,
      helper_exe~,
      home=ctx.home,
      bwrap_path~,
      classify_path=native_classify_path,
    )
    as &@bash.ShellCommandWrapper,
  )
}
