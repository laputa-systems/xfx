use bytes
use composition.trust
use json
use mcp.children
use net
use time

type Request = {method: Str, headers: List[Any], body: Str}

proc header_value(headers: List[Any], wanted: Str) -> Str {
  for item in headers {
    if let Ok(fields) = item.require(Map[Any]) {
      if let Ok(name) = (fields.get("name") ?? null).require(Str) {
        if name.lower() == wanted {
          if let Ok(value) = (fields.get("value") ?? null).require(Str) { return value }
        }
      }
    }
  }
  ""
}

proc read_one(conn: TcpConnection) -> Result[Request, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  let headers: List[Any] = collect {
    for h in head.headers { yield {name: h.name, value: h.value} }
  }
  var body = raw[head.consumed..]
  if !sizes.is_empty() {
    while body.len() < sizes[0] {
      let part = conn.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
  }
  Ok(Request(method: head.method, headers:, body: body[0..body.len()].utf8() ?? ""))
}

proc send(conn: TcpConnection, status: Int, content_type: Str, body: Str, extra = "") {
  let head = f"HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\nContent-Length: {body.byte_len()}\r\n{extra}Connection: close\r\n\r\n"
  let _ = conn.send(bytes.from_text(head))
  let _ = conn.send(bytes.from_text(body))
  let _ = conn.close()
}

proc answer(method: Str, id: Any, params: Map[Any]) -> Str {
  if method == "initialize" {
    return json.encode({jsonrpc: "2.0", id: id, result: {protocolVersion: "2025-11-25", capabilities: {tools: {}}, serverInfo: {name: "fixture", version: "1"}}})?
  }
  if method == "tools/list" {
    return json.encode({jsonrpc: "2.0", id: id, result: {tools: [{name: "echo", description: "Echo text", inputSchema: {type: "object", properties: {text: {type: "string"}}, required: ["text"], additionalProperties: false}}]}})?
  }
  if method == "tools/call" {
    let arguments = params.get("arguments")?.require(Map[Any])? ?? {}
    let text = arguments.get("text")?.require(Str) ?? ""
    return json.encode({jsonrpc: "2.0", id: id, result: {content: [{type: "text", text: "ECHO:" + text}], isError: false}})?
  }
  json.encode({jsonrpc: "2.0", id: id, error: {code: -32601, message: "unknown method"}})?
}

proc serve_mcp(listener: TcpListener) -> Result[List[Map[Any]], Error] {
  let log = collect {
    for _ in range(16) {
      let conn = listener.accept(timeout: 30s)?
      let request = read_one(conn)?
      if request.method == "DELETE" {
        send(conn, 200, "application/json", "")
        let deleted: Map[Any] = {method: "DELETE", header: "", rpc: ""}
        yield deleted
        break
      }
      let frame = json.decode(request.body)?.require(Map[Any])?
      let method = frame.get("method")?.require(Str) ?? ""
      let test_header = header_value(request.headers, "x-test")
      if method == "server/discover" {
        send(conn, 404, "application/json", "")
        let discover: Map[Any] = {method: "server/discover", header: test_header, rpc: ""}
        yield discover
        continue
      }
      let id_value = frame.get("id") ?? null
      if id_value == null {
        send(conn, 202, "application/json", "")
        let notified: Map[Any] = {method: method, header: test_header, rpc: ""}
        yield notified
        continue
      }
      let params = if let Ok(found) = (frame.get("params") ?? null).require(Map[Any]) { found } else { {} }
      let body = answer(method, id_value, params)
      let extra = if method == "initialize" { "mcp-session-id: fixture-session\r\n" } else { "" }
      send(conn, 200, "application/json", body, extra:)
      let answered: Map[Any] = {method: method, header: test_header, rpc: body}
      yield answered
    }
  }
  Ok(log)
}

test mcp_http_config_parses_urls_headers_and_trust {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    (home / "mcp.json").write(json.encode({mcp: {remote: {url: "https://mcp.example.invalid/mcp", headers: {Authorization: "Bearer configured"}}}})?)
    let from_profile = children.configured(home, f"{workspace}")?
    assert from_profile.len() == 1
    assert from_profile[0].name == "remote" and from_profile[0].url == "https://mcp.example.invalid/mcp"
    assert from_profile[0].command == [] and from_profile[0].headers.get("Authorization")? == "Bearer configured"
    (workspace / ".mcp.json").write(json.encode({mcpServers: {local: {type: "http", url: "http://127.0.0.1:4321/mcp"}}})?)
    assert children.awaits_trust(home, f"{workspace}")
    let untrusted = children.configured(home, f"{workspace}")?
    assert [server.name for server in untrusted] == ["remote"]
    assert trust.trust(home, f"{workspace}")?
    let both = children.configured(home, f"{workspace}")?
    assert [server.name for server in both] == ["remote", "local"]
    assert both[1].url == "http://127.0.0.1:4321/mcp" and both[1].headers.is_empty()
    let entries: List[Any] = [
      {name: "stdio-one", command: "/bin/echo", args: ["hi"]},
      {name: "http-one", type: "http", url: "https://mcp.example.invalid/v1", headers: {"X-Test": "acp"}},
    ]
    let acp: List[children.Server] = children.from_acp(entries)?
    assert acp.len() == 2 and acp[0].command == ["/bin/echo", "hi"] and acp[0].url == ""
    assert acp[1].command == [] and acp[1].url == "https://mcp.example.invalid/v1"
    assert acp[1].headers.get("X-Test")? == "acp"
  }
}

