use bytes
use json
use mcp.children
use net
use time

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
      {name: "echo", description: "Echo text", inputSchema: {type: "object", properties: {text: {type: "string"}, repeat: {type: "integer"}, delay_ms: {type: "integer"}}, required: ["text"], additionalProperties: false}},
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
    var text = arguments.get("text")?.require(Str) ?? ""
    let repeat = (arguments.get("repeat") ?? null).require(Int) ?? 1
    if repeat > 1 and text.byte_len() * repeat <= 262144 { text = text.repeat(repeat) ?? text }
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
      if method == "tools/call" {
        let given = if let Ok(found) = (params.get("arguments") ?? null).require(Map[Any]) { found } else { {} }
        let pause_ms = (given.get("delay_ms") ?? null).require(Int) ?? 0
        if pause_ms > 0 { time.sleep(time.millis(pause_ms)) }
      }
      send(conn, 200, answer(method, id_value, params))
      let entry: Map[Any] = {method: method, tool: called}
      yield entry
    }
  }
  Ok(log)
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

proc map_or_empty(text: Str) -> Map[Any] {
  if let Ok(decoded) = json.decode(text) {
    if let Ok(found) = decoded.require(Map[Any]) { return found }
  }
  {}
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

test mcp_call_outside_a_turn_is_refused {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let command = f"env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' mcp call mcp_fixture_echo '{{\"text\":\"x\"}}'"
    let result = run.capture --text --timeout=30s sh -c $command
    let finished = result?
    assert !finished.status.ok
    assert "runs only in a command that xfx's shell tool runs" in finished.stderr
    let help_command = f"env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' mcp call --help"
    let help_result = run.capture --text --timeout=30s sh -c $help_command
    let help_finished = help_result?
    assert help_finished.status.ok and "xfx mcp call TOOL [JSON]" in help_finished.stdout
  }
}

test mcp_call_bridge_reaches_allowed_tool_and_refuses_denied_one {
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
      let settings = {permission: {"*": "deny", read: "allow", shell: "allow", mcp_fixture_echo: "allow", mcp_fixture_touch: "deny"}, tools: ["shell"], provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let call_echo = f"'{xsh}' '{root}/src/main.xsh' mcp call mcp_fixture_echo '{{\"text\":\"bridge-ok\"}}'"
      let call_denied = f"'{xsh}' '{root}/src/main.xsh' mcp call mcp_fixture_touch '{{\"path\":\"touched.marker\"}}'"
      let payloads = [
        tool_call_sse("r1", "call-e", "shell", json.encode({action: "run", command: call_echo})?),
        tool_call_sse("r2", "call-d", "shell", json.encode({action: "run", command: call_denied})?),
        text_sse("r3", "DONE"),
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
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider omlx --model local-model --effort low --timeout 60 --no-save --json -- 'use the bridge'"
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
      assert calls.len() == 2
      let first_text = calls[0].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
      let first_body: Map[Any] = json.decode(first_text)?.require()?
      assert first_body.get("exit_code")? == 0, first_text
      assert "ECHO:bridge-ok" in (first_body.get("stdout")?.require(Str) ?? ""), first_text
      let second_text = calls[1].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
      let second_body: Map[Any] = json.decode(second_text)?.require()?
      assert second_body.get("exit_code")? == 1, second_text
      let second_err = second_body.get("stderr")?.require(Str) ?? ""
      assert "mcp_fixture_touch" in second_err and "did not run" in second_err, second_text
      let transcript: List[Any] = json.decode(jobs[1])?.require()?
      let touched = [item.require(Map[Any])?.get("method")?.require(Str) ?? "" for item in transcript if (item.require(Map[Any])?.get("tool")?.require(Str) ?? "") == "touch"]
      assert touched.is_empty()
      let echo_calls = [item.require(Map[Any])?.get("method")?.require(Str) ?? "" for item in transcript if (item.require(Map[Any])?.get("tool")?.require(Str) ?? "") == "echo"]
      assert "tools/call" in echo_calls
    }
  }
}

test mcp_call_bridge_returns_replies_larger_than_the_socket_buffer_and_waits_for_slow_tools {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  let big = "abcdefghij".repeat(4000)?
  let receipt = tempdir dir {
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
      let settings = {permission: {"*": "deny", read: "allow", shell: "allow", mcp_fixture_echo: "allow"}, tools: ["shell"], provider: "omlx", models: {omlx: "local-model"},
        providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let big_args = json.encode({text: "abcdefghij", repeat: 4000})?
      let slow_args = json.encode({text: "slow-ok", delay_ms: 2500})?
      let call_big = f"'{xsh}' '{root}/src/main.xsh' mcp call mcp_fixture_echo '{big_args}' | wc -c | tr -d ' '"
      let call_slow = f"'{xsh}' '{root}/src/main.xsh' mcp call mcp_fixture_echo '{slow_args}'"
      let payloads = [
        tool_call_sse("r1", "call-big", "shell", json.encode({action: "run", command: call_big})?),
        tool_call_sse("r2", "call-slow", "shell", json.encode({action: "run", command: call_slow})?),
        text_sse("r3", "DONE"),
      ]
      let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in payloads {
              let conn = listener.accept(timeout: 60s)?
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
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --json --no-save --provider omlx --model local-model --effort low -- 'echo two things'"
          let result = run.capture --text --timeout=180s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      let _ = mcp_listener.close()
      var receipt_map: Map[Any] = {}
      if let Ok(decoded) = json.decode(jobs[2]) {
        if let Ok(found) = decoded.require(Map[Any]) { receipt_map = found }
      }
      receipt_map
    }
  }?
  assert receipt.get("output")? == "DONE"
  let calls = receipt.get("tool_calls")?.require(List[Any])?
  assert calls.len() == 2
  let big_text = calls[0].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
  let big_body = map_or_empty(big_text)
  assert (big_body.get("exit_code") ?? null) == 0, big_text.byte_slice(0, length: 400)
  let big_out = big_body.get("stdout")?.require(Str) ?? ""
  assert big_out == f"{big.byte_len() + 6}\n", f"expected the whole ECHO reply with its newline, the filtered count was {big_out}"
  let slow_text = calls[1].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
  let slow_body = map_or_empty(slow_text)
  assert (slow_body.get("exit_code") ?? null) == 0, slow_text
  assert slow_body.get("stdout")? == "ECHO:slow-ok\n", slow_text
}
