##! Credential-free Chat Completions fixture for the pinned FX CLI.

type Message = {role: Str, content: Str}
type Request = {model: Str, stream: Bool, reasoning_effort: Str, messages: List[Message]}
type Usage = {input_tokens: Int, output_tokens: Int}
type Receipt = {model: Str, exit_code: Int, final_output: Str, session_id: Str, usage: Usage}

const RESPONSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"local reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

proc serve(peer: TcpConnection, resumed: Bool) {
  within 8s {
    var raw = b""
    while net.parse_request_head(raw)? == null {
      let part = peer.recv(8192)?
      assert !part.is_empty()
      raw = bytes.concat([raw, part])
    }
    guard let head = net.parse_request_head(raw)? else { fail "missing request" }
    assert head.method == "POST" and head.target == "/v1/chat/completions"
    let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
    assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
    var body = raw[head.consumed..]
    while body.len() < sizes[0] {
      let part = peer.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
    assert body.len() == sizes[0]
    let request = json.decode(body as Str)?.require(Request)?
    assert request.model == "local-model" and request.stream and request.reasoning_effort == "low"
    let prompt = Message(role: "user", content: "say hello")
    let history = if resumed {
      [prompt, Message(role: "assistant", content: "local reply"), Message(role: "user", content: "continue")]
    } else {
      [prompt]
    }
    assert request.messages[request.messages.len() - history.len()..] == history
    peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
    peer.send(bytes.from_text(RESPONSE))
  }
}

## Exercise a saved turn and resume in a fresh home against a loopback listener.
export proc ask(binary: Path) {
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (home / ".fx").mkdir()
    (home / ".fx/settings.json").write(json.encode(settings)?)
    var session = null
    for _ in range(2) {
      let previous = session
      let flags = if previous == null { ["--", "say hello"] } else { ["--resume", previous, "--", "continue"] }
      let results = [true, false] |> par-map(jobs: 2) { |server|
        if server {
          serve(listener.accept(timeout: 8s)?, previous != null)
          ""
        } else {
          let result = cd (home) {
            run.capture --text --timeout=12s env -i HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin FX_TEST_SKIP_ONBOARDING=1 FX_AUTO_UPGRADE=0 FX_SOUND=0 $binary ask --json --provider omlx --model local-model --effort low --config max_agent_steps=2 @flags
          }?
          assert result.status.ok
          let receipt = json.decode(result.stdout)?.require(Receipt)?
          assert receipt.exit_code == 0 and receipt.model == "local-model"
          assert receipt.final_output == "local reply" and !receipt.session_id.is_empty()
          assert receipt.usage.input_tokens == 12 and receipt.usage.output_tokens == 3
          assert previous == null or previous == receipt.session_id
          receipt.session_id
        }
      } |> collect()
      session = results[1]
    }
  }
}
