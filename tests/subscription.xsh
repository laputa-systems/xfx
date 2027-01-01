use bytes
use config.identity
use json
use net
use permission.mode as pmode
use permission.rules as permission
use provider.client

type Captured = {authorization: List[Str], body: Str}
type HttpReply = {status: Int, content_type: Str, body: Str}
type ProbeCase = {response: HttpReply, key: Str?}

proc read_body(conn: TcpConnection) -> Result[Captured, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  let auth = [h.value for h in head.headers if h.name.lower() == "authorization"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  Ok(Captured(auth, body as Str))
}

proc reply(conn: TcpConnection, status: Int, content_type: Str, body: Str) {
  let reason = if status == 200 { "OK" } else { "Status" }
  conn.send(bytes.from_text(f"HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"))
  conn.send(bytes.from_text(body))
  let _ = conn.close()
}

proc serve_events(listener: TcpListener, responses: List[HttpReply]) -> Result[List[Captured], Error] {
  let captured = collect {
    for response in responses {
      let conn = listener.accept(timeout: 20s)?
      yield read_body(conn)?
      reply(conn, response.status, response.content_type, response.body)
    }
  }
  Ok(captured)
}

proc sse(events: List[Any]) -> Str {
  let parts = [f"data: {json.encode(event)?}\n\n" for event in events]
  parts.join("")
}

proc json_reply(status: Int, value: Any) -> HttpReply {
  {status: status, content_type: "application/json", body: json.encode(value)?}
}

proc event_reply(events: List[Any]) -> HttpReply {
  {status: 200, content_type: "text/event-stream", body: sse(events)}
}

proc write_settings(home: Path, base_url: Str, protocol: Str, auth_type: Str, tools: List[Any]) {
  let provider = {protocol: protocol, base_url: base_url, auth: {type: auth_type}}
  let permission_map: Map[Any] = {"*": "deny", read: "allow"}
  let settings = {permission: permission_map, provider: "subscription", providers: {subscription: provider}, models: {subscription: "gpt-x"}, tools: tools}
  (home / ".fx").mkdir()
  (home / ".fx/settings.json").write(json.encode(settings)?)
}

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

proc blocked_keys() -> List[Str] {
  ["previous_response_id", "max_output_tokens", "temperature", "top_p", "truncation", "user", "metadata", "conversation", "background", "prompt_cache_retention", "stream_options", "messages", "max_tool_calls", "safety_identifier", "moderation", "prompt"]
}

test subscription_projection_builds_responses_request {
  let cmd = identity.Ask(home: p"/tmp/unused", provider: "subscription", route: identity.route_of_name("responses")?, url: "http://127.0.0.1:9/v1/responses", model: "gpt-x", effort: identity.effort_of("low")?, prompt: "", mode: .Text, resume: null, save: false, steps: 4, timeout: 10s, timeout_ms: 10000, rules: permission.decode("allow"), policy: {}, permission_mode: pmode.Ask, workspace: "", mcp_limit: 8, system: "", tools: [])
  let messages: List[Any] = [
    {role: "system", content: "be careful"},
    {role: "user", content: "read note"},
    {role: "assistant", content: "", tool_calls: [{id: "call-1", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]},
    {role: "tool", tool_call_id: "call-1", content: "note body"},
  ]
  let schemas: List[Any] = [{type: "function", function: {name: "read_file", description: "read a file", parameters: {type: "object", properties: {path: {type: "string"}}, required: ["path"]}}}]
  let outbound = client.request(cmd, messages, "11111111111111111111111111111111", schemas)?
  let body = json.decode(outbound.body)?.require(Map[Any])?
  assert body.get("model")? == "gpt-x" and body.get("store")? == false and body.get("stream")? == true
  assert body.get("instructions")? == "be careful"
  let reasoning = body.get("reasoning")?.require(Map[Any])?
  assert reasoning.get("effort")? == "low"
  let input = body.get("input")?.require(List[Any])?
  assert input.len() == 3
  let first = input[0].require(Map[Any])?
  assert first.get("role")? == "user" and first.get("content")? == "read note"
  let call = input[1].require(Map[Any])?
  assert call.get("type")? == "function_call" and call.get("call_id")? == "call-1" and call.get("name")? == "read_file"
  assert call.get("arguments")? == "{\"path\":\"note.txt\"}"
  let output = input[2].require(Map[Any])?
  assert output.get("type")? == "function_call_output" and output.get("call_id")? == "call-1" and output.get("output")? == "note body"
  let tools = body.get("tools")?.require(List[Any])?
  assert tools.len() == 1
  let tool = tools[0].require(Map[Any])?
  assert tool.get("type")? == "function" and tool.get("name")? == "read_file"
  assert tool.get("description")? == "read a file" and tool.get("parameters")? != null
  assert !("function" in tool)
  for key in blocked_keys() {
    assert !(key in body), f"unexpected responses field {key}"
  }
  let names = [header.name for header in outbound.headers]
  assert names == ["Content-Type"]
  let max_effort = {...cmd, effort: identity.effort_of("max")?}
  assert client.request(max_effort, messages, "11111111111111111111111111111111", schemas) is Err(_)
}

test subscription_ask_end_to_end_through_loopback_broker {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      (work / "note.txt").write("note body")
      let home = dir / "home"
      home.mkdir()
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      write_settings(home, f"http://127.0.0.1:{port}/v1", "openai-responses", "broker", ["read_file"])
      let tool_item: Map[Any] = {type: "function_call", id: "fc_1", call_id: "call_1", name: "read_file", arguments: "{\"path\":\"note.txt\"}"}
      let first_events: List[Any] = [
        {type: "response.created", response: {id: "resp-1", model: "gpt-x", status: "in_progress"}},
        {type: "response.output_item.added", output_index: 0, item: {type: "function_call", id: "fc_1", call_id: "call_1", name: "read_file", arguments: ""}},
        {type: "response.function_call_arguments.done", item_id: "fc_1", output_index: 0, arguments: "{\"path\":\"note.txt\"}"},
        {type: "response.output_item.done", output_index: 0, item: tool_item},
        {type: "response.completed", response: {id: "resp-1", model: "gpt-x", status: "completed", reasoning_effort: "low", output: [tool_item], usage: {input_tokens: 10, output_tokens: 2, input_tokens_details: {cached_tokens: 4}, output_tokens_details: {reasoning_tokens: 1}}}},
      ]
      let message_item: Map[Any] = {type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: "note: note body"}]}
      let second_events: List[Any] = [
        {type: "response.created", response: {id: "resp-2", model: "gpt-x", status: "in_progress"}},
        {type: "response.output_text.delta", item_id: "msg_1", delta: "note: "},
        {type: "response.output_text.delta", item_id: "msg_1", delta: "note body"},
        {type: "response.reasoning_summary_text.delta", item_id: "rs_1", delta: "thinking"},
        {type: "response.output_item.done", output_index: 0, item: message_item},
        {type: "response.completed", response: {id: "resp-2", model: "gpt-x", status: "completed", reasoning_effort: "low", output: [message_item], usage: {input_tokens: 20, output_tokens: 3, input_tokens_details: {cached_tokens: 12}, output_tokens_details: {reasoning_tokens: 2}}}},
      ]
      let responses = [event_reply(first_events), event_reply(second_events)]
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          "SERVER:" + json.encode(serve_events(listener, responses)?)?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' XFX_BROKER_KEY='broker-key-canary' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low --config max_agent_steps=4 --json -- 'read note'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          "CLIENT:" + finished.stdout
        }
      }
      let client_output = jobs[1]?
      let receipt = json.decode(client_output.replace("CLIENT:", with: ""))?.require(Map[Any])?
      assert receipt.get("output")? == "note: note body" and receipt.get("exit_code")? == 0
      let session = receipt.get("session_id")?.require(Str)?
      assert rx"^[0-9a-f]{32}$".matches(session)
      let server_text = jobs[0].replace("SERVER:", with: "")
      let captured = json.decode(server_text)?.require(List[Any])?
      assert captured.len() == 2
      let first_request = captured[0].require(Map[Any])?
      let first_auth = first_request.get("authorization")?.require(List[Any])?
      assert first_auth.len() == 1 and first_auth[0].require(Str)? == "Bearer broker-key-canary"
      let first_body = json.decode(first_request.get("body")?.require()?)?.require(Map[Any])?
      assert first_body.get("model")? == "gpt-x" and first_body.get("store")? == false and first_body.get("stream")? == true
      for key in blocked_keys() { assert !(key in first_body) }
      let second_request = captured[1].require(Map[Any])?
      let second_body = json.decode(second_request.get("body")?.require()?)?.require(Map[Any])?
      let second_input = second_body.get("input")?.require(List[Any])?
      assert second_input.len() == 3
      let user_entry = second_input[0].require(Map[Any])?
      assert user_entry.get("role")? == "user" and user_entry.get("content")? == "read note"
      let call_entry = second_input[1].require(Map[Any])?
      assert call_entry.get("call_id")? == "call_1" and call_entry.get("name")? == "read_file"
      let output_entry = second_input[2].require(Map[Any])?
      assert output_entry.get("call_id")? == "call_1" and "note body" in output_entry.get("output")?.require(Str)?
      let second_auth = second_request.get("authorization")?.require(List[Any])?
      assert second_auth.len() == 1 and second_auth[0].require(Str)? == "Bearer broker-key-canary"
      let observe_command = f"env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' observe --json --store '{home}/.fx' --session '{session}'"
      let observed = run.capture --text --timeout=60s sh -c $observe_command
      let observed_result = observed?
      assert observed_result.status.ok, observed_result.stderr
      assert !("broker-key-canary" in observed_result.stdout)
      let doc = json.decode(observed_result.stdout)?.require(Map[Any])?
      let usage = doc.get("usage")?.require(List[Any])?
      assert usage.len() == 2
      let first_row = usage[0].require(Map[Any])?
      assert first_row.get("request_id")? == "resp-1" and first_row.get("model_observed")? == "gpt-x"
      assert first_row.get("effort_observed")? == "low" and first_row.get("purpose")? == "primary"
      assert first_row.get("input_tokens")? == 6 and first_row.get("prompt_tokens")? == 10
      assert first_row.get("cache_read_tokens")? == 4 and first_row.get("reasoning_tokens")? == 1
      assert first_row.get("cache_epoch")?.require(Str)?.starts_with("e1-")
      let second_row = usage[1].require(Map[Any])?
      assert second_row.get("request_id")? == "resp-2" and second_row.get("input_tokens")? == 8
      assert second_row.get("prompt_tokens")? == 20 and second_row.get("cache_read_tokens")? == 12
      assert second_row.get("reasoning_tokens")? == 2 and second_row.get("effort_observed")? == "low"
      assert doc.get("entries")?.require(List[Any])?.len() == 4
      let session_dir = home / f".fx/sessions/v2/{session}"
      let log_text = (session_dir / "log.jsonl").read_text()?
      for text in [log_text, observed_result.stdout] {
        assert !("broker-key-canary" in text), "broker key leaked"
        assert !("Authorization" in text), "authorization header leaked"
      }
    }
  }
}

