##! Credential-free Chat Completions fixture for the pinned FX CLI.

type Message = {role: Str, content: Str}
type Request = {model: Str, stream: Bool, reasoning_effort: Str, messages: List[Any]}
type Usage = {input_tokens: Int, output_tokens: Int}
enum Scenario { Conversation, Allowed, Denied, Invalid, Cancel, Unknown }
type ToolMessage = {role: Str, tool_call_id: Str, content: Str}
type Fault = {type: Str, reason: Str, denied: Bool, tool_name: Str}
type Denial = {error: Fault}
type Arguments = {path: Any}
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
  if scenario == Invalid {
    assert text == "read_file field \"path\" must be a string"
  } else if scenario == Allowed {
    assert text == f"<path>note.txt</path>\n<content>\n1\t{marker}\n</content>"
  } else {
    let denial = json.decode(text)?.require(Denial)?.error
    assert denial.type == "tool_permission_denied" and denial.reason == "policy_denied"
    assert denial.denied and denial.tool_name == "read_file"
  }
}

proc serve(peer: TcpConnection, resumed: Bool, scenario: Scenario, marker: Str, followup: Bool) -> Result[Str] {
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
    if scenario in [Denied, Invalid] { assert marker not in body as Str }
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
    let projection = json.encode({model: request.model, stream: request.stream, effort: request.reasoning_effort, resumed})?
    return Ok(projection) when scenario == Cancel
    peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
    let read = if scenario == Invalid { READ.replace("\\\"note.txt\\\"", with: "17") } else { READ }
    peer.send(bytes.from_text(if scenario != Conversation and !followup { read } else { RESPONSE }))
    return Ok(projection)
  }
}

