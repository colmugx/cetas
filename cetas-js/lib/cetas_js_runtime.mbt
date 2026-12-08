///|
/// Stateful-runtime variant used by the TypeScript application. All provider
/// catalog construction for one application instance shares this runtime's
/// private repository; no host config or renderer stores provider internals.
#export_name("cetas_js_runtime_create_agent")
pub fn cetas_js_runtime_create_agent(
  runtime : CetasJsRuntime,
  observer_callback : JsCallback,
  render_callback : JsUiRenderCallback,
  request_callback : JsUiRequestCallback,
  cancel_check : JsCancelCheck,
) -> @js_async.Promise[CetasJsAgent] {
  @js_async.Promise::from_async() <| () => {
    let ready : @aqueue.Queue[Result[CetasJsAgent, Error]] = Queue(
      kind=Unbounded,
    )
    let close : @aqueue.Queue[Unit] = Queue(kind=Unbounded)
    let done : @aqueue.Queue[Unit] = Queue(kind=Unbounded)
    // The owner coroutine holds ONE run_scoped open for the handle's serving
    // lifetime (see run_agent_group_session); its promise is intentionally
    // unobserved — failures reach the JS host through `ready` as the create
    // rejection.
    ignore(
      @js_async.Promise::from_async() <| () => {
        defer done.close()
        run_agent_group_session(
          ready~,
          close~,
          compose=async fn(group, lifetime) {
            let cred_store = credential_store(runtime)
            let auth_interaction = JsAuthInteraction(
              observer_callback, request_callback, cancel_check,
            )
            let observer = JsCallbackObserver(observer_callback)
            // Session-private posoco event system: every cross-extension
            // protocol payload (status ops, tool exemptions, model/selection
            // facts) travels here, and the composed agent takes ownership of
            // it at the end of the assembly. Created before any reporting or
            // subscribing extension so no report is dropped (fire-and-forget).
            let events = @posoco.EventSystem()
            // Provider model ports and other below-composition publishers
            // reach this session's system by process identity.
            @devkit.events_system_register(events)
            // Codex quota reaches the router by host injection, not registry
            // registration (push-shaped publisher; see build_provider_router).
            // One binding holds the tracker so the & borrow stays alive for the call.
            let codex_quota_source = @openai.codex_shared_quota_tracker()
            let codex_quota_borrowed : &@devkit.QuotaSource = codex_quota_source
            let magpie_host = read_magpie_host_settings(
              @workspace.JsWorkspaceFs(),
              home=runtime.config.home,
              cred_store~,
              warn=fn(message) {
                active_model_warning(
                  observer, "magpie_settings_warning", message,
                )
              },
            )
            let model : ModelManagerFace = match magpie_host {
              Some(settings) => {
                let binding = bind_magpie_manager(settings)
                Magpie(binding)
              }
              None => {
                let router = build_provider_router(
                  runtime,
                  cred_store,
                  auth_interaction,
                  observer,
                  // The router publishes model/selection status below the
                  // composition layer, so it takes an owner-bound capability.
                  events=@cetas_core.mint_events_publisher(
                    events,
                    owner="posoco_ext_llm",
                  ),
                  extra_quota_sources=Map::from_array([
                    ("openai", codex_quota_borrowed),
                  ]),
                  background=Some(group),
                )
                Providers(router)
              }
            }
            let store = @fs_session.JsonlSessionStore(
              runtime.config.sessions_dir,
              selection_control=Some(model.manager_control()),
              // Record the project directory in every persisted session:
              // `/sessions` → All needs it to label and re-open sessions from
              // other buckets, whose names only carry a one-way hash.
              cwd=Some(@fs_session.normalize_cwd(runtime.config.cwd)),
            )
            let ui = JsUiPort(render_callback, request_callback)
            // Load AGENTS.md / CLAUDE.md context files from home + cwd ancestor
            // chain through the shared workspace fs boundary. Failures are swallowed
            // (empty bundle); context is best-effort.
            let context_fs = @workspace.JsWorkspaceFs()
            // Warn once if a legacy project-local `.cetas` (pre-HOME-relocation,
            // potentially holding live credentials) is still present. Best-effort and
            // non-fatal; never copies or deletes anything.
            warn_legacy_project_cetas(
              context_fs,
              runtime.config.home,
              runtime.config.cwd,
              observer,
            )
            let loader = @context.ContextLoader(
              context_fs,
              home=runtime.config.home,
            )
            let bundle = loader.load(runtime.config.cwd) catch {
              _ => @context.ContextBundle::empty()
            }
            let context_contributor = @context.ContextPromptContributor(
              bundle~,
              ns="cetas",
            )
            // Cetas product extension: identity + system-prompt assembly.
            let cetas = @cetas_core.Cetas(
              context_contributor=Some(
                context_contributor as &@posoco.SystemPromptContributor,
              ),
            )
            // Permission policy: gates write/shell/unknown tools through a UI confirm.
            // ReadOnly rejects every non-read tool without a prompt; the other modes
            // bridge through BlockingApprovalSource → composed UiPort::request
            // (.wait()). The source's UI cell is filled by the UiBridge at
            // composition, so asks ride the aggregated port (request events).
            // Subscribed to the channel BEFORE plan mode constructs so the
            // enter/exit tools are exempt from approval asks — their decision
            // is the plan approval flow (plan.approve / plan.reject), not a
            // tool-permission prompt.
            let mode = parse_permission_mode(runtime.config.permission_mode)
            let approval_source : BlockingApprovalSource? = match mode {
              @permission.ReadOnly => None
              _ => Some(BlockingApprovalSource())
            }
            let permission_events = @cetas_core.mint_events_publisher(
              events,
              owner="posoco_ext_permission",
            )
            let policy = match approval_source {
              Some(source) =>
                @permission.PermissionPolicy(
                  mode,
                  approval=Some(source as &@permission.ApprovalSource),
                  events=permission_events,
                )
              None =>
                @permission.PermissionPolicy(mode, events=permission_events)
            }
            // Plan mode: a write gate — only writes outside the writable
            // areas are blocked while planning (workspace .md files and
            // /tmp scratch pass; everything else lands in the plan);
            // every other tool passes to the permission gate above.
            // Toggled via /plan or shift+tab (declared on the command's
            // shortcut), model entry via enter_plan_mode, exit only via
            // plan.approve. Its enter/exit tools are reported as typed
            // exemptions and skip the permission gate above.
            let plan_review = PlanApprovalSource()
            let plan_mode = @plan.PlanMode(
              config=@plan.PlanModeConfig::{
                ..@plan.PlanModeConfig::default(),
                allow_model_entry: true,
              },
              review=Some(plan_review as &@plan.PlanReviewSource),
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_plan",
              ),
              // Plan-file persistence: planning narrative + named final plans go
              // to .cetas/plan/ through the workspace boundary.
              fs=Some(context_fs as &@workspace.WorkspaceFs),
              // Lets the gate prove a target is inside the workspace
              // (workspace .md writes) — the same anchoring the recipe
              // gives the write/edit tools.
              anchor=Some(
                @devkit.WorkspaceAnchor::WorkspaceAnchor(runtime.config.cwd),
              ),
            )
            // Status bar bridge: renders peer-published status segments over the
            // shared JsUiPort (slot Status); the host mounts that key in whichever
            // region its layout provides. It listens on the session event
            // system the publishers below push their typed ops onto — the
            // bridge never polls the router.
            let statusbar = @statusbar.StatusBar(events=Some(events))
            // Speed metrics (ttft/tps/avg) derived from core turn events; publishes
            // through the same status ops the bridge above renders, on the session
            // event system registered above.
            let stats = @stats.Stats()
            // Codex 5h/weekly usage segments; the process-shared tracker inside the
            // provider extension is fed by chat response headers and the usage
            // endpoint probe, this publisher renders it onto the bar.
            let codex_quota = @openai.CodexQuotaStatus(
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_openai",
              ),
            )
            let exts : Array[&@posoco.Extension] = [
              cetas,
              model.manager_extension(),
              store as &@posoco.Extension,
              observer as &@posoco.Extension,
              ui as &@posoco.Extension,
              plan_mode,
              statusbar,
              stats,
              policy,
            ]
            // Provider-owned tool planes (the plan's official remote MCP
            // servers and, later, vendor search): each provider extension
            // announces its own group while one of its models is active.
            // Cetas-core owns the provider knowledge; the host supplies only
            // the task group and the current selection (their protocol events
            // ride the composed agent's `Capability::Events`).
            for
              ext in @cetas_core.provider_tool_extensions(
                context_fs,
                home=runtime.config.home,
                group~,
                initial_slot_id=model.manager_control().active_selection().model_id,
                credential_store=Some(cred_store),
              ) {
              exts.push(ext)
            }
            // The quota publisher belongs to the provider-router composition.
            // Its independent status segments must not survive a manager switch.
            match model {
              Providers(_) => exts.push(codex_quota as &@posoco.Extension)
              Magpie(_) => ()
            }
            // Fill the approval/plan sources from the composed view: their
            // asks then ride the aggregated UiPort (request-event seam).
            exts.push(
              UiBridge::{ blocking: approval_source, plan: Some(plan_review), }
              as &@posoco.Extension,
            )
            // Rate-limit guard: records quota verdicts (ModelError::RateLimited) per
            // session through its Observer/PipelineHook views. The TypeScript
            // application owns its cancellable monitor lifetime.
            // Magpie reports transient gateway failures as RateLimited without
            // a provider reset timestamp. Probe at the same one-minute
            // starting interval as Magpie's own fallback cooldown, with a
            // ten-minute cap. True provider deadlines still take precedence.
            // Other model managers retain their existing 15-minute policy.
            let transient_probe_ms : Int64 = match model {
              Magpie(_) => 60000L
              Providers(_) => 900000L
            }
            let max_probe_ms : Int64 = match model {
              Magpie(_) => 600000L
              Providers(_) => 3600000L
            }
            let ratelimit = @ratelimit.RateLimitGuard(
              probe_interval_ms=transient_probe_ms,
              max_probe_interval_ms=max_probe_ms,
              trace=fn(message : String) {
                observer.on_event(
                  None,
                  @posoco.TurnEvent::Custom(
                    source="posoco_ext_ratelimit",
                    label="recovery_trace",
                    data=Json::object(
                      Map::from_array([("message", Json::string(message))]),
                    ),
                  ),
                )
              },
            )
            exts.push(ratelimit as &@posoco.Extension)
            let profile_sink = @cetas_core.CetasProfileActivationSink()
            // Concrete capabilities are selected by the host-owned compiled
            // recipe; cetas-core still owns the agent/session semantics.
            for
              feature in build_compiled_recipe_features(
                ctx={
                  fs: context_fs,
                  cwd: runtime.config.cwd,
                  home: runtime.config.home,
                },
                host_group=Some(group),
                profile_activation_sink=Some(profile_sink),
                // The MCP bridge joins `exts` below (its transport is
                // host-specific), so declare its owner here: every tool it
                // publishes is deferred without a second composition pass.
                extra_deferred_owners=["posoco_ext_mcp"],
                host_help_note=if runtime.config.host_help_note == "" {
                  None
                } else {
                  Some(runtime.config.host_help_note)
                },
                host_version_note=if runtime.config.host_version_note == "" {
                  None
                } else {
                  Some(runtime.config.host_version_note)
                },
              ) {
              exts.push(feature)
            }

            // The Board shares the host's MCP bridge so ticket children use
            // the servers the user actually configured. The bridge is created
            // before workflow agents; its live tools still join `exts` only
            // after the base catalog snapshot below.
            let mcp_bridge = match
              @mcp.MCPToolBridge::discover(
                cwd=runtime.config.cwd,
                user_mcp_json="\{runtime.config.home}/.cetas/mcp.json",
                mode=@mcp.LoadMode::Lazy,
              ) {
              Ok(bridge) => bridge
              Err(message) =>
                raise @posoco.CompositionError::ManifestSchemaError(
                  manifest_id="cetas-js.mcp",
                  detail=message,
                )
            }
            mcp_bridge.attach(group, lifetime~)
            group.spawn_bg(() => {
              @mcp_host.cetas_mcp_inject_stored_tokens(
                mcp_bridge,
                context_fs,
                runtime.config.home,
                @oauth.DefaultOAuthHttpTransport::DefaultOAuthHttpTransport(),
                // @async.now() is epoch milliseconds; OAuth wants epoch seconds.
                (@async.now() / 1000L).to_int(),
              )
              mcp_bridge.start_probes()
            })
            // Subagents inherit only the reconstructable Cetas core face.
            // Dynamic Pi/herdr providers remain parent-only; MCP is
            // passed explicitly as a filtered Board face.
            let child_approval : &@permission.ApprovalSource? = match
              approval_source {
              Some(source) => Some(source as &@permission.ApprovalSource)
              None => None
            }
            if build_cetas_workflows(
                manager=model,
                parent_mode=() => policy.mode(),
                approval=child_approval,
                ctx={
                  fs: context_fs,
                  cwd: runtime.config.cwd,
                  home: runtime.config.home,
                },
                group~,
                lifetime~,
                mcp_bridge~,
              )
              is Some(workflows) {
              exts.push(workflows)
            }
            // Child-run events ride the same JS callback as parent events,
            // wrapped so the TS router can tell them apart. `turn_event_to_json`
            // is the parent mapping reused verbatim for the child event; it
            // maps audit-only variants (ToolCallApproved/ToolCallStarted) to
            // Json::null() — those carry nothing to project, so the wrapper
            // drops them instead of emitting an unparseable envelope.
            // `subagent_inner_items` additionally drops child-local
            // projection facts (context_state/compact_*/operation_finalized):
            // the parent UI has no surface for them, and wrapping would
            // degrade as unknown-inner-type noise on every child model step.
            // ModelResponseReceived fans out into message_end + model_invoked
            // (a Json array); each element rides in its own envelope, mirroring
            // the parent observer's array dispatch — wrapping the bare array
            // as "ev" would fail the TS parser's object check and drop every
            // child assistant message as a malformed event.
            // Nested run_code calls ride the same JS callback: one
            // `bunraku_call` envelope per settled guest ctx.call, hanging
            // beneath the enclosing run_code call id. The BunrakuRuntime
            // records the wiring; the extension emits after each call.
            // Since nested calls re-enter the kernel child pipeline these
            // envelopes are a SECOND, guest-view stream on top of the
            // kernel's own ToolCall* child events: the terminal drops the
            // envelopes by design (row spam); scena keeps them for flow
            // rendering with parent linkage.
            let bunraku_call_observers : Array[
              (@bunraku.NestedCallEvent) -> Unit,
            ] = [
              fn(event) {
                let payload = Json::object(
                  Map::from_array([
                    ("type", Json::string("bunraku_call")),
                    ("parent_call", Json::string(event.parent_call)),
                    (
                      "ev",
                      Json::object(
                        Map::from_array([
                          (
                            "request_id",
                            Json::number(event.request_id.to_double()),
                          ),
                          ("name", Json::string(event.name)),
                          ("arguments", event.arguments),
                          ("outcome", event.outcome),
                        ]),
                      ),
                    ),
                  ]),
                )
                observer_callback.invoke(payload.stringify())
              },
            ]
            let subagent_observers : Array[
              (@subagent_kit.SubagentEvent) -> Unit,
            ] = [
              fn(event) {
                for item in subagent_inner_items(event.event) {
                  let payload = Json::object(
                    Map::from_array([
                      ("type", Json::string("subagent_event")),
                      ("child_session", Json::string(event.child_session)),
                      ("kind", Json::string(event.kind)),
                      ("parent_call", Json::string(event.parent_call)),
                      ("ev", item),
                    ]),
                  )
                  observer_callback.invoke(payload.stringify())
                }
              },
            ]
            let subagents = build_cetas_subagents(
              parent_manager=model,
              parent_mode=fn() { policy.mode() },
              approval=child_approval,
              ui=Some(ui as &@posoco.UiPort),
              observers=subagent_observers,
              ctx={
                fs: context_fs,
                cwd: runtime.config.cwd,
                home: runtime.config.home,
              },
              host_group=Some(group),
            )
            exts.push(subagents.extension)
            let peer_host = match js_peer_callbacks.val {
              Some(callbacks) => {
                let host = JsPeerHost::new(callbacks)
                exts.push(host as &@posoco.Extension)
                Some(host)
              }
              None => None
            }

            // Non-blocking asks (`notify_user`): the host owns display and
            // answer routing, so the extension is built here — its
            // lifecycle events ride the same JS callback as every other
            // host event, and `cetas_js_answer_question` below holds the
            // instance. The compiled recipe deliberately does not build it
            // (see recipe.mbt "askquestion"). Async questions never expire:
            // the human may answer long after the asking turn ended, and
            // the reply rides the next model call's envelope.
            let askquestion = @askquestion.AskQuestionTools::with_async_timeout(
              async_timeout_ms=0L,
            )
            askquestion.subscribe(fn(event) {
              observer_callback.invoke(
                question_event_to_json(event).stringify(),
              )
            })
            exts.push(askquestion as &@posoco.Extension)

            // cetas-bun reports presence to herdr when running inside a pane.
            // Env-gated — absent env → absent ext.
            match @herdr.HerdrReporter::detect() {
              Some(reporter) => exts.push(reporter as &@posoco.Extension)
              None => ()
            }
            match @rex.RexReporter::detect(emit_osc7501=false) {
              Some(reporter) => exts.push(reporter as &@posoco.Extension)
              None => ()
            }
            let base_defs : Array[@posoco.ToolDef] = []
            for ext in exts {
              for provider in ext.manifest().tools {
                for def in provider.list_tools() {
                  base_defs.push(def)
                }
              }
            }
            exts.push(mcp_bridge as &@posoco.Extension)
            // The pi adaptor joins the composition as a real extension so its
            // manifest observer rides along and its tools join the title catalog.
            // The pi adaptor publishes its live tools as its own contribution
            // group, so manifest-derived defs must not double-add them.
            let pi = ensure_pi_adaptor(runtime)
            // Base wins: pi tools named like a base tool are hidden before composition
            // so the core's manifest-aggregate ToolCollision check keeps the base
            // tool. Live-MCP names cannot collide at composition (lazy connect);
            // the bridge's published group replaces lazily at the next boundary.
            let protected_names = [
              for def in base_defs => Json::string(def.name.to_string())
            ]
            let core_tool_names : Array[String] = []
            if store.supports_search() {
              core_tool_names.push("session_search")
              core_tool_names.push("session_read")
            }
            if exts.any(ext => !ext.manifest().memory.is_empty()) {
              core_tool_names.push("memory_search")
              core_tool_names.push("memory_add")
            }
            for name in core_tool_names {
              protected_names.push(Json::string(name))
            }
            @pi.pi_adaptor_set_hidden_tools_json(
              pi,
              Json::array(protected_names).stringify(),
            )
            exts.push(pi as &@posoco.Extension)
            let tool_catalog = build_tool_catalog(exts)
            for name in core_tool_names {
              tool_catalog[name] = "posoco.core"
            }
            // The JS FFI seam carries a plain Int (no optional arguments); the
            // bridge convention is `<= 0` = unbounded.
            let max_tool_rounds : Int32? = if runtime.config.max_tool_rounds <=
              0 {
              None
            } else {
              Some(runtime.config.max_tool_rounds)
            }
            // Lazy MCP activation changes the tool set mid-life, so live MCP
            // tools enter the catalog as the bridge's own contribution group
            // (reserved names below keep static tools winning name
            // collisions). Pi does the same for its live tools. Shell
            // cancellation is port-level now: the composed ShellTools
            // registers a ToolCancellable facet, so an aborted turn kills the
            // spawned `sh -c` child without a host-side runtime decorator.
            @mcp.mcp_bridge_set_reserved_tools_json(
              mcp_bridge,
              Json::array(protected_names).stringify(),
            )
            let model_port : &@posoco.ModelPort = match model {
              Providers(router) => router as &@posoco.ModelPort
              Magpie(binding) =>
                binding.runtime.model_port() as &@posoco.ModelPort
            }
            let base_runtime = @runtime.PortRuntime(model=model_port)
            let mcp_runtime = @mcp.McpRuntime(
              bridge=mcp_bridge,
              fallback=base_runtime as &@runtime.Runtime,
            )
            // PTC: run_code is an ordinary manifest tool whose fixed binding
            // the kernel captures per operation; nested guest calls go
            // through the kernel child pipeline — schema validation, the
            // owner gate from bunraku's manifest `tool_call_owners`, the
            // composed hook chain (policy/plan_mode are regular extension
            // hooks), budget/depth, cancellation, attribution. The host owns
            // no name lists and hands no providers.
            let ptc_runtime = @bunraku.BunrakuRuntime(
              fallback=mcp_runtime as &@runtime.Runtime,
              call_observers=bunraku_call_observers,
              home=runtime.config.home,
            )
            // The mode owns the "ptc" status segment under bunraku's
            // namespace, the attribution the bar has always seen.
            let ptc_mode = CetasPtcMode(
              events=@cetas_core.mint_events_publisher(
                events,
                owner="posoco_ext_bunraku",
              ),
            )
            let pi_runtime = @pi.PiRuntime(
              adaptor=pi,
              fallback=ptc_runtime as &@runtime.Runtime,
            )
            exts.push(ptc_runtime.extension())
            exts.push(ptc_mode as &@posoco.Extension)
            let agent = @posoco.Agent::with_runtime(
              exts~,
              config=@cetas_core.default_agent_config(
                max_tool_rounds~,
                system_prompt=Some(
                  @cetas_core.cetas_system_prompt(cwd=runtime.config.cwd),
                ),
              ),
              // The agent takes ownership of the session event system:
              // listeners registered before composition keep receiving in
              // registration order, and capabilities minted earlier stay
              // valid.
              events~,
              runtime=pi_runtime as &@runtime.Runtime,
            )
            profile_sink.bind(agent)
            pi_runtime.attach_control(agent.control())
            // pi custom session entries: every appendEntry projects as an observer
            // Custom event (source "pi", label = customType) at emission time.
            // Persistence rides Session.metadata["pi.custom_entries"] at turn end
            @pi.pi_adaptor_set_custom_entry_callback(pi, fn(
              custom_type,
              data_json,
            ) {
              let event : @posoco.TurnEvent = Custom(
                source="pi",
                label=custom_type,
                data=@json.parse(data_json) catch { _ => Json::null() },
              )
              observer.on_event(None, event)
            })
            // Pi ui bridge: ctx.ui rides the same TS callback pair JsUiPort uses, so
            // ui_request/ui_response/ui_render wire shapes match byte for byte and the
            // TS ask/render layer needs no new code. The adaptor consults the
            // callbacks only after this attach — earlier package-load or event-time
            // ui calls degrade to the adaptor's no-op defaults (confirm=false,
            // select/input=undefined, renders dropped) instead of crashing.
            @pi.pi_adaptor_set_ui_callbacks(
              pi,
              js_ui_request_fn_of(request_callback),
              js_ui_render_fn_of(render_callback),
            )
            // Recovery state/effects live for exactly the owning task-group
            // lifetime — the core-async one the guard and fuwaroid run on; the
            // The TypeScript host owns no scheduler loop.
            ratelimit.start(group=lifetime, agent~)
            // Publish the live router on the runtime so the background catalog
            // refresh can hot-swap provider slots in place (see
            // refresh_model_lists_live); the handle keeps the same instance.
            // Magpie managers are not hot-swapped: switching managers is a
            // recomposition.
            match model {
              Providers(router) => {
                runtime.live_router = Some(router)
                runtime.magpie_binding = None
              }
              Magpie(binding) => {
                runtime.magpie_binding = Some(binding)
                runtime.live_router = None
              }
            }
            // Manager segments are attributed to the host, so the capability
            // carries that owner.
            let manager_events = @cetas_core.mint_events_publisher(
              events,
              owner="cetas.model_manager",
            )
            model.manager_publish_status(manager_events)
            {
              agent,
              manager: model,
              manager_events,
              plan: plan_mode,
              home: runtime.config.home,
              observer,
              ratelimit,
              askquestion,
              tool_catalog,
              mcp: mcp_bridge,
              mcp_fs: context_fs,
              store,
              pi,
              pi_session: None,
              profile_sink,
              profile_session_id: "",
              model_restored_for: None,
              serve_close: close,
              serve_done: done,
              peer_host,
              peer_delegate: Some(subagents.delegate),
            }
          },
          serve=async fn(handle) {
            // Hold ONE run_scoped for the handle's serving lifetime; publish
            // only once the scope is active so background task admission works
            // from turn one. The scope body parks on the close queue until
            // cetas_js_shutdown retires the session.
            let published = Ref::{ val: false, }
            let outcome : Result[Unit, Error] = Ok(
              handle.agent.run_scoped(async fn(_agent) {
                published.val = true
                ready.put(Ok(handle))
                ignore(close.get())
              }),
            ) catch {
              error => Err(error)
            }
            match outcome {
              Ok(_) => Ok(())
              Err(error) =>
                match published.val {
                  // Startup failure: the create promise is still waiting on
                  // `ready` — reject it through the same seam as composition
                  // failure.
                  false => Err(error)
                  // After publication the create promise is already resolved
                  // and this owner promise is unobserved: it must never
                  // reject. Surface the failure through the observer channel
                  // and retire best-effort so the group still ends.
                  true => {
                    let event : @posoco.TurnEvent = Custom(
                      source="cetas-js.bridge",
                      label="serve_scope_failed",
                      data=Json::object(
                        Map::from_array([
                          ("message", Json::string(error.to_string())),
                        ]),
                      ),
                    )
                    handle.observer.on_event(None, event)
                    cetas_js_herdr_release()
                    Ok(())
                  }
                }
            }
          },
        )
      },
    )
    match ready.get() {
      Ok(handle) => handle
      Err(err) => raise err
    }
  }
}
