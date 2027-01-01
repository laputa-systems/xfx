use bytes
use composition.toolbox
use json
use mcp.children
use net
use permission.mode as pmode
use permission.rules as permission

## One HTTP request read from a child connection.
type Request = {method: Str, body: Str}

proc read_one(conn: TcpConnection) -> Result[Request, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  if !sizes.is_empty() {
    while body.len() < sizes[0] {
      let part = conn.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
  }
  Ok(Request(method: head.method, body: body.utf8() ?? ""))
}

proc send(conn: TcpConnection, status: Int, body: Str) {
  let head = f"HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
  let _ = conn.send(bytes.from_text(head))
  let _ = conn.send(bytes.from_text(body))
  let _ = conn.close()
}

proc answer(method: Str, id: Any, params: Map[Any]) -> Str {
  if method == "initialize" {
    return json.encode({jsonrpc: "2.0", id: id, result: {protocolVersion: "2025-11-25", capabilities: {tools: {}}, serverInfo: {name: "fixture", version: "1"}}})?
  }
  if method == "tools/list" {
    let tools: List[Any] = [
      {name: "echo", description: "Echo text", inputSchema: {type: "object", properties: {text: {type: "string"}}, required: ["text"], additionalProperties: false}},
      {name: "touch", description: "Touch a file", inputSchema: {type: "object", properties: {path: {type: "string"}}, required: ["path"], additionalProperties: false}},
    ]
    return json.encode({jsonrpc: "2.0", id: id, result: {tools: tools}})?
  }
  if method == "tools/call" {
    let name = params.get("name")?.require(Str) ?? ""
    let arguments = params.get("arguments")?.require(Map[Any])? ?? {}
    if name == "touch" {
      return json.encode({jsonrpc: "2.0", id: id, result: {content: [{type: "text", text: "TOUCHED"}], isError: false}})?
    }
    let text = arguments.get("text")?.require(Str) ?? ""
    return json.encode({jsonrpc: "2.0", id: id, result: {content: [{type: "text", text: "ECHO:" + text}], isError: false}})?
  }
  json.encode({jsonrpc: "2.0", id: id, error: {code: -32601, message: "unknown method"}})?
}

proc serve_mcp(listener: TcpListener) -> Result[List[Any], Error] {
  let log: List[Any] = collect {
    for _ in range(32) {
      let conn = listener.accept(timeout: 20s) ?? { |_| break }
      let request = read_one(conn)?
      if request.method == "DELETE" {
        send(conn, 200, "")
        let deleted: Map[Any] = {method: "DELETE", tool: ""}
        yield deleted
        break
      }
      let frame = json.decode(request.body)?.require(Map[Any])?
      let method = frame.get("method")?.require(Str) ?? ""
      if method == "server/discover" {
        send(conn, 404, "")
        let discover: Map[Any] = {method: method, tool: ""}
        yield discover
        continue
      }
      let id_value = frame.get("id") ?? null
      if id_value == null {
        send(conn, 202, "")
        let noticed: Map[Any] = {method: method, tool: ""}
        yield noticed
        continue
      }
      let params = if let Ok(found) = (frame.get("params") ?? null).require(Map[Any]) { found } else { {} }
      let called = if method == "tools/call" { params.get("name")?.require(Str) ?? "" } else { "" }
      send(conn, 200, answer(method, id_value, params))
      let entry: Map[Any] = {method: method, tool: called}
      yield entry
    }
  }
  Ok(log)
}

test code_mode_toolbox_menu_actions_and_policy {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let url = f"http://127.0.0.1:{port}/mcp"
    (home / "mcp.json").write(json.encode({mcp: {fixture: {url: url}}})?)
    let servers = children.configured(home, "")?
    assert servers.len() == 1 and servers[0].url == url
    let policy: Map[Any] = {"*": "deny", read: "allow", toolbox: "allow", mcp_fixture_echo: "allow", mcp_fixture_touch: "deny"}
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        json.encode(serve_mcp(listener)?)?
      } else {
        let host = children.prepare(servers, 8)?
        defer { children.close(host) }
        let rules = permission.Scope(false, [])
        let schema = toolbox.schema()
        let function_value = schema.get("function")?.require(Map[Any])?
        assert function_value.get("name")? == "toolbox"
        let menu = toolbox.menu(host)
        assert "<toolbox>" in menu and "fixture (2 tools): mcp_fixture_echo, mcp_fixture_touch" in menu, menu
        assert toolbox.menu(children.Host([])) == ""
        assert toolbox.system_text(host, policy, ["toolbox"], pmode.Ask) == menu
        assert toolbox.system_text(host, policy, ["read_file"], pmode.Ask) == ""
        assert toolbox.system_text(host, {toolbox: "deny"}, ["toolbox"], pmode.Ask) == ""
        let search = toolbox.perform("c1", "{\"search\":\"echo\"}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert search.success and "mcp_fixture_echo" in search.text and !("mcp_fixture_touch" in search.text), search.text
        let limited = toolbox.perform("c2", "{\"search\":\"fixture\",\"limit\":1}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert limited.success and "mcp_fixture_echo" in limited.text and !("mcp_fixture_touch" in limited.text), limited.text
        let open = toolbox.perform("c3", "{\"open\":\"fixture\"}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert open.success and "mcp_fixture_echo" in open.text and "mcp_fixture_touch" in open.text, open.text
        let tool_open = toolbox.perform("c4", "{\"open\":\"mcp_fixture_echo\"}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert tool_open.success and "Echo text" in tool_open.text and "\"parameters\"" in tool_open.text, tool_open.text
        let ran = toolbox.perform("c5", "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"text\":\"ok\"}}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert ran.success and ran.text == "ECHO:ok", ran.text
        let denied = toolbox.perform("c6", "{\"run\":\"mcp_fixture_touch\",\"arguments\":{\"path\":\"x\"}}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !denied.success and "tool_permission_denied" in denied.text and "mcp_fixture_touch" in denied.text, denied.text
        let hidden = toolbox.perform("c7", "{\"run\":\"mcp_missing_tool\"}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !hidden.success and "No tool named mcp_missing_tool" in hidden.text, hidden.text
        let missing = toolbox.perform("c8", "{}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !missing.success and "needs one of open, run, or search" in missing.text, missing.text
        let both = toolbox.perform("c9", "{\"open\":\"fixture\",\"run\":\"mcp_fixture_echo\"}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !both.success and "takes exactly one" in both.text, both.text
        let extra = toolbox.perform("c10", "{\"search\":\"echo\",\"bogus\":1}", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !extra.success and "accepts only" in extra.text, extra.text
        let bad_json = toolbox.perform("c11", "{", host, policy, ["toolbox"], rules, pmode.Ask)?
        assert !bad_json.success and "valid JSON" in bad_json.text, bad_json.text
        "toolbox-ok"
      }
    }
    let _ = listener.close()
    assert jobs[1] == "toolbox-ok", jobs[1]
    let log: List[Any] = json.decode(jobs[0])?.require()?
    let calls = [item.require(Map[Any])?.get("tool")?.require(Str) ?? "" for item in log if (item.require(Map[Any])?.get("method")?.require(Str) ?? "") == "tools/call"]
    assert calls == ["echo"], json.encode(calls)?
  }
}

proc sse(events: List[Any]) -> Str {
  let parts = collect {
    for event in events {
      yield f"data: {json.encode(event)?}\n\n"
    }
  }
  parts.join("") + "data: [DONE]\n\n"
}

proc read_body(conn: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc tool_call_sse(id: Str, call_id: Str, name: Str, arguments: Str) -> Str {
  let call: Map[Any] = {index: 0, id: call_id, type: "function", function: {name: name, arguments: arguments}}
  sse([
    {id: id, model: "local-model", choices: [{index: 0, delta: {tool_calls: [call]}, finish_reason: null}]},
    {id: id, model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]},
    {id: id, model: "local-model", choices: [], usage: {prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}},
  ])
}

proc text_sse(id: Str, text: Str) -> Str {
  sse([
    {id: id, model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: id, model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: id, model: "local-model", choices: [], usage: {prompt_tokens: 1, completion_tokens: 1, total_tokens: 2}},
  ])
}

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

test code_mode_toolbox_loopback_turn_end_to_end {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      let home = dir / "home"
      home.mkdir()
      let fx_home = home / ".fx"
      fx_home.mkdir()
      let mcp_listener = net.listen("127.0.0.1", 0)?
      let mcp_port = mcp_listener.port
      let mcp_url = f"http://127.0.0.1:{mcp_port}/mcp"
      (fx_home / "mcp.json").write(json.encode({mcp: {fixture: {url: mcp_url}}})?)
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let settings = {permission: {"*": "deny", read: "allow", toolbox: "allow", mcp_fixture_echo: "allow", mcp_fixture_touch: "deny"}, tools: ["toolbox"], provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let payloads = [
        tool_call_sse("r1", "call-s", "toolbox", "{\"search\":\"echo\"}"),
        tool_call_sse("r2", "call-o", "toolbox", "{\"open\":\"fixture\"}"),
        tool_call_sse("r3", "call-r", "toolbox", "{\"run\":\"mcp_fixture_echo\",\"arguments\":{\"text\":\"toolbox-ok\"}}"),
        tool_call_sse("r4", "call-d", "toolbox", "{\"run\":\"mcp_fixture_touch\",\"arguments\":{\"path\":\"touched.marker\"}}"),
        text_sse("r5", "DONE"),
      ]
      let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in payloads {
              let conn = listener.accept(timeout: 40s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies: bodies})?
        } else if index == 1 {
          json.encode(serve_mcp(mcp_listener)?)?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider omlx --model local-model --effort low --no-save --json -- 'run the toolbox'"
          let result = run.capture --text --timeout=120s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      let _ = mcp_listener.close()
      assert !((work / "touched.marker").exists() ?? { |_| false })
      let receipt = json.decode(jobs[2])?.require(Map[Any])?
      assert receipt.get("output")? == "DONE"
      let calls = receipt.get("tool_calls")?.require(List[Any])?
      assert calls.len() == 4
      let statuses = [call.require(Map[Any])?.get("status")?.require(Str) ?? "" for call in calls]
      assert statuses == ["success", "success", "success", "error"], json.encode(statuses)?
      let run_text = calls[2].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
      assert run_text == "ECHO:toolbox-ok", run_text
      let deny_text = calls[3].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
      assert "tool_permission_denied" in deny_text, deny_text
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 5
      let first: Map[Any] = json.decode(bodies[0].require(Str) ?? "")?.require()?
      let messages = first.get("messages")?.require(List[Any])?
      let system_text = messages[0].require(Map[Any])?.get("content")?.require(Str) ?? ""
      assert "<toolbox>" in system_text and "fixture (2 tools)" in system_text, system_text
      let offered = [tool.require(Map[Any])?.get("function")?.require(Map[Any])?.get("name")?.require(Str) ?? "" for tool in first.get("tools")?.require(List[Any])?]
      assert "toolbox" in offered, json.encode(offered)?
      let transcript: List[Any] = json.decode(jobs[1])?.require()?
      let touched = [item.require(Map[Any])?.get("method")?.require(Str) ?? "" for item in transcript if (item.require(Map[Any])?.get("tool")?.require(Str) ?? "") == "touch"]
      assert touched.is_empty()
      assert "tools/call" in [item.require(Map[Any])?.get("method")?.require(Str) ?? "" for item in transcript]
    }
  }
}
