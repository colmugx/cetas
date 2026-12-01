///|
pub async fn MemohHost::refresh_model_lists(self : MemohHost) -> Unit noraise {
  let changed : Map[String, MemohSession] = Map::from_array([])
  for job in self.refresh_jobs {
    if @async.is_being_cancelled() {
      return
    }
    let catalog = match
      refresh_memoh_catalog(self.fs, self.home, job.factory, job.source) {
      Some(catalog) => catalog
      None => continue
    }
    let id = catalog.provider_id
    let index = self.catalogs.search_by(existing => existing.provider_id == id)
    match index {
      Some(i) => self.catalogs[i] = catalog
      None => self.catalogs.push(catalog)
    }
    let policy = @llm.TransientRetryPolicy::default()
    let slots = catalog
      .slots()
      .map(slot => {
        ..slot,
        port: @llm.transient_retry_port(inner=slot.port, policy~),
      })
    let failures : Array[String] = []
    for session_id, session in self.sessions {
      try {
        let router = session.router
        let active_id = router.active_slot_id()
        let effort = router.active_effort()
        router.replace_provider_slots(id, slots)
        defer session.bridge.set_context_window(router_context_window(router))
        changed[session_id] = session
        if effort is Some(effort) &&
          router.active_slot_id() == active_id &&
          slots.search_by(slot => slot.id == active_id) is Some(i) {
          if slots[i].thinking_efforts.contains(effort) &&
            slots[i].rebuild_on_effort is Some(_) {
            router.select_effort(active_id, effort)
          } else {
            router.switch_slot(active_id)
          }
        }
      } catch {
        error => failures.push(session_id + ": " + error.to_string())
      }
    }
    for failure in failures {
      memoh_warn(
        "cetas-memoh: router slot replacement failed for " +
        id +
        " (session=" +
        failure +
        ")" +
        "\n",
      )
    }
  }
  for session_id, session in changed {
    if @async.is_being_cancelled() {
      return
    }
    guard self.sessions.get(session_id) is Some(live) &&
      physical_equal(live, session) else {
      continue
    }
    guard session.context is Some(context) else { continue }
    context.session_update({
      session_id,
      update: @acp.SessionUpdate::ConfigOptionUpdate({
        config_options: memoh_config_options(session.router),
        meta: Omitted,
      }),
      meta: Omitted,
    }) catch {
      error =>
        if !@async.is_being_cancelled() {
          memoh_warn(
            "cetas-memoh: config_option_update push failed (session=" +
            session_id +
            "): " +
            acp_update_error(error) +
            "\n",
          )
        }
    }
  }
}

///|
fn acp_update_error(error : @acp.AgentContextError) -> String {
  match error {
    AgentContextUnavailable(method_name~) => method_name + " unavailable"
    AgentContextCancelled(method_name~) => method_name + " cancelled"
    AgentContextBrokerFailure(method_name~) => method_name + " broker failure"
    AgentContextReplyMismatch(method_name~) => method_name + " reply mismatch"
  }
}
