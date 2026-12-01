///|
/// `/credentials` for interactive console hosts. The extension only manages
/// the persisted backend choice; credential stores are reopened on the next
/// process, so a switch never moves a live session between backends.
fn credential_backend_extension(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  ui : &@posoco.UiPort,
) -> @credentials.CredentialBackendCommand {
  @credentials.CredentialBackendCommand(
    ui~,
    load=() => @cetas_core.read_credential_backend(fs, home~),
    save=backend => @cetas_core.write_credential_backend(fs, home~, backend~),
    keychain_available=() => {
      @credentials.KeychainProviderCredentialStore::supported()
    },
  )
}

///|
/// Descriptor list for the bootstrap phase, where no Agent exists yet. Listing
/// never reads settings or opens a store.
pub fn ConsoleBootstrap::credentials_json(self : ConsoleBootstrap) -> Json {
  let ui : &@posoco.UiPort = HubUiPort::new(
    self.hub,
    self.ui_registry,
    "",
    native_ui=self.native_ui,
  )
  let command = credential_backend_extension(self.fs, home=self.home, ui)
  Json::array(command.commands().map(console_command_def_json))
}

///|
/// Bootstrap-phase `/credentials`: the same select/confirm flow a composed
/// session uses, answered through the hub UI registry.
pub async fn ConsoleBootstrap::invoke_credentials(
  self : ConsoleBootstrap,
  args : Json,
) -> Json {
  let ui : &@posoco.UiPort = HubUiPort::new(
    self.hub,
    self.ui_registry,
    "",
    native_ui=self.native_ui,
  )
  let command = credential_backend_extension(self.fs, home=self.home, ui)
  let outcome = command.invoke("credentials", args) catch {
    error => @posoco.CommandOutcome::Failure(reason=error.to_string())
  }
  console_command_outcome_json(outcome)
}
