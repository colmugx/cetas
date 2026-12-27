///|
/// Shared Cetas recipe, tool, and skills assembly used across console, JS, ACP,
/// and run hosts.

///|
#cfg(target="js")
extern "js" fn js_process_platform_is_windows() -> Bool =
  #| () => typeof process !== "undefined" && process.platform === "win32"

///|
#cfg(target="js")
pub fn shell_platform_is_windows() -> Bool {
  js_process_platform_is_windows()
}

///|
#cfg(all(not(target="js"), platform="windows"))
pub fn shell_platform_is_windows() -> Bool {
  true
}

///|
#cfg(all(not(target="js"), not(platform="windows")))
pub fn shell_platform_is_windows() -> Bool {
  false
}

///|
pub fn canonical_cetas_tool_name(name : String) -> String {
  if shell_platform_is_windows() && name == "bash" {
    "ps1"
  } else {
    name
  }
}

///|
pub fn cetas_tool_names() -> Array[String] {
  let names : Array[String] = []
  for capability in cetas_reconstructable_capabilities() {
    names.push(
      if capability == "shell" {
        if shell_platform_is_windows() {
          "ps1"
        } else {
          "bash"
        }
      } else {
        capability
      },
    )
  }
  names
}

///|
/// Resolve a `fuwabox-helper` binary sitting next to the current executable
/// (`argv[0]`) so native hosts (`cetas-go`, `cetas-acp`) discover a co-installed
/// helper directly in `cetas-core` without Go-layer or shell bootstrap code.
async fn resolve_sibling_fuwabox_helper(
  fs : &@workspace.WorkspaceFs,
  args : Array[String],
) -> String? noraise {
  if args.is_empty() {
    return None
  }
  let argv0 = args[0].trim().to_owned()
  match argv0.rev_find("/") {
    Some(idx) => {
      let candidate = if idx == 0 {
        "/fuwabox-helper"
      } else {
        argv0[:idx].to_owned() + "/fuwabox-helper"
      }
      let exists = fs.exists(candidate) catch { _ => false }
      if exists {
        Some(candidate)
      } else {
        None
      }
    }
    None => None
  }
}

///|
async fn resolve_cetas_shell_wrapper_for_platform(
  ctx~ : HostContext,
  mode~ : @fuwabox_kit.FuwaboxSandboxMode? = None,
  helper_exe~ : String? = None,
  is_windows~ : Bool,
) -> &@bash.ShellCommandWrapper? noraise {
  let resolved_mode = match mode {
    Some(m) => m
    None =>
      match @env.get_env_vars().get("CETAS_SANDBOX") {
        Some(raw) if !raw.trim().is_empty() =>
          @fuwabox_kit.parse_sandbox_mode(Some(raw))
        _ =>
          if read_experimental_sandbox_enabled(ctx.fs, ctx.home) {
            @fuwabox_kit.Auto
          } else {
            @fuwabox_kit.Disabled
          }
      }
  }
  if resolved_mode == @fuwabox_kit.Disabled {
    return None
  }
  // Windows uses PowerShell (`ps1`) and will integrate Fuwapod rather than
  // local Fuwabox; skip Fuwabox in Auto mode and fail closed if Required.
  if is_windows {
    return match resolved_mode {
      @fuwabox_kit.Required =>
        Some(
          @fuwabox_kit.FailClosedCommandWrapper::new(
            "fuwabox is not supported on Windows; use fuwapod instead",
          )
          as &@bash.ShellCommandWrapper,
        )
      @fuwabox_kit.Auto | @fuwabox_kit.Disabled => None
    }
  }
  let explicit_helper : String? = match helper_exe {
    Some(p) if !p.trim().is_empty() => Some(p.trim().to_owned())
    _ =>
      match @env.get_env_vars().get("FUWABOX_HELPER") {
        Some(p) if !p.trim().is_empty() => Some(p.trim().to_owned())
        _ => None
      }
  }
  let workspace = match @workspace.WorkspacePolicy::checked(root=ctx.cwd) {
    Ok(ws) => ws
    Err(err) =>
      return match resolved_mode {
        @fuwabox_kit.Required =>
          Some(
            @fuwabox_kit.FailClosedCommandWrapper::new(err)
            as &@bash.ShellCommandWrapper,
          )
        @fuwabox_kit.Auto | @fuwabox_kit.Disabled => None
      }
  }
  // On macOS and Linux, compile Fuwabox policies directly in-process via
  // `colmugx/fuwabox` (linked into `cetas-core` / `libcetas_moon.a`) unless an
  // explicit `helper_exe` or `FUWABOX_HELPER` override was provided.
  if explicit_helper is None {
    if has_inprocess_macos_seatbelt(ctx.fs) {
      return Some(
        InProcessMacosFuwaboxWrapper::new(workspace~)
        as &@bash.ShellCommandWrapper,
      )
    }
    match try_inprocess_linux_fuwabox(ctx, workspace) {
      Some(w) => return Some(w)
      None => ()
    }
  }
  let effective_helper : String? = match explicit_helper {
    Some(p) => Some(p)
    None => resolve_sibling_fuwabox_helper(ctx.fs, @env.args())
  }
  @fuwabox_kit.resolve_fuwabox_wrapper(
    workspace~,
    mode=resolved_mode,
    helper_exe=effective_helper,
    env=[("PATH", default_cetas_sandbox_path_env)],
  ) catch {
    err =>
      match resolved_mode {
        @fuwabox_kit.Required =>
          Some(
            @fuwabox_kit.FailClosedCommandWrapper::new(err.to_string())
            as &@bash.ShellCommandWrapper,
          )
        @fuwabox_kit.Auto | @fuwabox_kit.Disabled => None
      }
  }
}

