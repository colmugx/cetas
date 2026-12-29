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
/// Credential-bearing environment variable names never cross into the sandbox.
fn sandbox_env_key_is_secret(name : String) -> Bool {
  let upper = StringBuilder()
  for ch in name {
    if ch >= 'a' && ch <= 'z' {
      upper.write_char((ch.to_int() - 32).unsafe_to_char())
    } else {
      upper.write_char(ch)
    }
  }
  let key = upper.to_string()
  for
    needle in [
      "KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASS", "CREDENTIAL", "AUTH",
      "COOKIE", "SESSION", "PRIVATE",
    ] {
    if key.contains(needle) {
      return true
    }
  }
  false
}

///|
/// Host environment for sandboxed commands: the user's real `PATH`, `HOME`,
/// `TMPDIR`, and toolchain variables are preserved so builds behave like the
/// user's terminal, while credential-bearing keys are dropped.
pub fn sandbox_env_from_host() -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for name, value in @env.get_env_vars() {
    if !sandbox_env_key_is_secret(name) {
      out.push((name, value))
    }
  }
  out
}

///|
fn sandbox_env_value(env : Array[(String, String)], name : String) -> String? {
  for pair in env {
    if pair.0 == name {
      return Some(pair.1)
    }
  }
  None
}

///|
/// Locations holding private keys, cloud credentials, or agent tokens. The
/// sandbox reads broadly, so these are denied explicitly.
pub fn default_sandbox_hidden_paths(home : String) -> Array[String] {
  let trimmed = home.trim().to_owned()
  if trimmed.is_empty() || !trimmed.has_prefix("/") || trimmed == "/" {
    return []
  }
  let base = if trimmed.has_suffix("/") && trimmed.length() > 1 {
    trimmed[:trimmed.length() - 1].to_owned()
  } else {
    trimmed
  }
  let rels : Array[String] = [
    ".ssh", ".aws", ".azure", ".boto", ".gnupg", ".kube", ".s3cfg", ".terraform.d",
    ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".vault-token", ".password-store",
    ".cetas", ".codex/auth.json", ".claude/.credentials.json", ".gemini/oauth_creds.json",
    ".moon/credentials.json", ".cargo/credentials", ".cargo/credentials.toml", ".docker/config.json",
    ".config/gcloud", ".config/gh", ".config/git/credentials", ".config/hub", ".config/op",
    ".local/share/keyrings", "Library/Keychains",
  ]
  let out : Array[String] = []
  for rel in rels {
    out.push(base + "/" + rel)
  }
  out
}

///|
fn trim_trailing_slash(path : String) -> String {
  let trimmed = path.trim().to_owned()
  if trimmed.has_suffix("/") && trimmed.length() > 1 {
    trimmed[:trimmed.length() - 1].to_owned()
  } else {
    trimmed
  }
}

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
  hidden_paths : Array[String]
}

///|
pub fn InProcessMacosFuwaboxWrapper::new(
  workspace~ : @workspace.WorkspacePolicy,
  home~ : String = "",
  sandbox_exec_path~ : String = default_macos_sandbox_exec_path,
  env_bin_path~ : String = default_unix_env_path,
  tmp_dir~ : String = "/tmp",
  network~ : @fuwabox.NetworkPolicy = @fuwabox.NetworkPolicy::Deny,
  env~ : Array[(String, String)] = sandbox_env_from_host(),
  extra_hidden_paths~ : Array[String] = [],
) -> InProcessMacosFuwaboxWrapper {
  let hidden : Array[String] = []
  for path in default_sandbox_hidden_paths(home) {
    hidden.push(path)
  }
  for path in extra_hidden_paths {
    hidden.push(path)
  }
  {
    workspace,
    sandbox_exec_path,
    env_bin_path,
    tmp_dir,
    network,
    env,
    hidden_paths: hidden,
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
  // Broad read baseline: `/` is readable and executable, then explicit roots
  // re-open writes and sensitive paths are denied last (Seatbelt is
  // last-match-wins).
  let rules : Array[@fuwabox.PathRule] = [
    { path: "/", access: ReadOnly, },
    { path: "/dev/null", access: ReadWrite, },
    { path: "/dev/zero", access: ReadWrite, },
    { path: "/dev/tty", access: ReadWrite, },
    { path: root, access: ReadWrite, },
    { path: root + "/.git", access: ReadOnly, },
    { path: root + "/.env", access: Hidden, },
    { path: root + "/.env.local", access: Hidden, },
    { path: self.tmp_dir, access: ReadWrite, },
  ]
  match sandbox_env_value(self.env, "TMPDIR") {
    Some(raw) => {
      let dir = trim_trailing_slash(raw)
      if dir != self.tmp_dir && dir.has_prefix("/") && dir.length() > 1 {
        rules.push({ path: dir, access: ReadWrite, })
      }
    }
    None => ()
  }
  for hidden in self.hidden_paths {
    let trimmed = hidden.trim().to_owned()
    if !trimmed.is_empty() {
      rules.push({ path: trimmed, access: Hidden, })
    }
  }
  let policy : @fuwabox.CapabilityPolicy = {
    filesystem: { baseline_read_only: false, rules, },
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
  hidden_paths : Array[String]
  classify_path : (String) -> @fuwabox.PathTargetKind
}

///|
pub fn InProcessLinuxFuwaboxWrapper::new(
  workspace~ : @workspace.WorkspacePolicy,
  helper_exe~ : String,
  home~ : String = "",
  bwrap_path~ : String = "/usr/bin/bwrap",
  tmp_dir~ : String = "/tmp",
  network~ : @fuwabox.NetworkPolicy = @fuwabox.NetworkPolicy::Deny,
  env~ : Array[(String, String)] = sandbox_env_from_host(),
  extra_hidden_paths~ : Array[String] = [],
  classify_path~ : (String) -> @fuwabox.PathTargetKind,
) -> InProcessLinuxFuwaboxWrapper {
  let hidden : Array[String] = []
  for path in default_sandbox_hidden_paths(home) {
    hidden.push(path)
  }
  for path in extra_hidden_paths {
    hidden.push(path)
  }
  {
    workspace,
    helper_exe,
    bwrap_path,
    tmp_dir,
    network,
    env,
    hidden_paths: hidden,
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
  match sandbox_env_value(self.env, "TMPDIR") {
    Some(raw) => {
      let dir = trim_trailing_slash(raw)
      if dir != self.tmp_dir && dir.has_prefix("/") && dir.length() > 1 {
        let kind = (self.classify_path)(dir)
        if kind != @fuwabox.PathTargetKind::Missing {
          rules.push({ path: dir, access: ReadWrite, })
          resolved_rules.push({
            path: dir,
            access: ReadWrite,
            target_kind: kind,
          })
        }
      }
    }
    None => ()
  }
  for hidden in self.hidden_paths {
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
