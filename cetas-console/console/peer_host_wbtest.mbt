///|
/// peer_host_wbtest.mbt — the native M7 surface is exactly the shared tool
/// definitions, and an unknown request id can never settle a call.

///|
test "peer host publishes the shared M7 tool names" {
  let hub = EventHub::new()
  let host = PeerHost::new("cetas-test-0", hub)
  let names : Array[String] = []
  let ext : &@posoco.Extension = host as &@posoco.Extension
  let providers = ext.manifest().tools
  for provider in providers {
    for tool in provider.list_tools() {
      names.push(tool.name.to_string())
    }
  }
  assert_eq(
    names,
    [
      "peer_list",
      "peer_inspect",
      "peer_send",
      "peer_ask",
      "peer_delegate",
      "peer_reply",
    ],
  )
}

///|
test "peer host resolves only a pending request id" {
  let hub = EventHub::new()
  let host = PeerHost::new("cetas-test-0", hub)
  assert_false(host.resolve("cetas-test-0:peer:1", Json::null()))
  assert_false(host.resolve("", Json::null()))
}
