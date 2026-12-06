///|
let credential_manifest_id : String = "cetas.credentials"

///|
fn credential_settings_error(detail : String) -> @posoco.CompositionError {
  @posoco.CompositionError::ManifestSchemaError(
    manifest_id=credential_manifest_id,
    detail~,
  )
}

///|
async fn read_credential_settings(
  fs : &@workspace.WorkspaceFs,
  path : String,
) -> Json raise @posoco.CompositionError {
  match @workspace.read_file_result(fs, path) {
    Missing => Json::object(Map([]))
    Failed(message) =>
      raise credential_settings_error("\{path} read failed: \{message}")
    Content(text) => {
      let source = text.strip_prefix("\uFEFF").unwrap_or(text[:])
      @json.parse(source) catch {
        _ =>
          raise credential_settings_error(
            "credential backend settings must be valid JSON",
          )
      }
    }
  }
}

///|
async fn read_credential_backend_at(
  fs : &@workspace.WorkspaceFs,
  path : String,
) -> @credentials.CredentialBackend raise @posoco.CompositionError {
  let settings = read_credential_settings(fs, path)
  @credentials.parse_credential_backend(settings) catch {
    @credentials.CredentialBackendConfigError::InvalidSettingsObject =>
      raise credential_settings_error(
        "credential backend settings must be a JSON object",
      )
    @credentials.CredentialBackendConfigError::InvalidBackend =>
      raise credential_settings_error(
        "invalid credential_backend setting; expected file or keychain",
      )
  }
}

///|
pub async fn read_credential_backend(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
) -> @credentials.CredentialBackend raise @posoco.CompositionError {
  read_credential_backend_at(fs, settings_path(home))
}

///|
pub async fn write_credential_backend(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  backend~ : @credentials.CredentialBackend,
) -> Unit raise @posoco.CompositionError {
  let path = settings_path(home)
  let settings = read_credential_settings(fs, path)
  guard settings is Object(fields) else {
    raise credential_settings_error(
      "credential backend settings must be a JSON object",
    )
  }
  fields[@credentials.CREDENTIAL_BACKEND_SETTING] = Json::string(backend.id())
  try {
    fs.mkdir(cetas_dir(home), recursive=true)
    fs.write_file_atomic(path, settings.stringify(indent=2) + "\n")
  } catch {
    _ =>
      raise credential_settings_error(
        "could not save the credential backend setting",
      )
  }
}

///|
fn validate_credential_id(id : String) -> Unit raise @oauth.OAuthError {
  if !valid_provider_id(id) {
    raise @oauth.OAuthError::HttpError("Invalid provider credential identifier")
  }
}

///|
priv struct ConfiguredCredentialStore {
  fs : &@workspace.WorkspaceFs
  settings : String
  backend : @credentials.CredentialBackend
  inner : &@oauth.ProviderCredentialStore
  mut retired : Bool
}

///|
fn credential_store_retired_error() -> @oauth.OAuthError {
  @oauth.OAuthError::HttpError(
    "Credential storage changed; restart Cetas before using credentials",
  )
}

///|
async fn ConfiguredCredentialStore::check(
  self : ConfiguredCredentialStore,
) -> Unit raise @oauth.OAuthError {
  if self.retired {
    raise credential_store_retired_error()
  }
  let current = read_credential_backend_at(self.fs, self.settings) catch {
    _ =>
      raise @oauth.OAuthError::HttpError(
        "Cannot verify credential storage settings",
      )
  }
  if current != self.backend {
    self.retired = true
  }
  if self.retired {
    raise credential_store_retired_error()
  }
}

///|
impl @oauth.ProviderCredentialStore for ConfiguredCredentialStore with fn read(
  self,
  id,
) {
  validate_credential_id(id)
  self.check()
  self.inner.read(id)
}

///|
impl @oauth.ProviderCredentialStore for ConfiguredCredentialStore with fn write(
  self,
  id,
  credential,
) {
  validate_credential_id(id)
  self.check()
  self.inner.write(id, credential)
}

///|
impl @oauth.ProviderCredentialStore for ConfiguredCredentialStore with fn delete(
  self,
  id,
) {
  validate_credential_id(id)
  self.check()
  self.inner.delete(id)
}

///|
fn native_credential_keychain(
  service : String,
) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError {
  if !@credentials.KeychainProviderCredentialStore::supported() {
    raise credential_settings_error(
      "configured Keychain credential storage is unavailable on this host",
    )
  }
  (
    @credentials.KeychainProviderCredentialStore(service~) :
    &@oauth.ProviderCredentialStore)
}

///|
/// Open the selected provider store for one Cetas home. The resulting store
/// cannot silently follow later changes to the backend setting.
pub async fn open_provider_credential_store(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  keychain? : async (String) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError,
) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError {
  open_credential_store_at(
    fs,
    settings=settings_path(home),
    state_dir=cetas_dir(home),
    file_dir=credentials_path(home),
    product="cetas",
    keychain?,
  )
}

///|
/// Open a provider store for a separately configured product, such as Memoh.
pub async fn open_credential_store_at(
  fs : &@workspace.WorkspaceFs,
  settings~ : String,
  state_dir~ : String,
  file_dir~ : String,
  product~ : String,
  keychain? : async (String) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError,
) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError {
  let backend = read_credential_backend_at(fs, settings)
  let inner : &@oauth.ProviderCredentialStore = match backend {
    File =>
      (
        @credentials.FileProviderCredentialStore(fs, file_dir) :
        &@oauth.ProviderCredentialStore)
    Keychain => {
      fs.mkdir(state_dir, recursive=true) catch {
        _ => ()
      }
      let root = fs.realpath(state_dir) catch {
        _ =>
          raise credential_settings_error(
            "could not resolve the Keychain credential namespace",
          )
      }
      let service = "com.posoco.\{product}.provider-credentials:\{root}"
      match keychain {
        Some(open) => open(service)
        None => native_credential_keychain(service)
      }
    }
  }
  ({ fs, settings, backend, inner, retired: false, } : ConfiguredCredentialStore)
  as &@oauth.ProviderCredentialStore
}
