///|
async test "credential setting defaults to file, preserves unrelated settings and rejects invalid values" {
  let fs = FakeFs()
  let home = "/home"
  let path = settings_path(home)
  assert_true(read_credential_backend(fs, home~) is File)
  fs.files[path] = "\uFEFF{\"providers\":{\"fixture\":{}},\"model\":\"fixture/model\"}"
  write_credential_backend(fs, home~, backend=Keychain)
  let saved = @json.parse(fs.files[path])
  assert_eq(saved, {
    "providers": { "fixture": {} },
    "model": "fixture/model",
    "credential_backend": "keychain",
  })
  fs.fail_ops["write_file_atomic"] = true
  try write_credential_backend(fs, home~, backend=File) catch {
    @posoco.CompositionError::ManifestSchemaError(detail~, ..) =>
      assert_eq(detail, "could not save the credential backend setting")
    error => raise error
  } noraise {
    _ => fail("expected the atomic write to fail")
  }
  assert_eq(@json.parse(fs.files[path]), saved)
  fs.files[path] = "{\"credential_backend\":\"private-invalid-value\"}"
  try read_credential_backend(fs, home~) catch {
    @posoco.CompositionError::ManifestSchemaError(detail~, ..) =>
      assert_eq(
        detail, "invalid credential_backend setting; expected file or keychain",
      )
    error => raise error
  } noraise {
    _ => fail("invalid backend must not default to file")
  }
}

///|
async test "credential settings read failures name the path and cause" {
  let fs = FakeFs()
  let home = "/home"
  let path = settings_path(home)
  fs.files[path] = "{}"
  fs.fail_ops["read_file"] = true
  try read_credential_backend(fs, home~) catch {
    @posoco.CompositionError::ManifestSchemaError(detail~, ..) =>
      assert_eq(detail, "\{path} read failed: read failed")
    error => raise error
  } noraise {
    _ => fail("a settings read failure must not default to file")
  }
}

///|
async test "configured stores reject stale operations without falling back or migrating" {
  let fs = FakeFs()
  let home = "/home"
  let keychain = @oauth.InMemoryProviderCredentialStore()
  let source : &@oauth.ProviderCredentialStore = keychain
  let credential = @oauth.ProviderCredential::ApiKey(
    @oauth.ApiKeyCredential(secret="synthetic"),
  )
  let old = open_provider_credential_store(fs, home~)
  old.write("fixture", credential)
  let old_path = credentials_path(home) + "/fixture.json"
  let original = fs.files[old_path]
  write_credential_backend(fs, home~, backend=Keychain)
  let current = open_provider_credential_store(fs, home~, keychain=_ => source)
  assert_true(current.read("fixture") is None)
  for
    action in [
      async fn() { ignore(old.read("fixture")) },
      async fn() { old.write("fixture", credential) },
      async fn() { old.delete("fixture") },
    ] {
    try action() catch {
      @oauth.OAuthError::HttpError(detail) =>
        assert_true(detail.contains("restart Cetas"))
      error => raise error
    } noraise {
      _ => fail("the old backend must not be used")
    }
  }
  current.write("fixture", credential)
  assert_eq(fs.files[old_path], original)
  assert_true(keychain.read("fixture") is Some(_))
  current.delete("fixture")
  assert_true(keychain.read("fixture") is None)
  assert_eq(fs.files[old_path], original)
  write_credential_backend(fs, home~, backend=File)
  try old.read("fixture") catch {
    @oauth.OAuthError::HttpError(detail) =>
      assert_true(detail.contains("restart Cetas"))
    error => raise error
  } noraise {
    _ => fail("switching back must not revive a retired store")
  }
  let reopened = open_provider_credential_store(fs, home~)
  assert_true(reopened.read("fixture") is Some(_))
}

///|
async test "Keychain namespaces separate Cetas homes and Memoh without probing real credentials" {
  let fs = FakeFs()
  let services : Array[String] = []
  let fake : &@oauth.ProviderCredentialStore = @oauth.InMemoryProviderCredentialStore()
  let open : async (String) -> &@oauth.ProviderCredentialStore raise @posoco.CompositionError = service => {
    services.push(service)
    fake
  }
  for home in ["/one", "/two"] {
    write_credential_backend(fs, home~, backend=Keychain)
    ignore(open_provider_credential_store(fs, home~, keychain=open))
  }
  fs.files["/one/settings.json"] = "{\"credential_backend\":\"keychain\"}"
  ignore(
    open_credential_store_at(
      fs,
      settings="/one/settings.json",
      state_dir="/one",
      file_dir="/one/credentials",
      product="cetas-memoh",
      keychain=open,
    ),
  )
  assert_eq(services, [
    "com.posoco.cetas.provider-credentials:/one/.cetas", "com.posoco.cetas.provider-credentials:/two/.cetas",
    "com.posoco.cetas-memoh.provider-credentials:/one",
  ])
  try
    open_provider_credential_store(fs, home="/one", keychain=_ => {
      raise credential_settings_error(
        "configured Keychain credential storage is unavailable on this host",
      )
    })
  catch {
    @posoco.CompositionError::ManifestSchemaError(detail~, ..) =>
      assert_true(detail.contains("unavailable"))
    error => raise error
  } noraise {
    _ => fail("unavailable Keychain must not fall back")
  }
}

///|
async test "provider_config_source honors injected credential_store under Keychain backend" {
  let fs = FakeFs()
  let home = "/keychain-home"
  write_credential_backend(fs, home~, backend=Keychain)
  let store = @oauth.InMemoryProviderCredentialStore()
  let provider_id = @zai_coding_plan.zai_coding_plan_provider_id()
  store.write(
    provider_id,
    @oauth.ProviderCredential::ApiKey(
      @oauth.ApiKeyCredential(secret="zai-keychain-secret"),
    ),
  )
  let injected : &@oauth.ProviderCredentialStore = store
  let source = provider_config_source(
    fs,
    home~,
    provider_id~,
    label="cetas-js",
    credential_store=Some(injected),
  )
  assert_true(source is Some(_))
  let config = @zai_coding_plan.zai_coding_plan_build_config(source.unwrap())
  assert_true(config is Some(_))
}
