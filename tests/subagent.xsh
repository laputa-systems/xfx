##! Native child turns through the subagent tool: spawn, resume, list, ceiling and settings.

use bytes
use config.identity
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use session.store
use turn.runtime

type ToolCall = {id: Str, name: Str, arguments: Str}
type Side = {job: Str, bodies: List[Str]}
type AskRun = {code: Int, err: Str}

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

proc tool_sse(call: ToolCall, model = "local-model") -> Result[Str, Error] {
  let entry = {index: 0, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
  sse([
    {id: "chat-tool", model: model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]},
    {id: "chat-tool", model: model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]},
    {id: "chat-tool", model: model, choices: [], usage: {prompt_tokens: 8, completion_tokens: 2, total_tokens: 10}},
  ])
}

proc text_sse(text: Str, model = "local-model") -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: 9, completion_tokens: 3, total_tokens: 12}},
  ])
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc serve_script(listener: TcpListener, responses: List[Str]) -> Result[List[Str], Error] {
  let bodies = collect {
    for response in responses {
      let peer = listener.accept(timeout: 25s)?
      yield read_request(peer)?
      answer(peer, response)
    }
  }
  Ok(bodies)
}

proc parsed(body: Str) -> Result[Map[Any], Error] {
  json.decode(body)?.require()?
}

proc messages(body: Str) -> Result[List[Any], Error> {
  let fields = parsed(body)?
  fields.get("messages")?.require()?
}

proc tool_names(body: Str) -> Result[List[Str], Error] {
  let fields = parsed(body)?
  let tools = fields.get("tools")?.require(List[Any])?
  let names = collect {
    for item in tools {
      let entry = item.require(Map[Any])?
      if let Ok(fn_value) = (entry.get("function") ?? null).require(Map[Any]) {
        if let Ok(name) = (fn_value.get("name") ?? null).require(Str) { yield name }
      }
    }
  }
  Ok(names)
}

proc last_tool_result(body: Str) -> Result[Map[Any], Error] {
  let rows = messages(body)?
  let tail = rows[-1].require(Map[Any])?
  assert tail.get("role")? == "tool", "expected a tool result message"
  let content = tail.get("content")?.require(Str)?
  json.decode(content)?.require()?
}

proc subagent_ask(home: Path, workspace: Str, port: Int, prompt: Str, policy: Map[Any], tools_list: List[Str]) -> Result[identity.Ask, Error] {
  let rules = permission.decode(policy.get("read") ?? "deny")
  let fx = home / "fx"
  fx.mkdir()
  let parent_id = "11111111111111111111111111111111"
  if !((fx / f"sessions/v2/{parent_id}/log.jsonl").exists() ?? false) {
    let _ = store.begin(fx, workspace, parent_id, "omlx", "local-model", false)?
  }
  Ok(identity.Ask(
    home: fx, provider: "omlx", route: identity.route_of_name("local")?, url: f"http://127.0.0.1:{port}/v1",
    model: "local-model", effort: identity.effort_of("low")?, prompt:, mode: .Json, resume: parent_id, save: true,
    steps: 20, timeout: 60s, timeout_ms: 60000, rules:, policy:, permission_mode: pmode.Ask, workspace:, mcp_limit: 0, system: "",
    tools: tools_list, auth_path: null, subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 6, timeout_ms: 30000),
  ))
}

proc default_policy() -> Map[Any] {
  {"*": "deny", read: "allow", edit: "allow", shell: "deny", toolbox: "deny", subagent: "allow"}
}

