///|
/// Keep the existing JS handle type name while sharing its implementation.
pub using @cetas_core {type CetasPeerDelegate}

///|
pub const PEER_DELEGATE_MAX_OUTPUT : Int32 = @cetas_core.PEER_DELEGATE_MAX_OUTPUT

///|
fn build_cetas_child_composer(
  parent_manager~ : ModelManagerFace,
  parent_mode~ : () -> @permission.PermissionMode,
  child_store~ : @cetas_core.CetasChildSessionStore? = None,
  approval~ : &@permission.ApprovalSource? = None,
  ui~ : &@posoco.UiPort? = None,
  question~ : @subagent.ParentQuestionChannel? = None,
  question_endpoint~ : &@askquestion.QuestionEndpoint? = None,
  extra_exts~ : Array[&@posoco.Extension] = [],
  ctx~ : @cetas_core.HostContext,
  host_group~ : @async.TaskGroup? = None,
  shell_wrapper~ : &@bash.ShellCommandWrapper? = None,
) -> @cetas_core.CetasChildComposer {
  @cetas_core.CetasChildComposer::new(
    model_fork=(slot, effort) => {
      parent_manager.manager_subagent_extension(
        spec_slot=slot,
        spec_effort=effort,
      )
    },
    parent_mode~,
    child_store~,
    approval~,
    ui~,
    question~,
    question_endpoint~,
    extra_exts~,
    context_fs=ctx.fs,
    cwd=ctx.cwd,
    home=ctx.home,
    default_tools=cetas_tool_names(),
    build_tools=(names, question) => {
      build_cetas_tools(ctx~, names, question~, host_group~, shell_wrapper~)
    },
    build_skills=requested => {
      build_cetas_skills(
        ctx~,
        manuals=@forme.Forme::Forme().builtin_manual_skills(),
        requested=Some(requested),
      )
    },
  )
}

///|
async fn build_cetas_subagents(
  parent_manager~ : ModelManagerFace,
  parent_mode~ : () -> @permission.PermissionMode,
  approval~ : &@permission.ApprovalSource? = None,
  ui~ : &@posoco.UiPort? = None,
  observers~ : Array[(@subagent_kit.SubagentEvent) -> Unit] = [],
  ctx~ : @cetas_core.HostContext,
  host_group~ : @async.TaskGroup? = None,
) -> @cetas_core.CetasSubagentSurface raise @posoco.CompositionError {
  let home = ctx.home
  let cwd = ctx.cwd
  let (config, settings_kinds) = @cetas_core.load_cetas_subagent_settings(
    ctx.fs,
    home~,
  )
  let loaded = @kind.KindCatalog::load(
    home~,
    cwd~,
    extra=@cetas_core.cetas_subagent_extra_kinds(settings_kinds),
  ) catch {
    error =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.subagent",
        detail="kind catalog load failed: " + error.to_string(),
      )
  }
  let catalog = @cetas_core.compose_cetas_subagent_catalog(
    loaded, canonical_cetas_tool_name,
  )
  let shell_wrapper = @cetas_core.resolve_cetas_shell_wrapper(ctx~)
  @cetas_core.compose_cetas_subagents(
    catalog~,
    config~,
    parent_selection=fn() {
      (
        parent_manager.manager_active_model_id(),
        parent_manager.manager_active_effort(),
      )
    },
    build_composer=fn(channel) {
      build_cetas_child_composer(
        parent_manager~,
        parent_mode~,
        approval~,
        ui~,
        question=Some(channel),
        ctx~,
        host_group~,
        shell_wrapper~,
      )
      as &@subagent.ChildComposer
    },
    observers~,
    // The JS host projects operation settlement and retains structured Busy,
    // so a background receipt may request one ordinary parent turn.
    auto_wakeup=true,
  )
}
