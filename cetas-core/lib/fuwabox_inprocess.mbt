///|
/// In-process Fuwabox command wrapper for macOS Seatbelt.
///
/// Compiles SBPL profiles directly inside `cetas-core` via `colmugx/fuwabox`
/// (linked into `libcetas_moon.a` / dylib / JS bundle) and launches commands
/// through `/usr/bin/env -i ... /usr/bin/sandbox-exec -p <sbpl> -- <cmd>`
/// without requiring an external `fuwabox-helper` binary or Go-layer glue.

///|
let default_macos_sandbox_exec_path : String = "/usr/bin/sandbox-exec"

///|
let default_unix_env_path : String = "/usr/bin/env"

///|
let default_cetas_sandbox_path_env : String = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

///|
fn clean_abs_sandbox_path(path : String) -> Result[String, String] {
  let trimmed = path.trim().to_owned()
  if trimmed.is_empty() || !trimmed.has_prefix("/") {
    return Err("fail-closed: sandbox path must be absolute: " + path)
  }
  if trimmed.contains("/../") || trimmed.has_suffix("/..") || trimmed == ".." {
    return Err("fail-closed: sandbox path contains unsafe '..' segment")
  }
  Ok(trimmed)
}

///|
fn resolve_sandbox_cwd(root : String, cwd : String?) -> Result[String, String] {
  match cwd {
    None => Ok(root)
    Some(raw) => {
      let clean = match clean_abs_sandbox_path(raw) {
        Ok(c) => c
        Err(err) => return Err(err)
      }
      if clean == root || clean.has_prefix(root + "/") {
        Ok(clean)
      } else {
        Err("fail-closed: cwd escapes workspace root: " + clean)
      }
    }
  }
}

///|
fn format_fuwabox_plan_error(err : @fuwabox.PlanError) -> String {
  match err {
    EmptyCommand => "empty command"
    RelativeCwd(p) => "relative cwd: " + p
    InvalidPolicy(pe) => pe.to_string()
    BackendUnavailable(reason) => "backend unavailable: " + reason
  }
}

///|
/// `@bash.ShellCommandWrapper` backed directly by `colmugx/fuwabox` in-process
/// macOS Seatbelt compilation.
pub struct InProcessMacosFuwaboxWrapper {
  workspace : @workspace.WorkspacePolicy
  sandbox_exec_path : String
  env_bin_path : String
  tmp_dir : String
  network : @fuwabox.NetworkPolicy
  env : Array[(String, String)]
  extra_hidden_paths : Array[String]
}

///|
pub fn InProcessMacosFuwaboxWrapper::new(
  workspace~ : @workspace.WorkspacePolicy,
  sandbox_exec_path~ : String = default_macos_sandbox_exec_path,
  env_bin_path~ : String = default_unix_env_path,
  tmp_dir~ : String = "/tmp",
  network~ : @fuwabox.NetworkPolicy = @fuwabox.NetworkPolicy::Deny,
  env~ : Array[(String, String)] = [("PATH", default_cetas_sandbox_path_env)],
  extra_hidden_paths~ : Array[String] = [],
) -> InProcessMacosFuwaboxWrapper {
  {
    workspace,
    sandbox_exec_path,
    env_bin_path,
    tmp_dir,
    network,
    env,
    extra_hidden_paths,
  }
}

///|
pub impl @bash.ShellCommandWrapper for InProcessMacosFuwaboxWrapper with fn wrapper_name(
  _self : InProcessMacosFuwaboxWrapper,
) -> String {
  "fuwabox"
}