test subscription_worker_shell_cannot_read_broker_key {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      let home = dir / "home"
      home.mkdir()
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let permission_map: Map[Any] = {"*": "deny", shell: "allow", read: "allow"}
      let settings = {permission: permission_map, provider: "subscription", providers: {subscription: {protocol: "openai-responses", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "broker"}}}, models: {subscription: "gpt-x"}, tools: ["shell"]}
      (home / ".fx").mkdir()
      (home / ".fx/settings.json").write(json.encode(settings)?)
      let tool_item: Map[Any] = {type: "function_call", id: "fc_1", call_id: "call_1", name: "shell", arguments: "{\"action\":\"run\",\"command\":\"printenv XFX_BROKER_KEY\"}"}
      let first_events: List[Any] = [
        {type: "response.created", response: {id: "resp-s1", model: "gpt-x", status: "in_progress"}},
        {type: "response.output_item.added", output_index: 0, item: {type: "function_call", id: "fc_1", call_id: "call_1", name: "shell", arguments: ""}},
        {type: "response.output_item.done", output_index: 0, item: tool_item},
        {type: "response.completed", response: {id: "resp-s1", model: "gpt-x", status: "completed", output: [tool_item], usage: {input_tokens: 6, output_tokens: 2}}},
      ]
      let message_item: Map[Any] = {type: "message", id: "msg_1", role: "assistant", content: [{type: "output_text", text: "done"}]}
      let second_events: List[Any] = [
        {type: "response.created", response: {id: "resp-s2", model: "gpt-x", status: "in_progress"}},
        {type: "response.output_text.delta", item_id: "msg_1", delta: "done"},
        {type: "response.output_item.done", output_index: 0, item: message_item},
        {type: "response.completed", response: {id: "resp-s2", model: "gpt-x", status: "completed", output: [message_item], usage: {input_tokens: 9, output_tokens: 1}}},
      ]
      let responses = [event_reply(first_events), event_reply(second_events)]
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          json.encode(serve_events(listener, responses)?)?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' XFX_BROKER_KEY='broker-key-canary' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low --config max_agent_steps=4 --json -- 'run env'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let captured: List[Any] = json.decode(jobs[0])?.require()?
      assert captured.len() == 2
      let first_auth = captured[0].require(Map[Any])?.get("authorization")?.require(List[Any])?
      assert first_auth.len() == 1 and first_auth[0].require(Str)? == "Bearer broker-key-canary"
      let second_body = captured[1].require(Map[Any])?.get("body")?.require(Str)?
      assert !("broker-key-canary" in second_body)
      let receipt_text = jobs[1]
      assert !("broker-key-canary" in receipt_text)
      let receipt = json.decode(receipt_text)?.require(Map[Any])?
      assert receipt.get("exit_code")? == 0 and receipt.get("output")? == "done"
      let tool_calls = receipt.get("tool_calls")?.require(List[Any])?
      assert tool_calls.len() == 1
      let session = receipt.get("session_id")?.require(Str)?
      let log_text = (home / f".fx/sessions/v2/{session}/log.jsonl").read_text()?
      assert !("broker-key-canary" in log_text) and !("Authorization" in log_text)
      let observe_command = f"env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' observe --json --session '{session}'"
      let observed_result = run.capture --text --timeout=60s sh -c $observe_command
      let observed = observed_result?
      assert observed.status.ok, observed.stderr
      assert !("broker-key-canary" in observed.stdout)
    }
  }
}

