///|
fn keychain_osstatus_hint(status : Int32) -> String {
  match status {
    -25308 =>
      "OSStatus -25308 (errSecInteractionNotAllowed: Keychain is locked or running in a headless/SSH session; unlock with `security unlock-keychain`)"
    -25293 =>
      "OSStatus -25293 (errSecAuthFailed: Keychain authorization was denied or password was incorrect)"
    -128 =>
      "OSStatus -128 (errSecUserCanceled: Keychain prompt was cancelled by the user)"
    -25295 =>
      "OSStatus -25295 (errSecNoDefaultKeychain: no default user Keychain is configured)"
    code => "OSStatus \{code}"
  }
}

///|
/// The host injects the addon callbacks per runtime. It uses the same
/// string-to-Promise<string> FFI shape as a UI request, but no credential
/// record ever goes through the UI callback.
#export_name("cetas_js_runtime_set_keychain")
pub fn cetas_js_runtime_set_keychain(
  runtime : CetasJsRuntime,
  available : JsCancelCheck,
  request : JsUiRequestCallback,
) -> Unit {
  runtime.keychain_callbacks = Some((available, request))
}

///|
fn CetasJsRuntime::keychain_available(self : CetasJsRuntime) -> Bool {
  match self.keychain_callbacks {
    Some((available, _)) => available.is_cancelled()
    None => false
  }
}

///|
async fn credential_store(
  runtime : CetasJsRuntime,
) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError {
  @cetas_core.open_provider_credential_store(
    @workspace.JsWorkspaceFs(),
    home=runtime.config.home,
    keychain=service => {
      match runtime.keychain_callbacks {
        Some((available, request)) if available.is_cancelled() =>
          ({ service, request, } : JsKeychainStore)
          as &@oauth.ProviderCredentialStore
        _ =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas-js.credentials",
            detail="configured Keychain credential storage is unavailable on this host; use /credentials file to switch",
          )
      }
    },
  )
}

///|
priv struct JsKeychainStore {
  service : String
  request : JsUiRequestCallback
}

///|
async fn JsKeychainStore::call(
  self : JsKeychainStore,
  op : String,
  account : String,
  record? : String,
) -> Json raise @oauth.OAuthError {
  guard @cetas_core.valid_provider_id(account) else {
    raise @oauth.OAuthError::HttpError("invalid Keychain credential account")
  }
  let request = {
    "op": Json::string(op),
    "service": Json::string(self.service),
    "account": Json::string(account),
  }
  if record is Some(value) {
    request["record"] = Json::string(value)
  }
  // Rejections and unknown addon statuses are deliberately redacted. The
  // request and the raw response can both contain a live credential.
  let response = self.request.invoke(Json::object(request).stringify()).wait() catch {
      _ =>
        raise @oauth.OAuthError::HttpError("Keychain credential \{op} failed")
    }
  let reply : Json = @json.parse(response) catch {
    _ => raise @oauth.OAuthError::ParseError("invalid Keychain response")
  }
  match reply {
    Json::Object(fields) =>
      match fields.get("ok") {
        Some(Json::True) => reply
        Some(Json::False) =>
          if fields.get("kind") is Some(Json::String("unavailable")) {
            raise @oauth.OAuthError::HttpError(
              "Keychain credential storage is unavailable",
            )
          } else {
            let detail = match fields.get("status") {
              Some(Json::Number(code, ..)) =>
                ": " + keychain_osstatus_hint(code.to_int())
              _ => ""
            }
            raise @oauth.OAuthError::HttpError(
              "Keychain credential \{op} failed\{detail}",
            )
          }
        _ => raise @oauth.OAuthError::ParseError("invalid Keychain response")
      }
    _ => raise @oauth.OAuthError::ParseError("invalid Keychain response")
  }
}

///|
impl @oauth.ProviderCredentialStore for JsKeychainStore with fn read(
  self,
  account,
) {
  match self.call("read", account) {
    { "record": Null, .. } => None
    { "record": String(record), .. } =>
      Some(
        @credentials.parse_provider_credential_text(record, account) catch {
          _ =>
            raise @oauth.OAuthError::ParseError(
              "invalid Keychain credential record",
            )
        },
      )
    _ => raise @oauth.OAuthError::ParseError("invalid Keychain read response")
  }
}

///|
impl @oauth.ProviderCredentialStore for JsKeychainStore with fn write(
  self,
  account,
  credential,
) {
  ignore(
    self.call(
      "write",
      account,
      record=@credentials.encode_provider_credential(credential),
    ),
  )
}

///|
impl @oauth.ProviderCredentialStore for JsKeychainStore with fn delete(
  self,
  account,
) {
  ignore(self.call("delete", account))
}

///|
fn credential_backend_command(
  runtime : CetasJsRuntime,
  ui : &@posoco.UiPort,
  before_save : async () -> Unit,
) -> @credentials.CredentialBackendCommand {
  let fs = @workspace.JsWorkspaceFs()
  let home = runtime.config.home
  @credentials.CredentialBackendCommand(
    ui~,
    load=() => @cetas_core.read_credential_backend(fs, home~),
    save=backend => {
      before_save()
      @cetas_core.write_credential_backend(fs, home~, backend~)
    },
    keychain_available=() => runtime.keychain_available(),
  )
}

///|
/// Publish the same descriptor with or without an Agent. Listing never
/// reads settings, opens a native store, or invokes the UiPort.
#export_name("cetas_js_runtime_credential_commands")
pub fn cetas_js_runtime_credential_commands(runtime : CetasJsRuntime) -> String {
  let command = credential_backend_command(runtime, @posoco.NoopUiPort(), () => {
    ()
  })
  Json::array(command.commands().map(command_def_to_json)).stringify()
}

///|
/// The host owns idle admission and retirement. Only the command's confirmed
/// save callback may cross the restart boundary; selection and confirmation
/// still use the normal host UiPort.
#export_name("cetas_js_runtime_invoke_credentials")
pub fn cetas_js_runtime_invoke_credentials(
  runtime : CetasJsRuntime,
  args_json : String,
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
  before_save : JsUiRequestCallback,
) -> @js_async.Promise[String] {
  @js_async.Promise::from_async() <| () => {
    let args = @json.parse(args_json) catch {
      _ =>
        raise @posoco.CommandError::InvalidArgs(
          reason="command arguments must be valid JSON",
        )
    }
    let command = credential_backend_command(
      runtime,
      JsUiPort(render_callback, request_callback),
      () => {
        if before_save.invoke("").wait() != "ready" {
          raise @posoco.CommandError::ExecutionFailed(
            "credential switch requires an idle host",
          )
        }
      },
    )
    command_outcome_to_json(command.invoke("credentials", args)).stringify()
  }
}