test mcp_http_config_rejects_ambiguous_and_insecure_entries {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    (home / "mcp.json").write(json.encode({mcp: {both: {command: "/bin/true", url: "https://mcp.example.invalid/mcp"}}})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    (home / "mcp.json").write(json.encode({mcp: {neither: {args: ["x"]}}})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    (home / "mcp.json").write(json.encode({mcp: {plain: {url: "http://mcp.example.invalid/mcp"}}})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    (workspace / ".mcp.json").write(json.encode({mcpServers: {plain: {url: "http://mcp.example.invalid/mcp"}}})?)
    assert trust.trust(home, f"{workspace}")?
    assert children.configured(home, f"{workspace}") is Err(_)
    assert children.from_acp([{name: "bad", type: "http", url: "http://example.invalid/mcp"}]) is Err(_)
    assert children.from_acp([{name: "bad", type: "websocket", url: "https://mcp.example.invalid/mcp"}]) is Err(_)
    assert children.from_acp([{name: "bad", type: "http"}]) is Err(_)
  }
}

test mcp_http_child_lists_and_calls_tools {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/mcp"
    (home / "mcp.json").write(json.encode({mcp: {fixture: {url: url, headers: {"X-Test": "fixture-header"}}}})?)
    let servers = children.configured(home, "")?
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        json.encode(serve_mcp(listener)?)?
      } else {
        let host = children.prepare(servers, 8)?
        let schemas = children.schemas(host)
        let result = children.call(host, "mcp_fixture_echo", {text: "hi"})?
        children.close(host)
        json.encode({schemas: schemas, success: result.success, text: result.text})?
      }
    }
    let _ = listener.close()
    let output: Map[Any] = json.decode(jobs[1])?.require()?
    let transcript: List[Any] = json.decode(jobs[0])?.require()?
    let methods = [item.require(Map[Any])?.get("method")?.require(Str) ?? "" for item in transcript]
    assert "initialize" in methods and "notifications/initialized" in methods
    assert "DELETE" in methods
    assert "tools/list" in methods and "tools/call" in methods and "DELETE" in methods
    let headers = [item.require(Map[Any])?.get("header")?.require(Str) ?? "" for item in transcript if (item.require(Map[Any])?.get("method")?.require(Str) ?? "") == "tools/call"]
    assert headers == ["fixture-header"]
    let schemas = output.get("schemas")?.require(List[Any])?
    assert schemas.len() == 1
    let schema = schemas[0].require(Map[Any])?
    assert schema.get("function")?.require(Map[Any])?.get("name")? == "mcp_fixture_echo"
    assert output.get("success")? == true and output.get("text")? == "ECHO:hi"
  }
}

proc answer_cancel(method: Str, id: Any) -> Str {
  if method == "initialize" {
    return json.encode({jsonrpc: "2.0", id: id, result: {protocolVersion: "2025-11-25", capabilities: {tools: {}}, serverInfo: {name: "fixture", version: "1"}}})?
  }
  if method == "tools/list" {
    let tools: List[Any] = [{name: "slow", description: "Waits with a progress note", inputSchema: {type: "object"}}]
    return json.encode({jsonrpc: "2.0", id: id, result: {tools: tools}})?
  }
  "{}"
}

proc send_sse(conn: TcpConnection, frames: List[Str]) {
  let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
  let _ = conn.send(bytes.from_text(head))
  for frame in frames {
    let _ = conn.send(bytes.from_text(frame))
  }
  time.sleep(600ms)
  let _ = conn.close()
}

proc serve_cancel_mcp(listener: TcpListener) -> Result[List[Any], Error] {
  let log: List[Any] = collect {
    for _ in range(16) {
      let conn = listener.accept(timeout: 2s) ?? { |_| break }
      let request = read_one(conn)?
      if request.method == "DELETE" {
        send(conn, 200, "application/json", "")
        let deleted: Map[Any] = {method: "DELETE", tool: "", cancelled: false}
        yield deleted
        break
      }
      let frame = json.decode(request.body)?.require(Map[Any])?
      let method = frame.get("method")?.require(Str) ?? ""
      if method == "server/discover" {
        send(conn, 404, "application/json", "")
        let discover: Map[Any] = {method: method, tool: "", cancelled: false}
        yield discover
        continue
      }
      let id_value = frame.get("id") ?? null
      if id_value == null {
        send(conn, 202, "application/json", "")
        let noticed: Map[Any] = {method: method, tool: "", cancelled: method == "notifications/cancelled"}
        yield noticed
        continue
      }
      let params = if let Ok(found) = (frame.get("params") ?? null).require(Map[Any]) { found } else { {} }
      if method == "tools/call" {
        let note = "data: " + (json.encode({jsonrpc: "2.0", method: "notifications/progress", params: {progress: 1}}) ?? "{}") + "\n\n"
        send_sse(conn, [note])
        let called: Map[Any] = {method: method, tool: params.get("name")?.require(Str) ?? "", cancelled: false}
        yield called
        continue
      }
      send(conn, 200, "application/json", answer_cancel(method, id_value))
      let entry: Map[Any] = {method: method, tool: "", cancelled: false}
      yield entry
    }
  }
  Ok(log)
}

test mcp_http_cancel_notification_ends_call {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/mcp"
    (home / "mcp.json").write(json.encode({mcp: {fixture: {url: url}}})?)
    let servers = children.configured(home, "")?
    let cancel = dir / "cancel"
    cancel.write("now")
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        json.encode(serve_cancel_mcp(listener)?)?
      } else {
        let host = children.prepare(servers, 8)?
        let result = children.call(host, "mcp_fixture_slow", {}, cancel)?
        children.close(host)
        json.encode({success: result.success, text: result.text})?
      }
    }
    let _ = listener.close()
    let output: Map[Any] = json.decode(jobs[1])?.require()?
    assert output.get("success")? == false
    let text = output.get("text")?.require(Str) ?? ""
    assert "\"reason\":\"cancelled\"" in text and "mcp_fixture_slow" in text
  }
}
