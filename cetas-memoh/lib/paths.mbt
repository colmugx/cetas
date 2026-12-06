///|
/// Dedicated Cetas-Memoh state directory.
///
/// The lookup order is:
/// 1. `CETAS_MEMOH_HOME` when non-empty.
/// 2. `/data/.cetas-memoh` when `/data` is a mounted directory (Memoh's
///    container workspace volume).
/// 3. `$HOME/.cetas-memoh` for local development.
/// 4. `.cetas-memoh` as a last-resort relative fallback.
///
/// Checking `/data` ahead of `HOME` matters inside the container: Memoh starts
/// the ACP process with `HOME=/data`, while an interactive container shell (for
/// example `docker exec` or a terminal session running `cetas-memoh setup`)
/// typically has `HOME=/root`. Putting `/data` first guarantees both processes
/// converge on `/data/.cetas-memoh` without requiring the operator to export
/// `CETAS_MEMOH_HOME` by hand.
pub fn default_home(fs : &@workspace.WorkspaceFs) -> String {
  match @env.get_env_var("CETAS_MEMOH_HOME") {
    Some(value) => {
      let trimmed = value.trim().to_owned()
      if !trimmed.is_empty() {
        return trimmed
      }
    }
    None => ()
  }
  if fs.is_dir("/data") {
    return "/data/.cetas-memoh"
  }
  match @env.get_env_var("HOME") {
    Some(home) => {
      let trimmed = home.trim().to_owned()
      if !trimmed.is_empty() {
        return trimmed + "/.cetas-memoh"
      }
    }
    None => ()
  }
  ".cetas-memoh"
}

///|
pub fn providers_path(home : String) -> String {
  home + "/providers.json"
}

///|
pub fn credentials_path(home : String) -> String {
  home + "/credentials"
}

///|
pub fn models_cache_path(home : String) -> String {
  home + "/cache/models.json"
}

///|
fn sessions_path(home : String) -> String {
  home + "/sessions"
}
