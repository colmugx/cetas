///|
pub async fn child_context_extension(
  fs : &@workspace.WorkspaceFs,
  home~ : String,
  cwd~ : String,
) -> &@posoco.Extension {
  let bundle = @context.ContextLoader(fs, home~).load(cwd)
  let contributor = @context.ContextPromptContributor(bundle~, ns="cetas")
  Cetas(
    context_contributor=Some(contributor as &@posoco.SystemPromptContributor),
  )
  as &@posoco.Extension
}

///|
/// Yolo widens every child posture the kind left open; a ReadOnly kind is an
/// explicit capability restriction and stays ReadOnly.
pub fn effective_child_mode(
  parent : @permission.PermissionMode,
  kind : @permission.PermissionMode,
) -> @permission.PermissionMode {
  match parent {
    @permission.Yolo =>
      match kind {
        @permission.ReadOnly => @permission.ReadOnly
        _ => @permission.Yolo
      }
    _ => kind
  }
}

///|
priv struct ChildIo {
  id : String
  store : &@posoco.SessionPort
  observers : Array[&@posoco.Observer]
}

///|
impl @posoco.Extension for ChildIo with fn extension_id(self : ChildIo) -> String {
  self.id
}

///|
impl @posoco.Extension for ChildIo with fn manifest(self : ChildIo) -> @posoco.ExtensionManifest {
  @posoco.ExtensionManifest(
    id=self.id,
    sessions=[self.store],
    observers=self.observers,
  )
}

///|
pub fn child_io_extension(
  id~ : String,
  store~ : &@posoco.SessionPort,
  observers~ : Array[&@posoco.Observer],
) -> &@posoco.Extension {
  ChildIo::{ id, store, observers, } as &@posoco.Extension
}