test subscription_cli_reports_typed_provider_stops {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let home = dir / "home"
      home.mkdir()
      let limit_listener = net.listen("127.0.0.1", 0)?
      let limit_port = limit_listener.port
      write_settings(home, f"http://127.0.0.1:{limit_port}/v1", "openai-responses", "broker", ["read_file"])
      let limit_reply = json_reply(429, {error: {code: "subscription_sharing_usage_limit_exceeded", message: "plan limit reached"}})
      let limit_jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let _ = serve_events(limit_listener, [limit_reply])?
          "served"
        } else {
          let command = f"env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' XFX_BROKER_KEY='broker-key-canary' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low --no-save --json -- 'hello'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          json.encode({ok: finished.status.ok, stdout: finished.stdout, stderr: finished.stderr})?
        }
      }
      let _ = limit_listener.close()
      let limit_result: Map[Any] = json.decode(limit_jobs[1])?.require()?
      assert limit_result.get("ok")? == false
      let limit_stderr = limit_result.get("stderr")?.require(Str)?
      assert "subscription route rejected (429): subscription_sharing_usage_limit_exceeded" in limit_stderr
      let limit_stdout = limit_result.get("stdout")?.require(Str)?
      let limit_receipt = json.decode(limit_stdout)?.require(Map[Any])?
      assert limit_receipt.get("exit_code")? == 1 and limit_receipt.get("error")? == "TurnFailed"
      assert limit_receipt.get("stop_code")? == "subscription route rejected (429): subscription_sharing_usage_limit_exceeded"
      assert !("broker-key-canary" in limit_result.get("stderr")?.require(Str)?)
      let failed_listener = net.listen("127.0.0.1", 0)?
      let failed_port = failed_listener.port
      let home_two = dir / "home-two"
      home_two.mkdir()
      write_settings(home_two, f"http://127.0.0.1:{failed_port}/v1", "openai-responses", "broker", ["read_file"])
      let failed_events = event_reply([{type: "response.failed", response: {id: "resp-f", model: "gpt-x", status: "failed", error: {code: "subscription_sharing_user_not_eligible", message: "not eligible"}}}])
      let failed_jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let _ = serve_events(failed_listener, [failed_events])?
          "served"
        } else {
          let command = f"env -i HOME='{home_two}' FX_HOME='{home_two}/.fx' TMPDIR='{home_two}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' XFX_BROKER_KEY='broker-key-canary' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low --no-save --json -- 'hello'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          json.encode({ok: finished.status.ok, stdout: finished.stdout, stderr: finished.stderr})?
        }
      }
      let _ = failed_listener.close()
      let failed_result: Map[Any] = json.decode(failed_jobs[1])?.require()?
      assert failed_result.get("ok")? == false
      assert "provider response failed: subscription_sharing_user_not_eligible" in failed_result.get("stderr")?.require(Str)?
      let failed_stdout = failed_result.get("stdout")?.require(Str)?
      let failed_receipt = json.decode(failed_stdout)?.require(Map[Any])?
      assert failed_receipt.get("stop_code")? == "provider response failed: subscription_sharing_user_not_eligible"
    }
  }
}

