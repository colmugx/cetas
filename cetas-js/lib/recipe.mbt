///|
/// Public js composition. Keys, packages, and shared assembly live in
/// `cetas-core`, so this surface cannot drift from the other hosts' inventory.
let compiled_recipe : Array[String] = @cetas_core.cetas_recipe_keys("js")

///|
let compiled_recipe_packages : Map[String, String] = @cetas_core.cetas_capability_packages(
  "js",
)

///|
fn shell_platform_is_windows() -> Bool {
  @cetas_core.shell_platform_is_windows()
}

///|
fn canonical_cetas_tool_name(name : String) -> String {
  @cetas_core.canonical_cetas_tool_name(name)
}

///|
fn cetas_tool_names() -> Array[String] {
  @cetas_core.cetas_tool_names()
}

///|
fn build_cetas_tools(
  ctx~ : @cetas_core.HostContext,
  names : Array[String],
  question~ : &@askquestion.QuestionEndpoint? = None,
  host_group~ : @async.TaskGroup? = None,
  shell_wrapper~ : &@bash.ShellCommandWrapper? = None,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  @cetas_core.build_cetas_tools(
    ctx~,
    names,
    question~,
    askquestion_async_timeout=true,
    host_group~,
    shell_wrapper~,
  )
}

///|
fn cetas_skills_config() -> @skills.SkillsConfig {
  @cetas_core.cetas_skills_config()
}

///|
async fn build_cetas_skills(
  ctx~ : @cetas_core.HostContext,
  manuals~ : Array[@skills.SkillDescriptor],
  requested~ : Array[String]? = None,
) -> &@posoco.Extension? raise @posoco.CompositionError {
  @cetas_core.build_cetas_skills(ctx~, manuals~, requested~)
}

///|
async fn build_compiled_recipe_features(
  ctx~ : @cetas_core.HostContext,
  host_group~ : @async.TaskGroup? = None,
  profile_activation_sink~ : &@profiles.ProfileActivationSink? = None,
  extra_deferred_owners~ : Array[String] = [],
  host_help_note~ : String? = None,
  host_version_note~ : String? = None,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  @cetas_core.build_compiled_recipe_features(
    ctx~,
    names=compiled_recipe,
    capability_packages=compiled_recipe_packages,
    host_group~,
    profile_activation_sink~,
    extra_deferred_owners~,
    extra_episodic=@extras.deferred_extensions(host_group),
    host_help_note~,
    host_version_note~,
    include_default_askquestion=false,
  )
}
