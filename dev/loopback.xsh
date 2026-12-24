##! Credential-free Chat Completions fixture for the pinned FX CLI.

type Message = {role: Str, content: Str}
type Request = {model: Str, stream: Bool, reasoning_effort: Str, messages: List[Any]}
type Usage = {input_tokens: Int, output_tokens: Int}
enum Scenario { Conversation, Allowed, Denied }
type ToolMessage = {role: Str, tool_call_id: Str, content: Str}
type Fault = {type: Str, reason: Str, denied: Bool, tool_name: Str}
type Denial = {error: Fault}
type Arguments = {path: Str}
type Output = {text: Str}
type Call = {name: Str, status: Str, call_id: Str, arguments: Arguments, result: Output}
type Receipt = {model: Str, exit_code: Int, final_output: Str, session_id: Str, usage: Usage, tool_calls: List[Call]}

const READ = r"""data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call-local","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":null}]}

data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]

"""

const RESPONSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"local reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

proc verify_read(text: Str, scenario: Scenario, marker: Str) {
  if scenario == Allowed {
    assert text == f"<path>note.txt</path>\n<content>\n1\t{marker}\n</content>"
  } else {
    let denial = json.decode(text)?.require(Denial)?.error
    assert denial.type == "tool_permission_denied" and denial.reason == "policy_denied"
    assert denial.denied and denial.tool_name == "read_file"
  }
}

proc serve(peer: TcpConnection, resumed: Bool, scenario: Scenario, marker: Str, followup: Bool) {
  within 8s {
    var raw = b""
    while net.parse_request_head(raw)? == null {
      let part = peer.recv(8192)?
      assert !part.is_empty()
      raw = bytes.concat([raw, part])
    }
    guard let head = net.parse_request_head(raw)? else { fail "missing request" }
    assert head.method == "POST" and head.target == "/v1/chat/completions"
    for header in head.headers {
      assert header.name.lower() not in ["authorization", "proxy-authorization", "x-api-key"]
    }
    let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
    assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
    var body = raw[head.consumed..]
    while body.len() < sizes[0] {
      let part = peer.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
    assert body.len() == sizes[0]
    if scenario == Denied { assert marker not in body as Str }
    let request = json.decode(body as Str)?.require(Request)?
    assert request.model == "local-model" and request.stream and request.reasoning_effort == "low"
    let prompt = Message(role: "user", content: "say hello")
    let history = if resumed {
      [prompt, Message(role: "assistant", content: "local reply"), Message(role: "user", content: "continue")]
    } else {
      [prompt]
    }
    if followup {
      let reply = request.messages[-1].require(ToolMessage)?
      assert reply.role == "tool" and reply.tool_call_id == "call-local"
      verify_read(reply.content, scenario, marker)
    } else {
      let messages = [m.require(Message)? for m in request.messages]
      assert messages[messages.len() - history.len()..] == history
    }
    peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
    peer.send(bytes.from_text(if scenario != Conversation and !followup { READ } else { RESPONSE }))
  }
}

proc exercise(binary: Path, scenario: Scenario) {
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let tool = scenario != Conversation
    let rule = if scenario == Denied { "deny" } else { "allow" }
    let note = home / "note.txt"
    let marker = random.bytes(16)?.hex()
    if tool { note.write(marker) }
    let settings = {permission: {read: {"note.txt": rule}}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (home / ".fx").mkdir()
    (home / ".fx/settings.json").write(json.encode(settings)?)
    var session = null
    for _ in range(if tool { 1 } else { 2 }) {
      let previous = session
      let flags = if previous == null { ["--", "say hello"] } else { ["--resume", previous, "--", "continue"] }
      let results = [true, false] |> par-map(jobs: 2) { |server|
        if server {
          serve(listener.accept(timeout: 8s)?, previous != null, scenario, marker, false)
          if tool { serve(listener.accept(timeout: 8s)?, false, scenario, marker, true) }
          ""
        } else {
          let start = time.monotonic()?
          let result = cd (home) {
            run.capture --text --timeout=12s env -i HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin FX_TEST_SKIP_ONBOARDING=1 FX_AUTO_UPGRADE=0 FX_SOUND=0 $binary ask --json --provider omlx --model local-model --effort low --config max_agent_steps=2 @flags
          }?
          let label = if tool { rule } else if previous == null { "ask" } else { "resume" }
          print f"{label} ns through receipt and exit {time.monotonic()? - start}"
          if scenario == Denied {
            assert marker not in result.stdout and marker not in result.stderr
          }
          assert result.status.ok
          let receipt = json.decode(result.stdout)?.require(Receipt)?
          assert receipt.exit_code == 0 and receipt.model == "local-model"
          assert receipt.final_output == "local reply" and !receipt.session_id.is_empty()
          assert receipt.usage.input_tokens == 12 and receipt.usage.output_tokens == 3
          if tool {
            assert receipt.tool_calls.len() == 1
            let call = receipt.tool_calls[0]
            assert call.call_id == "call-local" and call.name == "read_file" and call.arguments.path == "note.txt"
            assert call.status == (if scenario == Allowed { "success" } else { "error" })
            verify_read(call.result.text, scenario, marker)
          } else {
            assert receipt.tool_calls.is_empty()
          }
          assert previous == null or previous == receipt.session_id
          receipt.session_id
        }
      } |> collect()
      assert listener.accept(timeout: 0ms) is Err(.Timeout {..})
      session = results[1]
      if tool { assert note.read_text()? == marker }
    }
  }
}

## Exercise saved turns and explicit read permissions in separate private homes.
export proc ask(binary: Path) {
  exercise(binary, Conversation)
  exercise(binary, Allowed)
  exercise(binary, Denied)
}