///|
/// Resolve a fail-closed Fuwabox command wrapper for Cetas `bash` execution.
/// Controlled by `mode` (or `CETAS_SANDBOX` env var: `auto` | `required` | `off`)
/// and `helper_exe` (or `FUWABOX_HELPER` env var, sibling binary, or `PATH`).
pub async fn resolve_cetas_shell_wrapper(
  ctx~ : HostContext,
  mode~ : @fuwabox_kit.FuwaboxSandboxMode? = None,
  helper_exe~ : String? = None,
) -> &@bash.ShellCommandWrapper? noraise {
  resolve_cetas_shell_wrapper_for_platform(
    ctx~,
    mode~,
    helper_exe~,
    is_windows=shell_platform_is_windows(),
  )
}

///|
pub fn build_cetas_tools(
  ctx~ : HostContext,
  names : Array[String],
  question~ : &@askquestion.QuestionEndpoint? = None,
  askquestion_async_timeout~ : Bool = true,
  ps1_exe~ : String? = None,
  host_group~ : @async.TaskGroup? = None,
  shell_wrapper~ : &@bash.ShellCommandWrapper? = None,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  let anchor = @devkit.WorkspaceAnchor::WorkspaceAnchor(ctx.cwd)
  let freshness = @devkit.FreshnessGuard::FreshnessGuard()
  let exts : Array[&@posoco.Extension] = []
  let seen : Set[String] = Set([])
  for requested in names {
    let name = canonical_cetas_tool_name(requested)
    if seen.contains(name) {
      continue
    }
    seen.insert(name)
    match name {
      "read" =>
        exts.push(
          @read.ReadTools(freshness~, anchor=Some(anchor), fs=Some(ctx.fs))
          as &@posoco.Extension,
        )
      "write" =>
        exts.push(
          @write.WriteTools(freshness~, anchor=Some(anchor))
          as &@posoco.Extension,
        )
      "edit" =>
        exts.push(
          @edit.EditTools(freshness~, anchor=Some(anchor)) as &@posoco.Extension,
        )
      "glob" =>
        exts.push(@glob.GlobTools(anchor=Some(anchor)) as &@posoco.Extension)
      "grep" =>
        exts.push(@grep.GrepTools(anchor=Some(anchor)) as &@posoco.Extension)
      "astgrep" =>
        exts.push(
          @astgrep.AstGrepTools(anchor=Some(anchor)) as &@posoco.Extension,
        )
      "bash" => {
        let shell = @bash.ShellTools(anchor=Some(anchor), wrapper=shell_wrapper)
        match host_group {
          Some(group) => shell.attach(group)
          None => ()
        }
        exts.push(shell as &@posoco.Extension)
      }
      "ps1" =>
        if shell_platform_is_windows() {
          let tool = match ps1_exe {
            Some(exe) => @ps1.PowerShellTools(exe~, anchor=Some(anchor))
            None => @ps1.PowerShellTools(anchor=Some(anchor))
          }
          exts.push(tool as &@posoco.Extension)
        } else {
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas.tools",
            detail="tool 'ps1' is unavailable in the Unix Cetas build",
          )
        }
      "webfetch" => exts.push(@webfetch.WebFetchTools() as &@posoco.Extension)
      "ask_question" =>
        match question {
          Some(endpoint) =>
            exts.push(
              @askquestion.AskQuestionTools::for_parent(endpoint~)
              as &@posoco.Extension,
            )
          None =>
            if askquestion_async_timeout {
              exts.push(
                @askquestion.AskQuestionTools::with_async_timeout(
                  async_timeout_ms=0L,
                )
                as &@posoco.Extension,
              )
            } else {
              exts.push(@askquestion.AskQuestionTools() as &@posoco.Extension)
            }
        }
      _ =>
        raise @posoco.CompositionError::ManifestSchemaError(
          manifest_id="cetas.tools",
          detail="tool '" +
            requested +
            "' is not in the canonical Cetas tool registry",
        )
    }
  }
  exts
}

