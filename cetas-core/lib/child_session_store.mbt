///|
/// One transcript store per child composer, so resumed children recover their
/// own history. A host can supply a durable port to keep it across restarts.
pub struct CetasChildSessionStore {
  priv sessions : Map[String, @posoco.Session]
  priv durable : &@posoco.SessionPort?
}

///|
pub fn CetasChildSessionStore::new(
  durable~ : &@posoco.SessionPort? = None,
) -> CetasChildSessionStore {
  { sessions: Map([]), durable, }
}

///|
/// Clear the transcript. Durable stores retain their session metadata.
pub async fn CetasChildSessionStore::clear_session(
  self : CetasChildSessionStore,
  id : String,
) -> Unit raise @posoco.SessionError {
  match self.durable {
    Some(store) => store.truncate(id, 0)
    None => self.sessions.remove(id)
  }
}

///|
fn child_session_snapshot(session : @posoco.Session) -> @posoco.Session {
  { messages: session.messages.copy(), metadata: session.metadata.copy(), }
}

///|
pub impl @posoco.SessionPort for CetasChildSessionStore with fn load(self, id) {
  match self.durable {
    Some(store) => store.load(id)
    None =>
      match self.sessions.get(id) {
        Some(session) => child_session_snapshot(session)
        None => { messages: [], metadata: Map([]), }
      }
  }
}

///|
pub impl @posoco.SessionPort for CetasChildSessionStore with fn save(
  self,
  id,
  session,
) {
  match self.durable {
    Some(store) => store.save(id, session)
    None => self.sessions[id] = child_session_snapshot(session)
  }
}

///|
fn CetasChildSessionStore::commit_memory(
  self : CetasChildSessionStore,
  id : String,
  messages : ArrayView[@posoco.Message],
  metadata : Map[String, Json]?,
) -> Unit {
  let session = match self.sessions.get(id) {
    Some(session) => session
    None => { messages: [], metadata: Map([]), }
  }
  for message in messages {
    session.messages.push(message)
  }
  self.sessions[id] = {
    ..session,
    metadata: match metadata {
      Some(value) => value.copy()
      None => session.metadata
    },
  }
}

///|
pub impl @posoco.SessionPort for CetasChildSessionStore with fn append_messages(
  self,
  id,
  from_index,
  messages,
) {
  match self.durable {
    Some(store) => store.append_messages(id, from_index, messages)
    None => self.commit_memory(id, messages, None)
  }
}

///|
pub impl @posoco.SessionPort for CetasChildSessionStore with fn checkpoint(
  self,
  id,
  checkpoint,
) {
  match self.durable {
    Some(store) => store.checkpoint(id, checkpoint)
    None => self.commit_memory(id, checkpoint.messages[:], checkpoint.metadata)
  }
}

///|
pub impl @posoco.SessionPort for CetasChildSessionStore with fn truncate(
  self,
  id,
  from_index,
) {
  match self.durable {
    Some(store) => store.truncate(id, from_index)
    None =>
      if self.sessions.get(id) is Some(session) {
        let keep = from_index.clamp(min=0, max=session.messages.length())
        self.sessions[id] = {
          ..session,
          messages: session.messages[:keep].to_owned(),
        }
      }
  }
}

///|
pub extend CetasChildSessionStore with @posoco.SessionPort::{load, save}