///|
pub impl @bash.ShellCommandWrapper for InProcessMacosFuwaboxWrapper with fn wrap_command(
  self : InProcessMacosFuwaboxWrapper,
  spec : @bash.ShellCommandSpec,
) -> Result[@bash.ShellCommandSpec, String] {
  let root = match clean_abs_sandbox_path(self.workspace.root) {
    Ok(r) => r
    Err(err) => return Err(err)
  }
  let resolved_cwd = match resolve_sandbox_cwd(root, spec.cwd) {
    Ok(c) => c
    Err(err) => return Err(err)
  }
  let clean_prog = spec.program.trim().to_owned()
  if clean_prog.is_empty() {
    return Err("fail-closed: command program must be non-empty")
  }
  let env_entries : Array[@fuwabox.EnvEntry] = []
  for pair in self.env {
    env_entries.push({ name: pair.0, value: pair.1, })
  }
  let policy : @fuwabox.CapabilityPolicy = {
    filesystem: @fuwabox.FileSystemPolicy::coding_agent_preset(
      root,
      self.tmp_dir,
      extra_hidden=self.extra_hidden_paths,
    ),
    network: self.network,
    environment: { inherit_host: false, entries: env_entries, },
    process: @fuwabox.ProcessPolicy::default(),
    secrets: [],
  }
  let backend : @fuwabox.PlatformBackend = {
    kind: @fuwabox.BackendKind::MacosSeatbelt,
    substrate_detected: true,
    run_enabled: true,
    reason: "in-process macos_seatbelt via cetas-core",
  }
  let cmd = @fuwabox.Command::new(clean_prog, spec.args, cwd=Some(resolved_cwd))
  let plan = match @fuwabox.prepare(cmd, policy, backend) {
    Ok(p) => p
    Err(err) => return Err("fail-closed: " + format_fuwabox_plan_error(err))
  }
  let launch = match
    @fuwabox.compile_macos_seatbelt_profile(
      plan,
      sandbox_exec_path=self.sandbox_exec_path,
    ) {
    Ok(l) => l
    Err(err) => return Err("fail-closed: " + err.to_string())
  }
  // Clear host environment with `/usr/bin/env -i` before exec'ing
  // `/usr/bin/sandbox-exec -p <sbpl> -- <program> <args...>`.
  let env_args : Array[String] = ["-i"]
  for pair in launch.env {
    env_args.push(pair.0 + "=" + pair.1)
  }
  for arg in launch.argv {
    env_args.push(arg)
  }
  Ok({ program: self.env_bin_path, args: env_args, cwd: Some(resolved_cwd), })
}

///|
pub extend InProcessMacosFuwaboxWrapper with @bash.ShellCommandWrapper::{
  wrapper_name,
  wrap_command,
}

///|
/// Detect whether macOS Seatbelt (`sandbox-exec` + `env`) is available locally
/// so `cetas-core` can compile and enforce Fuwabox policies in-process without
/// an external `fuwabox-helper` binary.
async fn has_inprocess_macos_seatbelt(
  fs : &@workspace.WorkspaceFs,
) -> Bool noraise {
  let has_sandbox_exec = fs.exists(default_macos_sandbox_exec_path) catch {
    _ => false
  }
  if !has_sandbox_exec {
    return false
  }
  fs.exists(default_unix_env_path) catch {
    _ => false
  }
}

///|
/// `@bash.ShellCommandWrapper` backed directly by `colmugx/fuwabox` in-process
/// Linux bubblewrap compilation. The native host binary acts as Stage 2 via
/// `--inner-exec` self-dispatch (no external `fuwabox-helper` sidecar).
pub struct InProcessLinuxFuwaboxWrapper {
  workspace : @workspace.WorkspacePolicy
  helper_exe : String
  bwrap_path : String
  tmp_dir : String
  network : @fuwabox.NetworkPolicy
  env : Array[(String, String)]
  extra_hidden_paths : Array[String]
  classify_path : (String) -> @fuwabox.PathTargetKind
}

///|
pub fn InProcessLinuxFuwaboxWrapper::new(
  workspace~ : @workspace.WorkspacePolicy,
  helper_exe~ : String,
  bwrap_path~ : String = "/usr/bin/bwrap",
  tmp_dir~ : String = "/tmp",
  network~ : @fuwabox.NetworkPolicy = @fuwabox.NetworkPolicy::Deny,
  env~ : Array[(String, String)] = [("PATH", default_cetas_sandbox_path_env)],
  extra_hidden_paths~ : Array[String] = [],
  classify_path~ : (String) -> @fuwabox.PathTargetKind,
) -> InProcessLinuxFuwaboxWrapper {
  {
    workspace,
    helper_exe,
    bwrap_path,
    tmp_dir,
    network,
    env,
    extra_hidden_paths,
    classify_path,
  }
}

///|
pub impl @bash.ShellCommandWrapper for InProcessLinuxFuwaboxWrapper with fn wrapper_name(
  _self : InProcessLinuxFuwaboxWrapper,
) -> String {
  "fuwabox"
}