///|
pub fn cetas_skills_config() -> @skills.SkillsConfig {
  {
    ..@skills.SkillsConfig::default(),
    max_instruction_chars: cetas_skills_max_instruction_chars(),
  }
}

///|
/// The composed skills catalog for one cwd: the disk-discovered skills merged
/// with the extension-provided builtins (the caller's manuals plus PStack's
/// embedded descriptor). Single merge point for every skills consumer — the
/// recipe's skills extension and the workspace catalog mirror — so the
/// builtin list cannot drift between them.
pub async fn compose_skills_catalog(
  fs : &@workspace.WorkspaceFs,
  cwd : String,
  home : String,
  manuals~ : Array[@skills.SkillDescriptor],
) -> @skills.SkillCatalog noraise {
  let discovered = match
    @skills.Skills::discover(fs, cwd~, home~, config=cetas_skills_config()) {
    Some(skills) => skills.catalog()
    None => @skills.SkillCatalog::empty()
  }
  let builtins = manuals.copy()
  for descriptor in @pstack.Pstack::embedded_descriptors() {
    builtins.push(descriptor)
  }
  @skills.merge_builtin_skills(discovered, builtins)
}

///|
pub async fn build_cetas_skills(
  ctx~ : HostContext,
  manuals~ : Array[@skills.SkillDescriptor],
  requested~ : Array[String]? = None,
) -> &@posoco.Extension? raise @posoco.CompositionError {
  let full = compose_skills_catalog(ctx.fs, ctx.cwd, ctx.home, manuals~)
  let catalog = match requested {
    None => full
    Some(names) if names.is_empty() => full
    Some(names) => {
      let selected : Array[@skills.SkillDescriptor] = []
      for name in names {
        match full.find(name) {
          Some(skill) => selected.push(skill)
          None =>
            raise @posoco.CompositionError::ManifestSchemaError(
              manifest_id="cetas.skills",
              detail="unknown skill '" +
                name +
                "' (available: " +
                full.names().join(", ") +
                ")",
            )
        }
      }
      @skills.SkillCatalog::{ skills: selected, diagnostics: [], }
    }
  }
  match
    @skills.Skills::from_catalog(ctx.fs, catalog~, config=cetas_skills_config()) {
    Ok(skills) =>
      if catalog.find("poteto-mode") is Some(_) {
        match @pstack.Pstack::from_skills(skills) {
          Some(pstack) => Some(pstack as &@posoco.Extension)
          None => Some(skills as &@posoco.Extension)
        }
      } else {
        Some(skills as &@posoco.Extension)
      }
    Err(reason) =>
      raise @posoco.CompositionError::ManifestSchemaError(
        manifest_id="cetas.skills",
        detail="skills composition failed: " + reason,
      )
  }
}

