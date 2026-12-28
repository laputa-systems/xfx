use bytes
use json
use net
use process
use time

type ToolCall = {id: Str, name: Str, arguments: Str}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc tool_sse(calls: List[ToolCall], usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(calls.len()) {
      let call = calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let finish: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield finish
    let usage: Any = {id: "chat-tool", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}}
    yield usage
  }
  sse(rows)
}

proc final_sse(text: Str, usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}},
  ])
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc serve_worker(listener: TcpListener) -> Result[List[Str], Error] {
  var log = []
  let first = listener.accept(timeout: 25s)?
  let body_one = read_request(first)?
  let calls = [
    ToolCall(id: "call-write", name: "write_file", arguments: "{\"path\":\"note.txt\",\"content\":\"edited by tool\"}"),
    ToolCall(id: "call-shell", name: "shell", arguments: "{\"action\":\"run\",\"command\":\"printf shell-ok > shell.txt\"}"),
  ]
  answer(first, tool_sse(calls, 7, 3)?)
  log += [body_one]
  let second = listener.accept(timeout: 25s)?
  let body_two = read_request(second)?
  let messages_two = json.decode(body_two)?.require(Map[Any])?.get("messages")?.require(List[Any])?
  let write_result = messages_two[-2].require(Map[Any])?.get("content")?.require(Str)?
  let shell_result = messages_two[-1].require(Map[Any])?.get("content")?.require(Str)?
  assert "wrote note.txt" in write_result
  assert "\"stdout\":\"\"" in shell_result and "\"exit_code\":0" in shell_result
  answer(second, final_sse("worker done editing", 5, 2)?)
  log += [body_two]
  let third = listener.accept(timeout: 25s)?
  let body_three = read_request(third)?
  let deny_calls = [ToolCall(id: "call-deny", name: "shell", arguments: "{\"action\":\"run\",\"command\":\"printf nope > denied.txt\"}")]
  answer(third, tool_sse(deny_calls, 4, 2)?)
  log += [body_three]
  let fourth = listener.accept(timeout: 25s)?
  let body_four = read_request(fourth)?
  let messages_four = json.decode(body_four)?.require(Map[Any])?.get("messages")?.require(List[Any])?
  let denied_result = messages_four[-1].require(Map[Any])?.get("content")?.require(Str)?
  assert "tool_permission_denied" in denied_result
  answer(fourth, final_sse("denied handled", 3, 1)?)
  log += [body_four]
  Ok(log)
}

proc write_line(child: ProcessHandle, value: Map[Any]) {
  let text = json.encode(value)? + "\n"
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 10s)?
    rest = rest.slice(count)
  }
}

type Client = {child: ProcessHandle, updates: List[Str], permissions: List[Map[Any]], responses: Map[Int, Map[Any]], next_id: Int}
type Call = {client: Client, result: Map[Any]}

proc read_one(child: ProcessHandle) -> Result[Map[Any], Error] {
  guard let line = child.read_stdout_line(65536, timeout: 20s)? else { fail "acp stdout closed" }
  json.decode(line as Str)?.require()?
}

proc await_response(input: Client, wanted: Int, decide: Str) -> Result[Client, Error] {
  var client = input
  loop {
    return Ok(client) when wanted in client.responses
    let message = read_one(client.child)?
    let method = message.get("method") ?? null
    if method != null {
      let name = method.require(Str)?
      if name == "session/update" {
        let params = message.get("params")?.require(Map[Any])?
        let update = params.get("update")?.require(Map[Any])?
        let kind = update.get("sessionUpdate")?.require(Str)?
        client = {...client, updates: [@client.updates, kind]}
      } else if name == "session/request_permission" {
        let params = message.get("params")?.require(Map[Any])?
        let id_value = message.get("id")?.require(Str)?
        let option = if decide == "allow" { "allow_once" } else { "reject_once" }
        let response: Map[Any] = {jsonrpc: "2.0", id: id_value, result: {outcome: {outcome: "selected", optionId: option}}}
        write_line(client.child, response)
        client = {...client, permissions: [@client.permissions, params]}
      }
    } else if "id" in message {
      let id = message.get("id")?.require(Int)?
      client = {...client, responses: client.responses.set(id, message)}
    }
  }
}

proc rpc(input: Client, method: Str, params: Map[Any], decide: Str) -> Result[Call, Error] {
  let id = input.next_id
  let pending = {...input, next_id: id + 1}
  write_line(pending.child, {jsonrpc: "2.0", id: id, method: method, params: params})
  let client = await_response(pending, id, decide)?
  let message = client.responses.get(id)?.require(Map[Any])?
  let error_value = message.get("error") ?? null
  fail f"rpc error {method}: {json.encode(error_value)?}" when error_value != null
  let result = message.get("result")?.require(Map[Any])?
  Ok(Call(client:, result:))
}

