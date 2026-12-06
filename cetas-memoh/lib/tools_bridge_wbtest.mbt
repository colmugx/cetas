///|
/// Answer the two requests a 2025-11-25 Streamable HTTP MCP session makes
/// (`initialize` and `tools/list`), and explicitly reject `server/discover` so
/// tests verify `cetas-memoh` connects with `ProtocolEra::Legacy` rather than
/// probing `server/discover` first.
fn fixture_gateway_response(message : String) -> String {
  let parsed = @json.parse(message) catch { _ => return "" }
  let (id, rpc_method) = match parsed {
    Object(fields) => {
      let id = match fields.get("id") {
        Some(value) => value
        None => return ""
      }
      let rpc_method = match fields.get("method") {
        Some(String(name)) => name
        _ => ""
      }
      (id, rpc_method)
    }
    _ => return ""
  }
  let result = match rpc_method {
    "initialize" =>
      "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"Memoh Tools\",\"version\":\"1.0.0\"}}"
    "tools/list" =>
      "{\"tools\":[{\"name\":\"exec\",\"description\":\"run a command\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}}]}"
    _ => return ""
  }
  "{\"jsonrpc\":\"2.0\",\"id\":" +
  id.stringify() +
  ",\"result\":" +
  result +
  "}"
}

///|
test "memoh_gateway_mcp_config normalizes era to Legacy Streamable HTTP" {
  let servers : Array[@acp.McpServer] = [
    @acp.McpServer::Http({
      name: "Memoh Tools",
      url: "http://127.0.0.1:47411/mcp",
      headers: [],
      meta: Omitted,
    }),
  ]
  let config = memoh_gateway_mcp_config(Value(servers)) catch {
    error => fail("unexpected memoh gateway config error: " + error.to_string())
  }
  assert_true(config.era is @client.ProtocolEra::Legacy)
}

///|
/// A bridge with no lifetime group handshakes, fetches the whole catalog, and
/// only then refuses the connection. That refusal used to be the whole Memoh
/// Tools story: the session degraded and the model saw no platform tools.
async test "Memoh Tools bridge connects with Legacy era only when the host group is its lifetime" {
  let transport = @transport.HttpTransport::HttpTransport(
    port=47411,
    endpoint_path="/mcp",
  )
  let servers : Array[@acp.McpServer] = [
    @acp.McpServer::Http({
      name: "Memoh Tools",
      url: "http://127.0.0.1:47411/mcp",
      headers: [],
      meta: Omitted,
    }),
  ]
  let config = memoh_gateway_mcp_config(Value(servers)) catch {
    error => fail("unexpected memoh gateway config error: " + error.to_string())
  }
  @async.with_task_group(group => {
    let _server = group.spawn(async fn() {
      transport.start() catch {
        _ => return
      }
    })
    let _fixture = group.spawn(async fn() {
      while true {
        let request = transport.receive_request() catch { _ => break }
        match request {
          Some((message, reply)) => {
            let body = fixture_gateway_response(message)
            if body != "" {
              reply.put(body) catch {
                _ => ()
              }
            }
          }
          None => break
        }
      }
    })
    // Until the fixture binds, attempts fail on the socket instead of reaching
    // the lifetime gate, so keep trying until the gate is what answers.
    let mut refusal = ""
    for attempt = 0; attempt < 40; attempt = attempt + 1 {
      let bare = @mcp.MCPToolBridge()
      refusal = match bare.connect(config, group) {
        Ok(_) => {
          close_failed_mcp_bridge(bare)
          ""
        }
        Err(message) => message
      }
      if refusal.contains("lifetime") {
        break
      }
      @async.sleep(50)
    }
    assert_true(refusal.contains("lifetime"))
    let mut connected : @mcp.MCPToolBridge? = None
    for attempt = 0; attempt < 40; attempt = attempt + 1 {
      let bridge = memoh_tools_bridge(group)
      match bridge.connect(config, group) {
        Ok(_) => {
          connected = Some(bridge)
          break
        }
        Err(_) => {
          close_failed_mcp_bridge(bridge)
          @async.sleep(50)
        }
      }
    }
    match connected {
      Some(bridge) => {
        let tools = @posoco.ToolProvider::list_tools(bridge)
        assert_eq(tools.length(), 1)
        bridge.close() catch {
          _ => ()
        }
      }
      None => fail("the attached bridge never reached the fixture gateway")
    }
    _fixture.cancel()
    _server.cancel()
  })
}