test subagent_spawns_child_with_pinned_model_effort_and_leaf_tools {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let call = json.encode({action: "spawn", prompt: "child task"})?
    let responses = [tool_sse(ToolCall(id: "call-sub", name: "subagent", arguments: call))?, text_sse("child reply", model: "child-model")?, text_sse("parent done")?]
    let policy = default_policy()
    let outcome: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        let bodies = serve_script(listener, responses)?
        {job: "listen", bodies: bodies}
      } else {
        let ask = subagent_ask(home, f"{work}", listener.port, "parent task", policy, ["read_file", "shell", "subagent"])?
        let hooks = runtime.cli_hooks()
        let control = home / "control"
        control.mkdir()
        let settled = runtime.session_turn(ask, hooks, [], control, null)?
        {job: "drive", bodies: [settled.text]}
      }
    } |> collect()
    let driver = if outcome[0].job == "drive" { outcome[0] } else { outcome[1] }
    let listener_out = if outcome[0].job == "listen" { outcome[0] } else { outcome[1] }
    assert driver.bodies == ["parent done"]
    let bodies = listener_out.bodies
    assert bodies.len() == 3
    let child = parsed(bodies[1])?
    assert child.get("model")? == "child-model"
    assert child.get("reasoning_effort")? == "high"
    let names = tool_names(bodies[1])?
    assert names == ["read_file", "shell"]
    let child_messages = messages(bodies[1])?
    assert child_messages.len() == 1
    assert child_messages[0].require(Map[Any])?.get("content")? == "child task"
    let result = last_tool_result(bodies[2])?
    assert result.get("status")? == "completed", json.encode(result)?
    assert result.get("text")? == "child reply"
    let child_id = result.get("session")?.require(Str)?
    assert child_id.count_chars() == 32
    assert sidecar_parent(home / "fx", child_id)? == "11111111111111111111111111111111"
  }
}

proc sidecar_parent(home: Path, child_id: Str) -> Result[Str, Error] {
  let path = home / f"sessions/v2/{child_id}/child.json"
  let decoded = json.decode(path.read_text()?)?.require(Map[Any])?
  decoded.get("parent")?.require()?
}

test subagent_resumes_a_retained_child_session_and_lists_children {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let spawn_call = json.encode({action: "spawn", prompt: "child task"})?
    let control = home / "control"
    control.mkdir()
    let policy = default_policy()
    let tools_list = ["read_file", "subagent"]
    let first: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        let responses = [tool_sse(ToolCall(id: "call-sub", name: "subagent", arguments: spawn_call))?, text_sse("child reply", model: "child-model")?, text_sse("parent done")?]
        {job: "listen", bodies: serve_script(listener, responses)?}
      } else {
        let ask = subagent_ask(home, f"{work}", listener.port, "parent task", policy, tools_list)?
        let settled = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
        {job: "drive", bodies: [settled.text]}
      }
    } |> collect()
    let first_listen = if first[0].job == "listen" { first[0] } else { first[1] }
    let first_drive = if first[0].job == "drive" { first[0] } else { first[1] }
    assert first_drive.bodies == ["parent done"]
    let child_id = last_tool_result(first_listen.bodies[2])?.get("session")?.require(Str)?
    let resume_call = json.encode({action: "resume", session: child_id, prompt: "follow up"})?
    let list_call = json.encode({action: "list"})?
    let second: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        let responses = [
          tool_sse(ToolCall(id: "call-resume", name: "subagent", arguments: resume_call))?, text_sse("child again", model: "child-model")?, text_sse("parent second")?,
          tool_sse(ToolCall(id: "call-list", name: "subagent", arguments: list_call))?, text_sse("parent third")?,
        ]
        {job: "listen", bodies: serve_script(listener, responses)?}
      } else {
        let ask = subagent_ask(home, f"{work}", listener.port, "second turn", policy, tools_list)?
        let resumed = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
        let ask_again = subagent_ask(home, f"{work}", listener.port, "third turn", policy, tools_list)?
        let listed = runtime.session_turn(ask_again, runtime.cli_hooks(), [], control, null)?
        {job: "drive", bodies: [resumed.text, listed.text]}
      }
    } |> collect()
    let second_listen = if second[0].job == "listen" { second[0] } else { second[1] }
    let second_drive = if second[0].job == "drive" { second[0] } else { second[1] }
    assert second_drive.bodies == ["parent second", "parent third"]
    let resumed_bodies = second_listen.bodies
    assert resumed_bodies.len() == 5
    let resumed_child = messages(resumed_bodies[1])?
    assert resumed_child.len() == 3, f"resumed child message count {resumed_child.len()}"
    assert resumed_child[0].require(Map[Any])?.get("content")? == "child task"
    assert resumed_child[1].require(Map[Any])?.get("content")? == "child reply"
    assert resumed_child[2].require(Map[Any])?.get("content")? == "follow up"
    let resumed_result = last_tool_result(resumed_bodies[2])?
    assert resumed_result.get("status")? == "completed" and resumed_result.get("session")? == child_id
    let listed = last_tool_result(resumed_bodies[4])?
    let children = listed.get("children")?.require(List[Any])?
    assert children.len() == 1
    assert children[0].require(Map[Any])?.get("session")? == child_id
  }
}