test subscription_rejects_bad_configuration {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let home = dir / "home"
      home.mkdir()
      write_settings(home, "https://api.openai.com/v1", "openai-responses", "broker", ["read_file"])
      let remote = f"env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low -- 'hi'"
      let remote_result = run.capture --text --timeout=30s sh -c $remote
      let rejected = remote_result?
      assert !rejected.status.ok and "loopback proxy required" in rejected.stderr
      write_settings(home, "http://127.0.0.1:1/v1", "openai-chat-completions", "broker", ["read_file"])
      let wrong_protocol = f"env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider subscription --model gpt-x --effort low -- 'hi'"
      let wrong = run.capture --text --timeout=30s sh -c $wrong_protocol
      let protocol_rejected = wrong?
      assert !protocol_rejected.status.ok and "loopback proxy required" in protocol_rejected.stderr
    }
  }
}

proc probe_command(dir: Path, xsh: Path, modules: Str, probe: Path, port: Int, key: Str?) -> Str {
  let key_env = if let found = key { f"XFX_BROKER_KEY='{found}'" } else { "" }
  f"env -i HOME='{dir}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' PROBE_PORT='{port}' {key_env} '{xsh}' '{probe}'"
}

proc probe_case(dir: Path, xsh: Path, modules: Str, probe: Path, item: ProbeCase) -> Result[List[Any], Error] {
  guard item.key != null else { fail "probe_case requires a server key" }
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let jobs = [0, 1] |> par-map(jobs: 2) { |index|
    if index == 0 {
      let conn = listener.accept(timeout: 30s)?
      let captured = read_body(conn)?
      reply(conn, item.response.status, item.response.content_type, item.response.body)
      json.encode(captured)?
    } else {
      let client_command = probe_command(dir, xsh, modules, probe, port, item.key)
      let result = run.capture --text --timeout=60s sh -c $client_command
      let finished = result?
      assert finished.status.ok, finished.stderr
      finished.stdout.trim()
    }
  }
  Ok([@jobs])
}

