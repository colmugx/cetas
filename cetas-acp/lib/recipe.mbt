///|
/// Public acp composition. Keys, packages, and shared assembly live in
/// `cetas-core`, so this surface cannot drift from the other hosts' inventory.
let compiled_recipe : Array[String] = @cetas_core.cetas_recipe_keys("acp")

///|
let compiled_recipe_packages : Map[String, String] = @cetas_core.cetas_capability_packages(
  "acp",
)

///|
async fn build_compiled_recipe_features(
  ctx~ : @cetas_core.HostContext,
  host_group~ : @async.TaskGroup? = None,
  profile_activation_sink~ : &@profiles.ProfileActivationSink? = None,
  extra_deferred_owners~ : Array[String] = [],
  host_help_note~ : String? = None,
  host_version_note~ : String? = None,
  obsidian_vault~ : String? = None,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  let _ = obsidian_vault
  @cetas_core.build_compiled_recipe_features(
    ctx~,
    names=compiled_recipe,
    capability_packages=compiled_recipe_packages,
    host_group~,
    profile_activation_sink~,
    extra_deferred_owners~,
    host_help_note~,
    host_version_note~,
    include_default_askquestion=true,
  )
}
