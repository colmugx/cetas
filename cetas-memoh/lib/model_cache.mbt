///|
async fn read_memoh_model_cache(
  fs : &@workspace.WorkspaceFs,
  home : String,
) -> Map[String, Json] {
  match @workspace.read_file_result(fs, home + "/model_lists.json") {
    Missing => Map::from_array([])
    Failed(message) => fail(message)
    Content(text) =>
      match @json.parse(text) {
        Json::Object(entries) => entries
        _ => fail("expected an object keyed by provider id")
      }
  }
}

///|
fn catalog_model_records(catalog : @llm.ProviderModelCatalog) -> Json {
  let items : Array[Json] = []
  for slot in catalog.slots() {
    let efforts : Array[Json] = []
    for effort in slot.thinking_efforts {
      efforts.push(Json::string(effort))
    }
    let fields = Map::from_array([
      ("model_id", Json::string(slot.model_id)),
      ("thinking_efforts", Json::array(efforts)),
      (
        "default_effort",
        match slot.default_effort {
          Some(effort) => Json::string(effort)
          None => Json::null()
        },
      ),
      (
        "context_window",
        match slot.context_window {
          Some(value) => Json::number(value.to_double())
          None => Json::null()
        },
      ),
      ("image_in", Json::boolean(slot.capabilities.contains("image_in"))),
      (
        "use_responses_lite",
        Json::boolean(slot.capabilities.contains("use_responses_lite")),
      ),
    ])
    if slot.context_window is Some(_) {
      fields["context_window_source"] = Json::string(slot.context_window_source)
      fields["metadata_provider_id"] = Json::string(
        slot.metadata_provider_id.unwrap_or(slot.provider_id),
      )
    }
    items.push(Json::object(fields))
  }
  Json::array(items)
}

///|
async fn write_memoh_model_cache(
  fs : &@workspace.WorkspaceFs,
  home : String,
  catalog : @llm.ProviderModelCatalog,
) -> Unit {
  let entries = read_memoh_model_cache(fs, home) catch {
    error => {
      memoh_warn(
        "cetas-memoh: rebuilding model_lists.json: " + error.to_string() + "\n",
      )
      Map::from_array([])
    }
  }
  entries[catalog.provider_id] = catalog_model_records(catalog)
  fs.mkdir(home, recursive=true)
  fs.write_file_atomic(
    home + "/model_lists.json",
    Json::object(entries).stringify(indent=2) + "\n",
  )
}

///|
async fn refresh_memoh_catalog(
  fs : &@workspace.WorkspaceFs,
  home : String,
  factory : &@llm.RefreshableProviderFactory,
  source : @llm.ProviderConfigSource,
) -> @llm.ProviderModelCatalog? noraise {
  let id = factory.provider_id()
  let built = factory.refresh(source) catch {
    error => {
      if @async.is_being_cancelled() {
        return None
      }
      memoh_warn(
        "cetas-memoh: model list refresh failed for " +
        id +
        ": " +
        error.to_string() +
        "\n",
      )
      return None
    }
  }
  match built {
    @llm.ProviderBuildResult::Unconfigured => None
    @llm.ProviderBuildResult::Ready(catalog) => {
      write_memoh_model_cache(fs, home, catalog) catch {
        error => {
          if @async.is_being_cancelled() {
            return None
          }
          memoh_warn(
            "cetas-memoh: model cache write failed for " +
            id +
            ": " +
            error.to_string() +
            "\n",
          )
        }
      }
      Some(catalog)
    }
  }
}

///|
async fn warm_memoh_model_cache(
  fs : &@workspace.WorkspaceFs,
  home : String,
  factories : Array[&@llm.RefreshableProviderFactory],
  provider_id : String,
  source : @llm.ProviderConfigSource,
) -> Unit noraise {
  for factory in factories {
    if factory.provider_id() == provider_id {
      ignore(refresh_memoh_catalog(fs, home, factory, source))
      return
    }
  }
}