test subscription_surfaces_provider_failures_and_limits {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    let probe = dir / "probe.xsh"
    let script = r"""use provider.client
use json
let headers = [client.Header(name: "Content-Type", value: "application/json")]
let outbound = client.Request(headers: headers, body: "{}")
let port = e"PROBE_PORT"?
let url = f"http://127.0.0.1:{port}/v1/responses"
match client.exchange_request(url, 20s, "gpt-x", false, outbound, false, true, null, null, null) {
  Ok(reply) => print (json.encode({ok: true, limited: reply.limited, inputs: reply.inputs, outputs: reply.outputs, request_id: reply.request_id})?)
  Err(problem) => print (json.encode({ok: false, error: problem.message})?)
}
"""
    probe.write(script)
    let limit_case = ProbeCase(json_reply(429, {error: {code: "subscription_sharing_usage_limit_exceeded", message: "plan limit reached"}}), "probe-key")
    let limit_jobs = probe_case(dir, xsh, modules, probe, limit_case)?
    let first: Map[Any] = json.decode(limit_jobs[1].require()?)?.require()?
    assert first.get("ok")? == false
    assert "subscription route rejected (429): subscription_sharing_usage_limit_exceeded" in first.get("error")?.require(Str)?
    let failed_case = ProbeCase(event_reply([{type: "response.failed", response: {id: "resp-f", model: "gpt-x", status: "failed", error: {code: "subscription_sharing_user_not_eligible", message: "not eligible"}}}]), "probe-key")
    let failed_jobs = probe_case(dir, xsh, modules, probe, failed_case)?
    let second: Map[Any] = json.decode(failed_jobs[1].require()?)?.require()?
    assert second.get("ok")? == false
    assert "provider response failed: subscription_sharing_user_not_eligible" in second.get("error")?.require(Str)?
    let incomplete_case = ProbeCase(event_reply([{type: "response.created", response: {id: "resp-i", model: "gpt-x", status: "in_progress"}}, {type: "response.output_item.done", output_index: 0, item: {type: "message", id: "m1", role: "assistant", content: []}}, {type: "response.incomplete", response: {id: "resp-i", model: "gpt-x", status: "incomplete", incomplete_details: {reason: "max_output_tokens"}, output: [], usage: {input_tokens: 7, output_tokens: 4}}}]), "probe-key")
    let incomplete_jobs = probe_case(dir, xsh, modules, probe, incomplete_case)?
    let third: Map[Any] = json.decode(incomplete_jobs[1].require()?)?.require()?
    assert third.get("ok")? == true and third.get("limited")? == true
    assert third.get("inputs")? == 7 and third.get("outputs")? == 4 and third.get("request_id")? == "resp-i"
    let hosted_case = ProbeCase(event_reply([{type: "response.created", response: {id: "resp-h", model: "gpt-x", status: "in_progress"}}, {type: "response.output_item.done", output_index: 0, item: {type: "web_search_call", id: "ws1"}}, {type: "response.completed", response: {id: "resp-h", model: "gpt-x", status: "completed", output: [], usage: {input_tokens: 1, output_tokens: 1}}}]), "probe-key")
    let hosted_jobs = probe_case(dir, xsh, modules, probe, hosted_case)?
    let fourth: Map[Any] = json.decode(hosted_jobs[1].require()?)?.require()?
    assert fourth.get("ok")? == false
    assert "unsupported response output item: web_search_call" in fourth.get("error")?.require(Str)?
    let missing_command = probe_command(dir, xsh, modules, probe, 9, null)
    let missing_result = run.capture --text --timeout=60s sh -c $missing_command
    let missing_finished = missing_result?
    assert missing_finished.status.ok, missing_finished.stderr
    let fifth = json.decode(missing_finished.stdout.trim())?.require(Map[Any])?
    assert fifth.get("ok")? == false and fifth.get("error")? == "missing broker key"
  }
}