proc worker_setup(root: Path, home: Path, work: Path, port: Int, modules: Str) {
  (home / ".fx").mkdir()
  work.mkdir()
  (work / "note.txt").write("original note")
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let permission: Map[Any] = {"*": "deny", read: "allow", edit: "allow", bash: "ask", shell: "ask", terminal: "ask"}
  let tool_list = ["read_file", "write_file", "edit_file", "shell"]
  let settings = {permission: permission, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: tool_list}
  (home / ".fx/settings.json").write(json.encode(settings)?)
  (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
}

proc drive_worker(root: Path, home: Path, work: Path, runtime: Path, modules: Str) {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low 2>'{home}/child.err'"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
  var client = Client(child:, updates: [], permissions: [], responses: {}, next_id: 1)
  let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}}, "allow")?
  client = init.client
  let agent = init.result.get("agentInfo")?.require(Map[Any])?
  assert agent.get("name")? == "xffx" or agent.get("name")? == "xfx"
  assert agent.get("version")? == "0.0.21"
  assert init.result.get("protocolVersion")? == 1
  let created_call = rpc(client, "session/new", {cwd: f"{work}", mcpServers: []}, "allow")?
  client = created_call.client
  let created = created_call.result
  let id = created.get("sessionId")?.require(Str)?
  let options = created.get("configOptions")?.require(List[Any])?
  var mode = ""
  for option in options {
    let row = option.require(Map[Any])?
    if row.get("id")? == "mode" { mode = row.get("currentValue")?.require(Str)? }
  }
  assert mode == "ask"
  let done_call = rpc(client, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "edit and run"}]}, "allow")?
  client = done_call.client
  let done = done_call.result
  assert done.get("stopReason")? == "end_turn"
  let usage = done.get("usage")?.require(Map[Any])?
  assert usage.get("inputTokens")? == 12 and usage.get("outputTokens")? == 5 and usage.get("totalTokens")? == 17
  assert client.permissions.len() == 1
  let request = client.permissions[0]
  let tool_call = request.get("toolCall")?.require(Map[Any])?
  assert tool_call.get("name")? == "shell" and tool_call.get("kind")? == "execute"
  let raw_input = tool_call.get("rawInput")?.require(Map[Any])?
  assert raw_input.get("action")? == "run" and raw_input.get("command")? == "printf shell-ok > shell.txt"
  let offered = request.get("options")?.require(List[Any])?
  let option_ids = [item.require(Map[Any])?.get("optionId")?.require(Str)? for item in offered]
  assert option_ids == ["allow_once", "reject_once"]
  assert "tool_call" in client.updates and "tool_call_update" in client.updates and "agent_message_chunk" in client.updates
  assert (work / "note.txt").read_text()? == "edited by tool"
  assert (work / "shell.txt").read_text()? == "shell-ok"

  let denied_call = rpc({...client, permissions: [], updates: []}, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "deny shell"}]}, "deny")?
  let {client: denied_client, result: denied} = denied_call
  assert denied.get("stopReason")? == "end_turn"
  assert denied_client.permissions.len() == 1
  assert !(work / "denied.txt").exists()?
  assert "tool_call_update" in denied_client.updates
  child.close_stdin()
  let status = wait child?
  assert status.exited_with(0)
}

test worker_acp_writer_tools_permission_metadata_and_denial {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    worker_setup(root, home, work, port, modules)
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        "SERVER:" + json.encode(serve_worker(listener)?)?
      } else {
        drive_worker(root, home, work, runtime, modules)
        "CLIENT"
      }
    } |> collect()
    assert "CLIENT" in outcomes
    let server_result = outcomes[0]
    assert server_result.starts_with("SERVER:")
    let logs = json.decode(server_result[7..])?.require(List[Any])?
    assert logs.len() == 4
    let first_body = logs[0].require(Str)?
    assert "\"name\":\"write_file\"" in first_body and "\"name\":\"shell\"" in first_body
    var sessions = 0
    var log_text = ""
    for entry in fs.children(home / ".fx/sessions/v2", ordered: true)? {
      sessions += 1
      log_text = (entry.path / "log.jsonl").read_text()?
    }
    assert sessions == 1
    assert "\"kind\":\"turn_committed\"" in log_text
  }
}

