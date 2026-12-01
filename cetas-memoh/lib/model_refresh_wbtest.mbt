///|
struct MemohRefreshTestFactory {
  id : String
  catalog : @llm.ProviderModelCatalog?
}

///|
impl @llm.RefreshableProviderFactory for MemohRefreshTestFactory with fn provider_id(
  self,
) {
  self.id
}

///|
impl @llm.RefreshableProviderFactory for MemohRefreshTestFactory with fn refresh(
  self,
  _source,
) {
  match self.catalog {
    Some(catalog) => @llm.ProviderBuildResult::Ready(catalog)
    None =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="test",
        detail="fixture provider unreachable",
      )
  }
}

///|
async test "login discovery warms an OpenCode Go catalog for offline startup" {
  @async.with_task_group(group => {
    let home = @fs.tmpdir(prefix="cetas-memoh-warm-")
    group.add_defer(() => @fs.remove(home, recursive=true))
    let fs = @workspace.NativeWorkspaceFs()
    let id = "opencode-go"
    let credential = @oauth.ProviderCredential::ApiKey(
      @oauth.ApiKeyCredential::ApiKeyCredential(secret="test-secret"),
    )
    let store = @credentials.FileProviderCredentialStore(
      fs,
      credentials_path(home),
    )
    store.write(id, credential)
    let cold = build_provider_platform(fs, home)
    assert_eq(cold.catalogs[0].slots().map(slot => slot.model_id), [
      "glm-5.3-flash",
    ])
    let catalog = @llm.ProviderModelCatalog::ProviderModelCatalog(
      provider_id=id,
      slots=["glm-5.3-flash", "glm-5.3"].map(model_id => {
        let slot_id = id + "/" + model_id
        let slot = memoh_test_slot(slot_id, model_id, 128000, ["low", "high"])
        { ..slot, provider_id: id, model_id, }
      }),
    )
    fs.write_file(home + "/model_lists.json", "{\"other\":[]}")
    let factory : &@llm.RefreshableProviderFactory = MemohRefreshTestFactory::{
      id,
      catalog: Some(catalog),
    }
    let unselected : &@llm.RefreshableProviderFactory = MemohRefreshTestFactory::{
      id: "other",
      catalog: None,
    }
    warm_memoh_model_cache(
      fs,
      home,
      [unselected, factory],
      id,
      @llm.ProviderConfigSource::ProviderConfigSource(
        provider_credential=Some(credential),
        credential_store=Some(store),
      ),
    )
    let entries = read_memoh_model_cache(fs, home)
    assert_eq(entries.get("other"), Some(Json::array([])))
    let warm = build_provider_platform(fs, home)
    assert_eq(warm.catalogs[0].slots().map(slot => slot.model_id), [
      "glm-5.3-flash", "glm-5.3",
    ])
    fs.write_file(home + "/model_lists.json", "{bad json")
    let fallback = build_provider_platform(fs, home)
    assert_eq(fallback.catalogs[0].slots().map(slot => slot.model_id), [
      "glm-5.3-flash",
    ])
  })
}

///|
async test "background discovery updates live and subsequent Memoh sessions" {
  @async.with_task_group(group => {
    let home = @fs.tmpdir(prefix="cetas-memoh-refresh-")
    group.add_defer(() => @fs.remove(home, recursive=true))
    let first = memoh_test_slot("test/a", "A", 128000, ["low", "high"])
    let restored_efforts : Array[String] = []
    let updated = { ..first, context_window: Some(200000), }
    let updated = {
      ..updated,
      rebuild_on_effort: Some(effort => {
        restored_efforts.push(effort)
        updated
      }),
    }
    let second = memoh_test_slot("test/b", "B", 128000, [])
    let initial = @llm.ProviderModelCatalog::ProviderModelCatalog(
      provider_id="test",
      slots=[first],
    )
    let refreshed = @llm.ProviderModelCatalog::ProviderModelCatalog(
      provider_id="test",
      slots=[updated, second],
    )
    let factory : &@llm.RefreshableProviderFactory = MemohRefreshTestFactory::{
      id: "test",
      catalog: Some(refreshed),
    }
    let source = @llm.ProviderConfigSource::ProviderConfigSource()
    let host = {
      ..gate_host(group, initial),
      home,
      refresh_jobs: [{ factory, source, }],
    }
    let updates : Array[Array[@acp.SessionConfigOption]] = []
    let base = gate_context()
    let context = @acp.agent_context(
      request_broker=_ => Err(AgentContextBrokerFailure(method_name="unused")),
      notification_broker=fn(notification) {
        if notification is @acp.ClientNotification::SessionUpdate(params) &&
          params.update is @acp.SessionUpdate::ConfigOptionUpdate(update) {
          updates.push(update.config_options)
        }
        Ok(())
      },
      client_info=base.client_info,
    )
    let params = @acp.NewSessionParams::{
      cwd: ".",
      additional_directories: Omitted,
      mcp_servers: [],
      meta: Omitted,
    }
    let session = host.handle_new_session(context, params)
    let router = host.require_session(session.session_id).router
    router.select_effort("test/a", "high")
    host.refresh_model_lists()
    assert_eq(router.list_slot_ids(), ["test/a", "test/b"])
    assert_eq(router.active_slot_id(), "test/a")
    assert_eq(router.active_effort(), Some("high"))
    assert_eq(restored_efforts, ["high"])
    assert_eq(router_context_window(router), Some(200000))
    assert_eq(updates.length(), 1)
    guard updates[0][0].kind is @acp.SessionConfigOptionKind::Select(select) &&
      select.options is @acp.SessionConfigSelectOptions::Ungrouped(options) else {
      fail("expected an updated model picker")
    }
    assert_eq(options.map(option => option.value), ["test/a", "test/b"])
    let probe = host.handle_new_session(context, params)
    assert_eq(host.require_session(probe.session_id).router.list_slot_ids(), [
      "test/a", "test/b",
    ])
    let failing : &@llm.RefreshableProviderFactory = MemohRefreshTestFactory::{
      id: "test",
      catalog: None,
    }
    { ..host, refresh_jobs: [{ factory: failing, source, }], }.refresh_model_lists()
    assert_eq(updates.length(), 1)
    assert_eq(router.list_slot_ids(), ["test/a", "test/b"])
    assert_eq(
      read_memoh_model_cache(host.fs, home).get("test"),
      Some(catalog_model_records(refreshed)),
    )
    let removed = @llm.ProviderModelCatalog::ProviderModelCatalog(
      provider_id="test",
      slots=[second],
    )
    let replacement : &@llm.RefreshableProviderFactory = MemohRefreshTestFactory::{
      id: "test",
      catalog: Some(removed),
    }
    { ..host, refresh_jobs: [{ factory: replacement, source, }], }.refresh_model_lists()
    assert_eq(router.active_slot_id(), "test/b")
    assert_eq(router.active_effort(), None)
    assert_eq(updates.length(), 3)
    host.shutdown()
  })
}
