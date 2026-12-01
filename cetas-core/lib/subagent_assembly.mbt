///|
/// Shared child composition. Hosts fork their model selection and reconstruct
/// tools and skills; Cetas supplies a fresh agent, workspace permission policy,
/// session/observer ports, and optional project context and question routing.
pub struct CetasChildComposer {
  priv model_fork : (String, String?) -> &@posoco.Extension raise @subagent.ComposerError
  priv parent_mode : () -> @permission.PermissionMode
  priv child_store : CetasChildSessionStore
  priv approval : &@permission.ApprovalSource?
  priv ui : &@posoco.UiPort?
  priv question : @subagent.ParentQuestionChannel?
  priv question_endpoint : &@askquestion.QuestionEndpoint?
  priv extra_exts : Array[&@posoco.Extension]
  priv context_fs : &@workspace.WorkspaceFs
  priv cwd : String
  priv home : String
  priv default_tools : Array[String]
  priv build_tools : (Array[String], &@askquestion.QuestionEndpoint?) -> Array[
    &@posoco.Extension,
  ] raise @posoco.CompositionError
  priv build_skills : async (Array[String]) -> &@posoco.Extension? raise @posoco.CompositionError
}

///|
/// `model_fork` must build a fresh selection, not change the parent's router.
/// `build_tools` assembles only reconstructable tools (no delegation tools).
/// An explicit `question_endpoint` takes precedence over the parent channel.
pub fn CetasChildComposer::new(
  model_fork~ : (String, String?) -> &@posoco.Extension raise @subagent.ComposerError,
  parent_mode~ : () -> @permission.PermissionMode,
  child_store~ : CetasChildSessionStore? = None,
  approval~ : &@permission.ApprovalSource? = None,
  ui~ : &@posoco.UiPort? = None,
  question~ : @subagent.ParentQuestionChannel? = None,
  question_endpoint~ : &@askquestion.QuestionEndpoint? = None,
  extra_exts~ : Array[&@posoco.Extension] = [],
  context_fs~ : &@workspace.WorkspaceFs,
  cwd~ : String,
  home~ : String,
  default_tools~ : Array[String],
  build_tools~ : (Array[String], &@askquestion.QuestionEndpoint?) -> Array[
    &@posoco.Extension,
  ] raise @posoco.CompositionError,
  build_skills~ : async (Array[String]) -> &@posoco.Extension? raise @posoco.CompositionError,
) -> CetasChildComposer {
  {
    model_fork,
    parent_mode,
    child_store: match child_store {
      Some(store) => store
      None => CetasChildSessionStore::new()
    },
    approval,
    ui,
    question,
    question_endpoint,
    extra_exts,
    context_fs,
    cwd,
    home,
    default_tools,
    build_tools,
    build_skills,
  }
}

///|
/// Resolve posture at spawn time so parent permission changes apply to new
/// children without overriding a kind's explicit read-only restriction.
pub fn CetasChildComposer::resolve_child_mode(
  self : CetasChildComposer,
  kind_mode : @permission.PermissionMode,
) -> @permission.PermissionMode {
  effective_child_mode((self.parent_mode)(), kind_mode)
}

///|
pub impl @subagent.ChildComposer for CetasChildComposer with fn compose(
  self : CetasChildComposer,
  spec : @subagent.ChildSpec,
) -> @posoco.Agent raise @subagent.ComposerError {
  let child_model = (self.model_fork)(spec.slot, spec.effort)
  let permission = @permission.PermissionPolicy(
    self.resolve_child_mode(spec.mode),
    approval=self.approval,
    workspace=Some(@devkit.WorkspaceAnchor::WorkspaceAnchor(self.cwd)),
  )
  let exts : Array[&@posoco.Extension] = [
    child_model,
    permission as &@posoco.Extension,
    child_io_extension(
      id="cetas_child_io",
      store=self.child_store as &@posoco.SessionPort,
      observers=spec.observers,
    ),
  ]
  if spec.context_files {
    exts.push(
      child_context_extension(self.context_fs, home=self.home, cwd=self.cwd) catch {
        error =>
          raise @subagent.ComposerError::Failed(
            "child context composition failed: " + error.to_string(),
          )
      },
    )
  }
  if spec.skills is Some(requested) {
    let skills = (self.build_skills)(requested) catch {
      error =>
        raise @subagent.ComposerError::Failed(
          "child skills composition failed: " + error.to_string(),
        )
    }
    if skills is Some(skills) {
      exts.push(skills)
    }
  }
  let tool_names = spec.tools.unwrap_or(self.default_tools)
  let question : &@askquestion.QuestionEndpoint? = match
    self.question_endpoint {
    Some(endpoint) => Some(endpoint)
    None =>
      match self.question {
        Some(channel) if tool_names.contains("ask_question") =>
          Some(
            CetasParentQuestionEndpoint::new(
              channel~,
              child_session=spec.session_id,
            )
            as &@askquestion.QuestionEndpoint,
          )
        _ => None
      }
  }
  let tools = (self.build_tools)(tool_names, question) catch {
    error =>
      raise @subagent.ComposerError::Failed(
        "child tool composition failed: " + error.to_string(),
      )
  }
  for ext in tools {
    exts.push(ext)
  }
  for ext in self.extra_exts {
    exts.push(ext)
  }
  if self.ui is Some(ui) {
    exts.push(
      UiPortExtension::UiPortExtension(id="cetas_child_ui", ui~)
      as &@posoco.Extension,
    )
  }
  @posoco.Agent(
    exts~,
    config=default_agent_config(system_prompt=Some(spec.system_prompt)),
    events=@posoco.EventSystem(),
  ) catch {
    error =>
      raise @subagent.ComposerError::Failed(
        "child agent composition failed: " + error.to_string(),
      )
  }
}

///|
/// The model-facing extension and bounded peer runner share one composer.
pub struct CetasSubagentSurface {
  extension : &@posoco.Extension
  delegate : CetasPeerDelegate
}

///|
/// Compose both faces over a single question broker. Only hosts with a wakeup
/// turn driver should opt in to `auto_wakeup`.
pub fn compose_cetas_subagents(
  catalog~ : @kind.KindCatalog,
  config~ : @subagent_kit.SubagentConfig,
  parent_selection~ : () -> (String, String?),
  build_composer~ : (@subagent.ParentQuestionChannel) -> &@subagent.ChildComposer,
  observers~ : Array[(@subagent_kit.SubagentEvent) -> Unit] = [],
  auto_wakeup~ : Bool = false,
) -> CetasSubagentSurface {
  let broker = @subagent.QuestionBroker::QuestionBroker(
    answer_timeout_ms=config.limits.answer_timeout_ms,
  )
  let composer = build_composer(broker.channel())
  let (parent_slot, parent_effort) = parent_selection()
  let tools = @subagent.SubagentTools::SubagentTools(
    catalog~,
    config~,
    composer~,
    parent_slot~,
    parent_effort~,
    parent_selection=Some(parent_selection),
    observers~,
    auto_wakeup~,
    question=Some(broker),
  )
  {
    extension: tools as &@posoco.Extension,
    delegate: { composer, slot: parent_slot, counter: 0, },
  }
}
