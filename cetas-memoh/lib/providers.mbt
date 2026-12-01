///|
/// Product-local provider composition. This file deliberately does not import
/// cetas-core: cetas-memoh owns its provider registry and durable layout.
pub(all) struct ProviderIssue {
  provider_id : String
  detail : String
}

///|
pub(all) struct ProviderPlatform {
  catalogs : Array[@llm.ProviderModelCatalog]
  credential_store : @credentials.FileProviderCredentialStore
  issues : Array[ProviderIssue]
  priv refresh_jobs : Array[MemohRefreshJob]
}

///|
priv struct MemohRefreshJob {
  factory : &@llm.RefreshableProviderFactory
  source : @llm.ProviderConfigSource
}

///|
fn valid_provider_id(id : String) -> Bool {
  if id.is_empty() {
    return false
  }
  for i in 0..<id.length() {
    let c = id[i]
    let ok = (c >= 'a' && c <= 'z') ||
      (c >= 'A' && c <= 'Z') ||
      (c >= '0' && c <= '9') ||
      c == '_' ||
      c == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
fn memoh_builtin_provider_factories(
  ctx : @devkit.ExtContext,
) -> Array[(&@llm.ProviderFactory, &@llm.RefreshableProviderFactory)] {
  let deepseek = @deepseek.DeepSeekProvider(ctx~)
  let kimi = @kimi.KimiProvider(ctx~)
  let openai = @openai.OpenAIProvider()
  let opencode = @opencode_zen.OpenCodeZenProvider(ctx~)
  let opencode_go = @opencode_go.OpenCodeGoProvider(ctx~)
  let openrouter = @openrouter.OpenRouterProvider(ctx~)
  let zai = @zai.ZaiProvider(ctx~)
  let zai_coding_plan = @zai_coding_plan.ZaiCodingPlanProvider(ctx~)
  [
    (deepseek, deepseek),
    (kimi, kimi),
    (openai, openai),
    (opencode, opencode),
    (opencode_go, opencode_go),
    (openrouter, openrouter),
    (zai, zai),
    (zai_coding_plan, zai_coding_plan),
  ]
}

///|
fn provider_factories(
  ctx : @devkit.ExtContext,
  settings : Map[String, Json],
  builtins : Array[(&@llm.ProviderFactory, &@llm.RefreshableProviderFactory)],
) -> Array[&@llm.ProviderFactory] {
  let result : Array[&@llm.ProviderFactory] = []
  let claimed : Map[String, Unit] = Map::from_array([])
  for pair in builtins {
    let (factory, _) = pair
    claimed[factory.provider_id()] = ()
    result.push(factory)
  }
  for provider_id, _ in settings {
    if !valid_provider_id(provider_id) {
      continue
    }
    if !claimed.contains(provider_id) {
      let custom = @custom.CustomProvider(provider_id, ctx~)
      result.push(custom as &@llm.ProviderFactory)
    }
  }
  result
}

///|
/// providers.json is a direct object keyed by provider id. Provider-specific
/// values are opaque to this host and are interpreted only by their extension.
pub async fn load_provider_settings(
  fs : &@workspace.WorkspaceFs,
  home : String,
) -> Map[String, Json] raise @posoco.CompositionError {
  match @workspace.read_file_result(fs, providers_path(home)) {
    Missing => Map::from_array([])
    Failed(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas-memoh.providers",
        detail="providers.json read failed: " + message,
      )
    Content(text) => {
      let parsed = @json.parse(text) catch {
        _ =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas-memoh.providers",
            detail="providers.json is not valid JSON",
          )
      }
      match parsed {
        Json::Object(settings) => {
          for provider_id, _ in settings {
            if !valid_provider_id(provider_id) {
              raise @posoco.CompositionError::ManifestSchemaError(
                manifest_id="cetas-memoh.providers",
                detail="invalid provider id '" + provider_id + "'",
              )
            }
          }
          settings
        }
        _ =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas-memoh.providers",
            detail="providers.json must be an object keyed by provider id",
          )
      }
    }
  }
}

///|
pub async fn build_provider_platform(
  fs : &@workspace.WorkspaceFs,
  home : String,
) -> ProviderPlatform raise @posoco.CompositionError {
  let settings = load_provider_settings(fs, home)
  let ctx = @devkit.ExtContext::default()
  let builtins = memoh_builtin_provider_factories(ctx)
  let factories = provider_factories(ctx, settings, builtins)
  let cache = read_memoh_model_cache(fs, home) catch {
    error => {
      memoh_warn(
        "cetas-memoh: model_lists.json read failed: " + error.to_string() + "\n",
      )
      Map::from_array([])
    }
  }
  let refresh_factories = Map::from_array(
    builtins.map(pair => (pair.0.provider_id(), pair.1)),
  )
  let refresh_jobs : Array[MemohRefreshJob] = []
  let store = @credentials.FileProviderCredentialStore(
    fs,
    credentials_path(home),
  )
  let catalogs : Array[@llm.ProviderModelCatalog] = []
  let issues : Array[ProviderIssue] = []

  for factory in factories {
    let provider_id = factory.provider_id()
    let credential_result : Result[@oauth.ProviderCredential?, Error] = Ok(
      store.read(provider_id),
    ) catch {
      error => Err(error)
    }
    let credential = match credential_result {
      Ok(value) => value
      Err(error) => {
        issues.push({ provider_id, detail: error.to_string(), })
        continue
      }
    }
    let provider_settings = settings.get(provider_id)
    let source = @llm.ProviderConfigSource::ProviderConfigSource(
      settings=provider_settings,
      provider_credential=credential,
      credential_store=Some(store),
      cached_models=cache.get(provider_id),
    )
    if refresh_factories.get(provider_id) is Some(refresh_factory) {
      refresh_jobs.push({ factory: refresh_factory, source, })
    }
    let built : Result[@llm.ProviderBuildResult, Error] = Ok(
      factory.build(source),
    ) catch {
      error => Err(error)
    }
    match built {
      Ok(@llm.ProviderBuildResult::Ready(catalog)) => catalogs.push(catalog)
      Ok(@llm.ProviderBuildResult::Unconfigured) => ()
      Err(error) => issues.push({ provider_id, detail: error.to_string(), })
    }
  }

  if catalogs.is_empty() {
    raise @posoco.CompositionError::ExtensionComposeFailed(
      manifest_id="cetas-memoh",
      detail="providers: no configured model provider; configure " +
        providers_path(home) +
        " and provider credentials under " +
        credentials_path(home),
    )
  }
  { catalogs, credential_store: store, issues, refresh_jobs, }
}
