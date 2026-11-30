///|
#derive(Debug)
priv suberror SessionLeaseError {
  SessionLeaseUnavailable(String)
}

///|
fn mint_console_session_id(leased : Bool) -> String {
  let id = @cetas_core.mint_session_id()
  if leased {
    id + "-" + @random.uint64().to_string(radix=16)
  } else {
    id
  }
}

///|
async fn acquire_session_lease(home : String, id : String) -> @fs.File {
  match @fs_session.validate_session_id(id) {
    Ok(_) => ()
    Err(reason) => raise SessionLeaseUnavailable(reason)
  }
  if id.contains(":") {
    raise SessionLeaseUnavailable("invalid session id for a native lease")
  }
  let dir = @cetas_core.cetas_dir(home) + "/session-locks"
  @fs.mkdir(dir, permission=0o700, allow_existing=true)
  guard @fs.kind(dir, follow_symlink=false) is Directory else {
    raise SessionLeaseUnavailable("session lease directory is not a directory")
  }
  let path = dir + "/" + id + ".lock"
  let file = @fs.open(
    path,
    mode=ReadWrite,
    create_mode=OpenOrCreate,
    permission=0o600,
  )
  errdefer file.close()
  guard file.kind() is Regular &&
    @fs.kind(path, follow_symlink=false) is Regular else {
    raise SessionLeaseUnavailable("session lease path is not a regular file")
  }
  guard file.try_lock(Exclusive) else {
    raise SessionLeaseUnavailable(
      "session is still in use by another Cetas: " + id,
    )
  }
  // The filename must outlive every holder so a second writer cannot lock a replacement inode.
  file
}