proc exercise(binary: Path, scenario: Scenario, entry: Path? = null) -> Result[List[Str], Error] {
  var evidence = []
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let tool = scenario in [Allowed, Denied, Invalid]
    let rule = if scenario == Denied { "deny" } else { "allow" }
    let note = home / "note.txt"
    let marker = random.bytes(16)?.hex()
    if tool { note.write(marker) }
    let settings = {permission: {read: {"note.txt": rule}}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (home / ".fx").mkdir()
    (home / ".fx/settings.json").write(json.encode(settings)?)
    let prefix: List[Str] = if entry == null { [] } else {
      sandbox(entry, home, note, listener.port, scenario in [Denied, Invalid])?
    }
    if scenario == Unknown {
      let reject = cd (home) {
        run.capture --text --timeout=5s env -i HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin $binary @prefix nonexistent-xfx-command
      }?
      assert reject.status.exited_with(1) and reject.stdout.is_empty() and !reject.stderr.is_empty()
      assert listener.accept(timeout: 0ms) is Err(.Timeout {..})
      return Ok([json.encode({exit_code: reject.status.shell_code()?, diagnostic: !reject.stderr.is_empty()})?])
    }
    if scenario == Cancel {
      let program = f"{binary}"
      let command = process.command_argv(program, [program, @prefix, "ask", "--json", "--provider", "omlx", "--model", "local-model", "--effort", "low", "--config", "max_agent_steps=2", "--", "say hello"], cwd: home, env_clear: true, env: {HOME: f"{home}", TMPDIR: f"{home}", PATH: "/usr/bin:/bin:/usr/sbin:/sbin", FX_TEST_SKIP_ONBOARDING: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0"})
      let child = process.spawn_duplex(command, 10s)?
      let pid = child.pid
      child.close_stdin()
      let peer = listener.accept(timeout: 5s)?
      let _ = serve(peer, false, scenario, marker, false)?
      process.kill(pid, signal: "INT")
      assert child.read_stdout(1, timeout: 3s)? == null
      let status = wait child?
      assert status.shell_code()? == 130
      assert process.kill_group(pid, signal: "0") is Err(_)
      assert listener.accept(timeout: 0ms) is Err(.Timeout {..})
      return Ok([json.encode({interrupted: status.shell_code()?})?])
    }
    var session = null
    for _ in range(if tool { 1 } else { 2 }) {
      let previous = session
      let flags = if previous == null { ["--", "say hello"] } else { ["--resume", previous, "--", "continue"] }
      let results = [true, false] |> par-map(jobs: 2) { |server|
        if server {
          let wire = serve(listener.accept(timeout: 8s)?, previous != null, scenario, marker, false)?
          if tool { let _ = serve(listener.accept(timeout: 8s)?, false, scenario, marker, true)? }
          {session: "", proof: wire}
        } else {
          let start = time.monotonic()?
          let result = cd (home) {
            run.capture --text --timeout=12s env -i HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin FX_TEST_SKIP_ONBOARDING=1 FX_AUTO_UPGRADE=0 FX_SOUND=0 $binary @prefix ask --json --provider omlx --model local-model --effort low --config max_agent_steps=2 @flags
          }?
          let label = if tool { rule } else if previous == null { "ask" } else { "resume" }
          eprint f"{label} ns through receipt and exit {time.monotonic()? - start}"
          if scenario in [Denied, Invalid] {
            assert marker not in result.stdout and marker not in result.stderr
          }
          assert result.status.ok, result.stderr
          let receipt = json.decode(result.stdout)?.require(Receipt)?
          assert receipt.exit_code == 0 and receipt.model == "local-model"
          assert receipt.final_output == "local reply" and !receipt.session_id.is_empty()
          assert receipt.usage.input_tokens == 12 and receipt.usage.output_tokens == 3
          if tool {
            assert receipt.tool_calls.len() == 1
            let call = receipt.tool_calls[0]
            assert call.call_id == "call-local" and call.name == "read_file"
            if scenario == Invalid { assert call.arguments.path == 17 } else { assert call.arguments.path == "note.txt" }
            assert call.status == (if scenario == Allowed { "success" } else { "error" })
            verify_read(call.result.text, scenario, marker)
          } else {
            assert receipt.tool_calls.is_empty()
          }
          assert previous == null or previous == receipt.session_id
          let proof = json.encode({model: receipt.model, output: receipt.final_output, code: receipt.exit_code, usage: receipt.usage, calls: [c.status for c in receipt.tool_calls], resumed: previous != null})?
          {session: receipt.session_id, proof}
        }
      } |> collect()
      assert listener.accept(timeout: 0ms) is Err(.Timeout {..})
      session = results[1].session
      evidence += [results[1].proof]
      if scenario == Conversation and previous == null { evidence += [results[0].proof] }
      if tool { assert note.read_text()? == marker }
    }
  }
  Ok(evidence)
}

## Exercise saved turns and explicit read permissions in separate private homes.
export proc ask(binary: Path) {
  let _ = exercise(binary, Conversation)?
  let _ = exercise(binary, Allowed)?
  let _ = exercise(binary, Denied)?
}

## Run every admitted vertical observation against an executable or a sandboxed source entry.
export proc vertical(binary: Path, entry: Path? = null) -> Result[List[Str], Error] {
  let rows = collect {
    for scenario in [Conversation, Allowed, Denied, Invalid, Cancel, Unknown] {
      yield @exercise(binary, scenario, entry)?
    }
  }
  Ok(rows)
}

## Restrict fixture execution to the chosen runtime, private state and one listener.
export proc sandbox(entry: Path, home: Path, note: Path, port: Int, forbid: Bool) -> Result[List[Str], Error] {
  let policy = r"""(version 1)(deny default)
(import "system.sb")
(allow process-exec (literal (param "runtime")))
(deny process-fork (with send-signal SIGKILL))
(allow sysctl-read file-read-metadata mach-lookup file-map-executable)
(allow file-read* (literal (param "runtime")) (literal (param "project")))
(allow file-read* (subpath "/usr/lib") (subpath "/System") (subpath "/dev") (subpath "/private/etc") (subpath (param "source")) (subpath (param "home")))
(allow file-write* (subpath (param "state")) (literal "/dev/null"))
(deny file-write* (literal (param "note")) (with send-signal SIGKILL))
(allow network-outbound (remote tcp (param "endpoint")))"""
  let root = entry.parent()
  let runtime = applet.current_exe()?
  let restriction = if forbid { "(deny file-read* (literal (param \"note\")) (with send-signal SIGKILL))" } else { "" }
  ["-D", f"project={root.parent().parent()}/xsht-config.ini", "-D", f"endpoint=localhost:{port}", "-D", f"runtime={runtime}", "-D", f"home={home}", "-D", f"source={root}", "-D", f"state={home}/.fx", "-D", f"note={note}", "-p", policy + restriction, f"{runtime}", f"{entry}", "--"]
}