test worker_acp_cancel_kills_running_shell {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    let script = home / "tree.sh"
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    worker_setup(root, home, work, port, modules)
    script.write(f"#!/bin/sh\n/bin/sh -c 'echo $$ > {home}/grandchild.pid; sleep 300' &\nsleep 300\n", mode: 0o700)
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        let first = listener.accept(timeout: 25s)?
        let body = read_request(first)?
        let calls = [ToolCall(id: "call-slow", name: "shell", arguments: f"{{\"action\":\"run\",\"command\":\"{script}\"}}")]
        answer(first, tool_sse(calls, 3, 2)?)
        "SERVER:" + body
      } else {
        let exec_script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model"
        let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", exec_script]), 60s)?
        var client = Client(child:, updates: [], permissions: [], responses: {}, next_id: 1)
        let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {}}, "allow")?
        client = init.client
        let created_call = rpc(client, "session/new", {cwd: f"{work}", mcpServers: []}, "allow")?
        client = created_call.client
        let id = created_call.result.get("sessionId")?.require(Str)?
        let prompt_id = client.next_id
        write_line(child, {jsonrpc: "2.0", id: prompt_id, method: "session/prompt", params: {sessionId: id, prompt: [{type: "text", text: "run slow"}]}})
        var client2 = {...client, next_id: prompt_id + 1}
        loop {
          let message = read_one(child)?
          let method = message.get("method") ?? null
          if method != null {
            let name = method.require(Str)?
            if name == "session/request_permission" {
              let id_value = message.get("id")?.require(Str)?
              write_line(child, {jsonrpc: "2.0", id: id_value, result: {outcome: {outcome: "selected", optionId: "allow_once"}}})
              break
            }
          }
        }
        var tries = 0
        while tries < 400 {
          break when (home / "grandchild.pid").exists() ?? false
          time.sleep(10ms)
          tries += 1
        }
        assert (home / "grandchild.pid").exists() ?? false
        write_line(child, {jsonrpc: "2.0", method: "session/cancel", params: {sessionId: id}})
        let done = await_response(client2, prompt_id, "allow")?
        let response = done.responses.get(prompt_id)?.require(Map[Any])?
        let result = response.get("result")?.require(Map[Any])?
        assert result.get("stopReason")? == "cancelled"
        child.close_stdin()
        let status = wait child?
        assert status.exited_with(0)
        "CLIENT"
      }
    } |> collect()
    assert "CLIENT" in outcomes
    let pid_text = (home / "grandchild.pid").read_text()?.trim()
    assert !pid_text.is_empty()
    let pid = pid_text as Int
    var left = 0
    var alive = true
    while left < 200 {
      match process.kill(pid, signal: "0") {
        Ok(_) => { time.sleep(10ms); left += 1 }
        Err(_) => { alive = false; break }
      }
    }
    if alive { let _ = process.kill(pid, signal: "KILL") }
    assert !alive
  }
}

proc acp_begin(root: Path, home: Path, work: Path, runtime: Path, modules: Str) -> Result[Client, Error] {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
  let client = Client(child:, updates: [], permissions: [], responses: {}, next_id: 1)
  let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}}, "allow")?
  Ok(init.client)
}

proc mail_profile(home: Path, root: Path, port: Int, announced: Str, marker: Path) {
  let fx = home / ".fx"
  fx.mkdir()
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let fixture = root / "dev/mcp-mail-fixture.xsh"
  let mcp = {mcp: {mail: {command: f"{xsh}", args: [f"{fixture}", announced, f"{marker}"]}}}
  (fx / "mcp.json").write(json.encode(mcp)?, mode: 0o600)
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let permission: Map[Any] = {"*": "deny", read: "allow", mcp_mail_send: "allow"}
  let settings = {permission: permission, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
  (fx / "settings.json").write(json.encode(settings)?)
}

test worker_acp_starts_profile_mcp_children_and_persists_the_turn {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let marker = home / "mail.started"
    mail_profile(home, root, listener.port, "2025-11-25", marker)
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        let first = listener.accept(timeout: 25s)?
        let body_one = read_request(first)?
        let calls = [ToolCall(id: "call-mail", name: "mcp_mail_send", arguments: "{\"text\":\"hello\"}")]
        answer(first, tool_sse(calls, 5, 2)?)
        let second = listener.accept(timeout: 25s)?
        let body_two = read_request(second)?
        answer(second, final_sse("mail sent", 4, 1)?)
        let third = listener.accept(timeout: 25s)?
        let body_three = read_request(third)?
        answer(third, final_sse("followed up", 3, 1)?)
        "SERVER:" + json.encode({bodies: [body_one, body_two, body_three]})?
      } else {
        let started = acp_begin(root, home, work, runtime, modules)?
        var client = started
        let created_call = rpc(client, "session/new", {cwd: f"{work}", mcpServers: []}, "allow")?
        client = created_call.client
        let id = created_call.result.get("sessionId")?.require(Str)?
        let done_call = rpc(client, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "send mail"}]}, "allow")?
        client = done_call.client
        assert done_call.result.get("stopReason")? == "end_turn"
        let followed_call = rpc(client, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "follow up"}]}, "allow")?
        client = followed_call.client
        assert followed_call.result.get("stopReason")? == "end_turn"
        assert "tool_call" in client.updates and "tool_call_update" in client.updates
        client.child.close_stdin()
        let status = wait client.child?
        assert status.exited_with(0)
        "CLIENT:" + id
      }
    } |> collect()
    let server_result = outcomes[0]
    assert server_result.starts_with("SERVER:")
    let client_result = outcomes[1]
    assert client_result.starts_with("CLIENT:")
    let session_id = client_result[7..]
    let upstream = json.decode(server_result[7..])?.require(Map[Any])?
    let bodies = upstream.get("bodies")?.require(List[Any])?
    assert bodies.len() == 3
    let body_one = bodies[0].require(Str)?
    assert "mcp_mail_send" in body_one
    assert "MAIL:hello" in bodies[1].require(Str)?
    assert "mail sent" in bodies[2].require(Str)?
    assert marker.exists() ?? false
    let log_text = (home / ".fx" / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    assert "\"kind\":\"turn_committed\"" in log_text
    assert "MAIL:hello" in log_text and "mail sent" in log_text and "followed up" in log_text
  }
}