///|
pub async fn build_compiled_recipe_features(
  ctx~ : HostContext,
  names~ : Array[String],
  capability_packages~ : Map[String, String],
  host_group~ : @async.TaskGroup? = None,
  profile_activation_sink~ : &@profiles.ProfileActivationSink? = None,
  extra_deferred_owners~ : Array[String] = [],
  extra_episodic~ : Array[&@posoco.Extension] = [],
  host_help_note~ : String? = None,
  host_version_note~ : String? = None,
  askquestion~ : @askquestion.AskQuestionTools? = None,
  include_default_askquestion~ : Bool = true,
  ps1_exe~ : String? = None,
  shell_wrapper~ : &@bash.ShellCommandWrapper? = None,
) -> Array[&@posoco.Extension] raise @posoco.CompositionError {
  let exts : Array[&@posoco.Extension] = []
  let episodic : Array[&@posoco.Extension] = []
  let anchor = @devkit.WorkspaceAnchor::WorkspaceAnchor(ctx.cwd)
  let freshness = @devkit.FreshnessGuard::FreshnessGuard()
  let forme = @forme.Forme::Forme(
    host_note=host_help_note,
    version_note=host_version_note,
  )

  for key in names {
    match key {
      "forme" => exts.push(forme as &@posoco.Extension)
      "read" =>
        exts.push(
          @read.ReadTools(freshness~, anchor=Some(anchor), fs=Some(ctx.fs))
          as &@posoco.Extension,
        )
      "write" =>
        exts.push(
          @write.WriteTools(freshness~, anchor=Some(anchor))
          as &@posoco.Extension,
        )
      "edit" =>
        exts.push(
          @edit.EditTools(freshness~, anchor=Some(anchor)) as &@posoco.Extension,
        )
      "glob" =>
        exts.push(@glob.GlobTools(anchor=Some(anchor)) as &@posoco.Extension)
      "grep" =>
        exts.push(@grep.GrepTools(anchor=Some(anchor)) as &@posoco.Extension)
      "astgrep" =>
        exts.push(
          @astgrep.AstGrepTools(anchor=Some(anchor)) as &@posoco.Extension,
        )
      "webfetch" =>
        episodic.push(@webfetch.WebFetchTools() as &@posoco.Extension)
      "shell" => {
        let resolved_wrapper = match shell_wrapper {
          Some(w) => Some(w)
          None => resolve_cetas_shell_wrapper(ctx~)
        }
        for
          shell in build_cetas_tools(
            ctx~,
            ["bash"],
            ps1_exe~,
            host_group~,
            shell_wrapper=resolved_wrapper,
          ) {
          exts.push(shell)
        }
      }
      "skills" => {
        let skills = build_cetas_skills(
          ctx~,
          manuals=forme.builtin_manual_skills(),
        )
        match skills {
          Some(skills) => exts.push(skills)
          None => ()
        }
      }
      "askquestion" =>
        match askquestion {
          Some(tools) => exts.push(tools as &@posoco.Extension)
          None =>
            if include_default_askquestion {
              exts.push(@askquestion.AskQuestionTools() as &@posoco.Extension)
            }
        }
      "handoff" =>
        exts.push(
          @handoff.Handoff(
            cwd=ctx.cwd,
            store=@handoff.DefaultHandoffStore() as &@handoff.HandoffStore,
            probe=@handoff.HandoffWorkspaceState(ctx.cwd)
              as &@handoff.HandoffWorkspaceProbe,
            work_sources=[],
          )
          as &@posoco.Extension,
        )
      "lazytools" => ()
      _ =>
        raise @posoco.CompositionError::ManifestSchemaError(
          manifest_id="cetas.recipe",
          detail="compiled recipe key has no constructor: " + key,
        )
    }
  }

  for ext in extra_episodic {
    episodic.push(ext)
  }

  let manifests = load_cetas_profiles(ctx.fs, home=ctx.home, cwd=ctx.cwd) catch {
    _ => []
  }
  if capability_packages.get("lazytools") is Some(_) {
    match
      @profiles.compose_profiles(
        resident=exts,
        deferred=episodic,
        manifests~,
        activation_sink=profile_activation_sink,
        extra_deferred_owners~,
        deferred_hints=deferred_tool_hints(),
        store=Some(CetasProfileStore(ctx.fs, home=ctx.home, cwd=ctx.cwd)),
      ) {
      Ok(composition) => return composition.exts
      Err(message) =>
        raise @posoco.CompositionError::ManifestSchemaError(
          manifest_id="cetas.profiles",
          detail=message,
        )
    }
  } else if !manifests.is_empty() {
    raise @posoco.CompositionError::ManifestSchemaError(
      manifest_id="cetas.recipe",
      detail="profile composition requires lazytools",
    )
  }

  match capability_packages.get("lazytools") {
    Some(_) => {
      let gateway = match
        @profiles.deferred_gateway(
          deferred=episodic,
          extra_owners=extra_deferred_owners,
          hints=deferred_tool_hints(),
        ) {
        Ok(gateway) => gateway
        Err(message) =>
          raise @posoco.CompositionError::ManifestSchemaError(
            manifest_id="cetas.recipe",
            detail=message,
          )
      }
      for ext in episodic {
        exts.push(ext)
      }
      exts.push(gateway as &@posoco.Extension)
    }
    None =>
      if !episodic.is_empty() {
        raise @posoco.CompositionError::ManifestSchemaError(
          manifest_id="cetas.recipe",
          detail="recipe has episodic extensions but no lazytools entry",
        )
      }
  }
  exts
}
