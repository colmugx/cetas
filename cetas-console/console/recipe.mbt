///|
using @cetas_core {shell_platform_is_windows, canonical_cetas_tool_name}

///|
/// Public console composition. Keys, packages, and shared assembly live in
/// `cetas-core`, so this surface cannot drift from the other hosts' inventory.
let compiled_recipe : Array[String] = @cetas_core.cetas_recipe_keys("native")

///|
let compiled_recipe_packages : Map[String, String] = @cetas_core.cetas_capability_packages(
  "native",
)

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
    ps1_exe=Some("powershell"),
    host_group~,
    shell_wrapper~,
  )
}

///|
async fn compose_skills_catalog(
  fs : &@workspace.WorkspaceFs,
  cwd : String,
  home : String,
  manuals~ : Array[@skills.SkillDescriptor],
) -> @skills.SkillCatalog noraise {
  @cetas_core.compose_skills_catalog(fs, cwd, home, manuals~)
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
  askquestion~ : @askquestion.AskQuestionTools? = None,
  names~ : Array[String] = compiled_recipe,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  @cetas_core.build_compiled_recipe_features(
    ctx~,
    names~,
    capability_packages=compiled_recipe_packages,
    host_group~,
    profile_activation_sink~,
    extra_deferred_owners~,
    extra_episodic=@extras.deferred_extensions(host_group),
    host_help_note~,
    askquestion~,
    include_default_askquestion=true,
    ps1_exe=Some("powershell"),
  )
}