///|
pub impl @bash.ShellCommandWrapper for InProcessLinuxFuwaboxWrapper with fn wrap_command(
  self : InProcessLinuxFuwaboxWrapper,
  spec : @bash.ShellCommandSpec,
) -> Result[@bash.ShellCommandSpec, String] {
  let root = match clean_abs_sandbox_path(self.workspace.root) {
    Ok(r) => r
    Err(err) => return Err(err)
  }
  let resolved_cwd = match resolve_sandbox_cwd(root, spec.cwd) {
    Ok(c) => c
    Err(err) => return Err(err)
  }
  let clean_prog = spec.program.trim().to_owned()
  if clean_prog.is_empty() {
    return Err("fail-closed: command program must be non-empty")
  }
  let clean_helper = match clean_abs_sandbox_path(self.helper_exe) {
    Ok(h) => h
    Err(err) => return Err(err)
  }
  let clean_bwrap = match clean_abs_sandbox_path(self.bwrap_path) {
    Ok(b) => b
    Err(err) => return Err(err)
  }
  let rules : Array[@fuwabox.PathRule] = [{ path: root, access: ReadWrite, }]
  let resolved_rules : Array[@fuwabox.ResolvedPathRule] = [
    { path: root, access: ReadWrite, target_kind: (self.classify_path)(root), },
  ]
  // Only add `.git` ReadOnly when it actually exists: `compile_linux_bwrap_argv`
  // fails with `MissingRequiredPath` for missing ReadOnly rules.
  let git_path = root + "/.git"
  let git_kind = (self.classify_path)(git_path)
  if git_kind != @fuwabox.PathTargetKind::Missing {
    rules.push({ path: git_path, access: ReadOnly, })
    resolved_rules.push({
      path: git_path,
      access: ReadOnly,
      target_kind: git_kind,
    })
  }
  let env_path = root + "/.env"
  rules.push({ path: env_path, access: Hidden, })
  resolved_rules.push({
    path: env_path,
    access: Hidden,
    target_kind: (self.classify_path)(env_path),
  })
  let env_local_path = root + "/.env.local"
  rules.push({ path: env_local_path, access: Hidden, })
  resolved_rules.push({
    path: env_local_path,
    access: Hidden,
    target_kind: (self.classify_path)(env_local_path),
  })
  rules.push({ path: self.tmp_dir, access: ReadWrite, })
  resolved_rules.push({
    path: self.tmp_dir,
    access: ReadWrite,
    target_kind: (self.classify_path)(self.tmp_dir),
  })
  for hidden in self.extra_hidden_paths {
    let trimmed = hidden.trim().to_owned()
    if !trimmed.is_empty() {
      rules.push({ path: trimmed, access: Hidden, })
      resolved_rules.push({
        path: trimmed,
        access: Hidden,
        target_kind: (self.classify_path)(trimmed),
      })
    }
  }
  let env_entries : Array[@fuwabox.EnvEntry] = []
  for pair in self.env {
    env_entries.push({ name: pair.0, value: pair.1, })
  }
  let policy : @fuwabox.CapabilityPolicy = {
    filesystem: { baseline_read_only: true, rules, },
    network: self.network,
    environment: { inherit_host: false, entries: env_entries, },
    process: @fuwabox.ProcessPolicy::default(),
    secrets: [],
  }
  let backend : @fuwabox.PlatformBackend = {
    kind: @fuwabox.BackendKind::LinuxBwrap,
    substrate_detected: true,
    run_enabled: true,
    reason: "in-process linux_bwrap via cetas-core",
  }
  let cmd = @fuwabox.Command::new(clean_prog, spec.args, cwd=Some(resolved_cwd))
  let plan = match @fuwabox.prepare(cmd, policy, backend) {
    Ok(p) => p
    Err(err) => return Err("fail-closed: " + format_fuwabox_plan_error(err))
  }
  let launch = match
    @fuwabox.compile_linux_bwrap_argv(
      plan,
      resolved_rules,
      clean_helper,
      bwrap_path=clean_bwrap,
    ) {
    Ok(l) => l
    Err(err) => return Err("fail-closed: " + err.to_string())
  }
  // `launch.argv[0]` is `bwrap_path`; strip it for `ShellCommandSpec.args`.
  // `bwrap` already sets `--chdir <resolved_cwd>`, so leave `cwd: None`.
  let args : Array[String] = []
  for i = 1; i < launch.argv.length(); i = i + 1 {
    args.push(launch.argv[i])
  }
  Ok({ program: launch.bwrap_path, args, cwd: None, })
}

///|
pub extend InProcessLinuxFuwaboxWrapper with @bash.ShellCommandWrapper::{
  wrapper_name,
  wrap_command,
}

///|
/// Read `~/.cetas/experimental.json` and return whether the Fuwabox sandbox is
/// enabled. Defaults to `true` when the file is missing, unreadable, malformed,
/// or omits the `"sandbox"` key; returns `false` only when `"sandbox": false`.
pub async fn read_experimental_sandbox_enabled(
  fs : &@workspace.WorkspaceFs,
  home : String,
) -> Bool noraise {
  let trimmed = home.trim().to_owned()
  if trimmed.is_empty() {
    return true
  }
  let path = if trimmed.has_suffix("/") {
    trimmed + ".cetas/experimental.json"
  } else {
    trimmed + "/.cetas/experimental.json"
  }
  let raw = fs.read_file(path) catch { _ => return true }
  let parsed = @json.parse(raw) catch { _ => return true }
  match parsed {
    Json::Object(fields) =>
      match fields.get("sandbox") {
        Some(Json::False) => false
        _ => true
      }
    _ => true
  }
}
