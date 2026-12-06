///|
/// magpie_manager.mbt — JS host Magpie adapter over shared `cetas-core` types.
pub using @cetas_core {
  type MagpieBinding,
  type ModelManagerFace,
  type MagpieHostSettings,
  MAGPIE_PROVIDER_ID,
  MAGPIE_PICKER_PROVIDER,
  publish_manager_status,
  magpie_setup_entry_json,
}

///|
async fn read_magpie_host_settings(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  cred_store~ : &@oauth.ProviderCredentialStore,
  warn~ : (String) -> Unit,
) -> MagpieHostSettings? raise @posoco.CompositionError {
  @cetas_core.read_magpie_host_settings(
    fs,
    home~,
    cred_store~,
    manifest_id="cetas-js.magpie",
    warn=fn(msg) { warn(msg) },
  )
}

///|
fn bind_magpie_manager(
  settings : MagpieHostSettings,
  transport~ : &@magpie.MagpieTransport? = None,
) -> MagpieBinding raise @posoco.CompositionError {
  @cetas_core.bind_magpie_manager(
    settings,
    transport~,
    manifest_id="cetas-js.magpie",
  )
}