test subagent_denied_by_policy_never_starts_a_child {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let call = json.encode({action: "spawn", prompt: "child task"})?
    let policy: Map[Any] = {"*": "deny", read: "allow", subagent: "deny"}
    let control = home / "control"
    control.mkdir()
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        let responses = [tool_sse(ToolCall(id: "call-sub", name: "subagent", arguments: call))?, text_sse("parent refused")?]
        {job: "listen", bodies: serve_script(listener, responses)?}
      } else {
        let ask = subagent_ask(home, f"{work}", listener.port, "parent task", policy, ["read_file", "subagent"])?
        let settled = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
        {job: "drive", bodies: [settled.text]}
      }
    } |> collect()
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert listener_out.bodies.len() == 2
    let refusal = last_tool_result(listener_out.bodies[1])?
    let error = refusal.get("error")?.require(Map[Any])?
    assert error.get("type")? == "tool_permission_denied" and error.get("denied")? == true
  }
}

test subagent_rejects_malformed_calls_without_children {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let bad = json.encode({action: "resume", session: "not-a-session", prompt: "x"})?
    let policy = default_policy()
    let control = home / "control"
    control.mkdir()
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        let responses = [tool_sse(ToolCall(id: "call-bad", name: "subagent", arguments: bad))?, text_sse("parent handled")?]
        {job: "listen", bodies: serve_script(listener, responses)?}
      } else {
        let ask = subagent_ask(home, f"{work}", listener.port, "parent task", policy, ["read_file", "subagent"])?
        let settled = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
        {job: "drive", bodies: [settled.text]}
      }
    } |> collect()
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert listener_out.bodies.len() == 2
    let refused = last_tool_result(listener_out.bodies[1])?
    let error = refused.get("error")?.require(Map[Any])?
    assert error.get("type")? == "tool_argument_error" and error.get("reason")? == "invalid_argument"
  }
}

proc run_ask(root: Path, home: Path, work: Path, modules: Str) -> Result[AskRun, Error] {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{root}/.work/tmp/xsh/target/debug/xsh' '{root}/src/main.xsh' -- ask --provider omlx --model local-model --no-save hi"
  let plan = process.command_argv("/bin/sh", ["sh", "-c", script], timeout: 30s)?
  let captured = process.capture(plan, max_output: 65536)?
  Ok({code: captured.status.exit_code() ?? 1, err: captured.stderr.utf8() ?? ""})
}

proc write_settings(home: Path, port: Int, subagent_block: Map[Any]) {
  let fx = home / ".fx"
  fx.mkdir()
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let settings: Map[Any] = {
    provider: "omlx",
    models: {omlx: "local-model"},
    providers: {omlx: provider},
    permission: {"*": "deny", read: "allow", subagent: "allow"},
    tools: ["read_file", "subagent"],
    subagent: subagent_block,
  }
  (fx / "settings.json").write(json.encode(settings)?)
}

test subagent_settings_pin_child_model_and_refuse_invalid_blocks {
  let root = fs.cwd()?.resolve()?
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let ok_home = home / "ok"
    ok_home.mkdir()
    write_settings(ok_home, 1, {model: "child-model", effort: "high", max_steps: 4, timeout_seconds: 30})
    let ok = run_ask(root, ok_home, work, modules)?
    assert ok.code != 2, f"valid subagent settings were refused: {ok.err}"
    let bad_home = home / "bad"
    bad_home.mkdir()
    write_settings(bad_home, 1, {effort: "nope"})
    let bad = run_ask(root, bad_home, work, modules)?
    assert bad.code == 2
    assert bad.err.find("unknown --effort") != null or bad.err.find("invalid subagent") != null
  }
}
