use config.identity
use json
use permission.rules as permission
use provider.client
use provider.wire
use session.store
use tools.read
use turn.continuation

const TOOL_SSE = r"""data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call-read","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":null}]}

data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]

"""

const REPLY_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"final reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

proc serve_turn(listener: TcpListener) {
  let first = listener.accept(timeout: 15s)?
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = first.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = first.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  first.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  first.send(bytes.from_text(TOOL_SSE))
  let _ = first.close()

  let second = listener.accept(timeout: 15s)?
  var raw_two = b""
  while net.parse_request_head(raw_two)? == null {
    let part = second.recv(8192)?
    assert !part.is_empty()
    raw_two = bytes.concat([raw_two, part])
  }
  guard let head_two = net.parse_request_head(raw_two)? else { fail "missing request" }
  let sizes_two = [h.value as Int for h in head_two.headers if h.name.lower() == "content-length"]
  var body_two = raw_two[head_two.consumed..]
  while body_two.len() < sizes_two[0] {
    let part = second.recv(8192)?
    assert !part.is_empty()
    body_two = bytes.concat([body_two, part])
  }
  assert "\"tool_call_id\":\"call-read\"" in (body_two.utf8() ?? "")
  second.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  second.send(bytes.from_text(REPLY_SSE))
  let _ = second.close()
}

proc to_reply(value: wire.Reply) -> continuation.Reply {
  let calls = [continuation.ToolCall(id: t.id, name: t.function.name, arguments: t.function.arguments) for t in value.calls]
  continuation.Reply(text: value.text, calls:, inputs: value.inputs, outputs: value.outputs, accounted: value.accounted, limited: value.limited)
}

type DriverResult = {messages: List[Any], history: List[Any], calls: List[Any], inputs: Int, outputs: Int}

proc run_driver(home: Path, workspace: Path, url: Str, session: Str, snapshot: Bool) -> Result[DriverResult, Error] {
  let policy: Map[Any] = {read: {"note.txt": "allow"}}
  let cmd = identity.Ask(
    home:, provider: "omlx", route: .Local, url:, model: "local-model", effort: .Low, prompt: "read note", mode: .Text,
    resume: session, save: true, steps: 4, timeout: 10s, rules: permission.decode(policy.get("read") ?? "deny"), policy:,
    workspace: f"{workspace}", mcp_limit: 8, system: "", tools: ["read_file"],
  )
  let saved = store.begin(home, f"{workspace}", session, "omlx", "local-model", false)?
  var state = continuation.begin(session, [], "read note", 4)?
  loop {
    let step = if state.phase == .ReadyToSubmit {
      let outbound = client.request(cmd, state.messages, session)?
      store.pending(saved, state.messages)
      let response = net.open({method: "POST", url: url, headers: outbound.headers, body: bytes.from_text(outbound.body), redirects: 0, timeout: 10s, max_body_bytes: 1048576})?
      let reply = wire.receive(response, "local-model", false)?
      var reply_value = to_reply(reply)
      if snapshot {
        let wire_text = continuation.encode_reply(reply_value)?
        reply_value = continuation.decode_reply(wire_text)?
      }
      continuation.accept_reply(state, reply_value, false)?
    } else {
      continuation.Step(state, if state.phase == .ReadyForTool { .Tool(state.pending_calls[0]) } else if state.stop != null and state.stop != .EndTurn { .Finish(state.stop ?? .Cancelled) } else { .Commit })
    }
    let move = step.move
    state = step.state
    match move {
      continuation.Submit => {}
      continuation.Tool(call) => {
        let decision = permission.decide(cmd.policy, "read", "note.txt")
        assert decision == .Allow
        store.effect(saved, state.messages)
        let call_result = read.perform(call.id, call.name, call.arguments, cmd.rules)?
        let arguments = json.decode(call.arguments)?.require(Map[Any])?
        let after = continuation.accept_tool(state, call, arguments, call_result.success, call_result.result.text)?
        state = after.state
        let _ = after.move
      }
      continuation.Commit => {
        store.finish(saved, state.messages)
        break
      }
      continuation.Finish(stop) => {
        store.abort(saved)
        fail f"unexpected stop {stop}"
      }
    }
    if snapshot {
      let saved_state = continuation.decode(continuation.encode(state)?)?
      state = saved_state
    }
  }
  let history = store.history(saved)?
  Ok(DriverResult(messages: state.messages, history:, calls: state.calls, inputs: state.inputs, outputs: state.outputs))
}

test continuation_alternate_driver_matches_uninterrupted {
  tempdir dir {
    let work = dir / "work"
    work.mkdir()
    (work / "note.txt").write("note body")
    let first_home = dir / "first"
    let second_home = dir / "second"
    first_home.mkdir()
    second_home.mkdir()
    let first_listener = net.listen("127.0.0.1", 0)?
    let second_listener = net.listen("127.0.0.1", 0)?
    let first_port = first_listener.port
    let second_port = second_listener.port
    let outputs = ["s1", "s2", "d1", "d2"] |> par-map(jobs: 4) { |label|
      if label == "s1" {
        serve_turn(first_listener)
        "s1"
      } else if label == "s2" {
        serve_turn(second_listener)
        "s2"
      } else if label == "d1" {
        let value = run_driver(first_home, work, f"http://127.0.0.1:{first_port}/v1", "11111111111111111111111111111111", false)?
        json.encode({messages: value.messages, history: value.history, calls: value.calls, inputs: value.inputs, outputs: value.outputs})?
      } else {
        let value = run_driver(second_home, work, f"http://127.0.0.1:{second_port}/v1", "11111111111111111111111111111111", true)?
        json.encode({messages: value.messages, history: value.history, calls: value.calls, inputs: value.inputs, outputs: value.outputs})?
      }
    } |> collect()
    assert outputs.len() == 4
    let first = json.decode(outputs[2])?
    let second = json.decode(outputs[3])?
    assert first == second
    let first_result = json.decode(outputs[2])?.require(Map[Any])?
    let history = first_result.get("history")?.require(List[Any])?
    assert history.len() == 4
    assert first_result.get("inputs")? == 12 and first_result.get("outputs")? == 3
  }
}