test worker_acp_refuses_duplicate_profile_and_session_mcp_server {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let marker = home / "mail.started"
    mail_profile(home, root, 1, "2025-11-25", marker)
    let xsh = root / ".work/tmp/xsh/target/debug/xsh"
    let fixture = root / "dev/mcp-mail-fixture.xsh"
    let client = acp_begin(root, home, work, runtime, modules)?
    let request_id = client.next_id
    let duplicate: Map[Any] = {name: "mail", command: f"{xsh}", args: [f"{fixture}", "2025-11-25", f"{marker}"], type: "stdio"}
    let params: Map[Any] = {cwd: f"{work}", mcpServers: [duplicate]}
    let request: Map[Any] = {jsonrpc: "2.0", id: request_id, method: "session/new", params: params}
    write_line(client.child, request)
    let after = await_response(client, request_id, "allow")?
    let message = after.responses.get(request_id)?.require(Map[Any])?
    let error_value = message.get("error") ?? null
    assert error_value != null
    let error = error_value.require(Map[Any])?
    assert "both configuration and session" in error.get("message")?.require(Str)?
    after.child.close_stdin()
    let status = wait after.child?
    assert status.exited_with(0)
  }
}

test worker_acp_starts_older_revision_profile_mail_child {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let marker = home / "mail-old.started"
    mail_profile(home, root, listener.port, "2025-06-18", marker)
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        let first = listener.accept(timeout: 25s)?
        let body_one = read_request(first)?
        let calls = [ToolCall(id: "call-mail", name: "mcp_mail_send", arguments: "{\"text\":\"old\"}")]
        answer(first, tool_sse(calls, 5, 2)?)
        let second = listener.accept(timeout: 25s)?
        let body_two = read_request(second)?
        answer(second, final_sse("old mail sent", 4, 1)?)
        "SERVER:" + json.encode({bodies: [body_one, body_two]})?
      } else {
        let started = acp_begin(root, home, work, runtime, modules)?
        var client = started
        let created_call = rpc(client, "session/new", {cwd: f"{work}", mcpServers: []}, "allow")?
        client = created_call.client
        let id = created_call.result.get("sessionId")?.require(Str)?
        let done_call = rpc(client, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "send old mail"}]}, "allow")?
        client = done_call.client
        assert done_call.result.get("stopReason")? == "end_turn"
        client.child.close_stdin()
        let status = wait client.child?
        assert status.exited_with(0)
        "CLIENT:" + id
      }
    } |> collect()
    let server_result = outcomes[0]
    assert server_result.starts_with("SERVER:")
    let client_result = outcomes[1]
    assert client_result.starts_with("CLIENT:")
    let session_id = client_result[7..]
    let upstream = json.decode(server_result[7..])?.require(Map[Any])?
    let bodies = upstream.get("bodies")?.require(List[Any])?
    assert "MAIL:old" in bodies[1].require(Str)?
    assert marker.exists() ?? false
    let log_text = (home / ".fx" / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    assert "\"kind\":\"turn_committed\"" in log_text and "MAIL:old" in log_text and "old mail sent" in log_text
  }
}
