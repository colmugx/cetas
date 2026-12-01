///|
/// Extract the `subagent` section from settings.json text into the config
/// (default_model/default_effort/limits) plus the settings-carried kinds.
/// Absent section → defaults and no extra kinds. A present-but-invalid
/// section is a hard error, matching the provider-settings precedent:
/// user-authored config must fail loudly instead of silently switching
/// subagents back to inheritance.
pub fn subagent_settings_from_json(
  text : String,
) -> (@subagent_kit.SubagentConfig, Array[@kind.KindSpec]) raise @posoco.CompositionError {
  let json = parse_settings_json(text, manifest_id="cetas.subagent")
  let section : Json? = match json {
    Json::Object(fields) => fields.get("subagent")
    _ =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.subagent",
        detail=".cetas/settings.json must be an object",
      )
  }
  guard section is Some(section) else {
    return (@subagent_kit.SubagentConfig::defaults(), [])
  }
  let config = @subagent_kit.parse_subagent_config(section.stringify()) catch {
    @subagent_kit.SubagentConfigError::Invalid(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.subagent",
        detail="settings.subagent: \{message}",
      )
    @subagent_kit.SubagentConfigError::Malformed(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.subagent",
        detail="settings.subagent: \{message}",
      )
  }
  let kinds : Array[@kind.KindSpec] = match section {
    Json::Object(fields) =>
      match fields.get("kinds") {
        None => []
        Some(Json::Array(items)) => {
          let out : Array[@kind.KindSpec] = []
          for item in items {
            let spec : @kind.KindSpec = @kind.kind_spec_from_json(item) catch {
              @kind.KindError::InvalidKindFile(reason) =>
                raise @posoco.CompositionError::ManifestSchemaError(
                  manifest_id="cetas.subagent",
                  detail="settings.subagent.kinds: \{reason}",
                )
              @kind.KindError::DuplicateKind(_) =>
                raise @posoco.CompositionError::ManifestSchemaError(
                  manifest_id="cetas.subagent",
                  detail="settings.subagent.kinds: duplicate kind name",
                )
            }
            out.push(spec)
          }
          out
        }
        Some(Json::Null) => []
        Some(_) =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas.subagent",
            detail="settings.subagent.kinds must be an array",
          )
      }
    _ => []
  }
  (config, kinds)
}

///|
/// Load the subagent settings from the user's settings.json. Read failures
/// are hard errors for the same reason as the provider settings.
pub async fn load_cetas_subagent_settings(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
) -> (@subagent_kit.SubagentConfig, Array[@kind.KindSpec]) raise @posoco.CompositionError {
  let text = match @workspace.read_file_result(fs, settings_path(home)) {
    Missing => return (@subagent_kit.SubagentConfig::defaults(), [])
    Failed(message) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.subagent",
        detail=".cetas/settings.json read failed: \{message}",
      )
    Content(text) => text
  }
  subagent_settings_from_json(text)
}

///|
/// Presets precede settings-carried kinds so a same-named user kind wins.
/// Pass these as `extra` to the host's catalog loader; on-disk overlays take
/// precedence over both. A broken embedded preset must not disable delegation.
pub fn cetas_subagent_extra_kinds(
  settings_kinds : Array[@kind.KindSpec],
) -> Array[@kind.KindSpec] {
  match @pstack.Pstack::embedded_kinds() {
    Ok(presets) => {
      presets.append(settings_kinds)
      presets
    }
    Err(_) => settings_kinds.copy()
  }
}

///|
/// Match host tool identifiers before the subagent tool intersects whitelists.
/// Catalogs rebuilt with `with_entries` have no loader diagnostics: read them
/// from the input catalog before normalizing it.
pub fn compose_cetas_subagent_catalog(
  catalog : @kind.KindCatalog,
  canonical_name : (String) -> String,
) -> @kind.KindCatalog {
  let entries : Array[@kind.KindSpec] = []
  let mut changed = false
  for name in catalog.names() {
    if catalog.get(name) is Some(spec) {
      let tools = spec.tools.map(fn(list) {
        let canonical : Array[String] = []
        for tool in list {
          let name = canonical_name(tool)
          if !canonical.contains(name) {
            canonical.push(name)
          }
        }
        canonical
      })
      changed = changed || tools != spec.tools
      entries.push({ ..spec, tools, })
    }
  }
  if !changed {
    return catalog
  }
  // Entries came from a catalog, so their names are already unique.
  @kind.KindCatalog::with_entries(entries) catch {
    _ => catalog
  }
}
