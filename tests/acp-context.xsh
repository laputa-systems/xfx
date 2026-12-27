##! ACP composes profile-home instructions and skills into the request system prompt.

use json

const REPLY_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"local reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

type Message = {role: Str, content: Str}
type Request = {messages: List[Any]}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc reply_ok(peer: TcpConnection) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(REPLY_SSE))
  let _ = peer.close()
}

proc serve_prompt(listener: TcpListener, home: Path, with_context: Bool) {
  let peer = listener.accept(timeout: 25s)?
  let request = read_request(peer)?
  let messages = json.decode(request)?.require(Request)?.messages
  if with_context {
    let system = messages[0].require(Message)?
    assert system.role == "system", f"first message role {system.role}"
    assert "Trusted profile marker" in system.content, system.content
    assert "Workspace marker" in system.content, system.content
    assert "untrusted project content" in system.content, system.content
    assert "Skills available for automatic selection" in system.content, system.content
    assert "- auto-skill: automatic helper" in system.content, system.content
    assert "Explicit-only skills" in system.content, system.content
    assert "- manual-skill: explicit helper" in system.content, system.content
    assert "AUTO SECRET BODY" not in system.content, system.content
    assert "MANUAL SECRET BODY" not in system.content, system.content
    assert messages[-1].require(Message)?.content == "hello"
  } else {
    assert messages.len() == 1, f"unexpected messages {messages.len()}"
    assert messages[0].require(Message)?.role == "user"
    assert messages[0].require(Message)?.content == "hello"
  }
  reply_ok(peer)
  (home / "served.txt").write_atomic("1")
  Ok(())
}

proc write_line(child: ProcessHandle, value: Map[Any]) {
  let text = json.encode(value)? + "\n"
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 10s)?
    rest = rest.slice(count)
  }
}

proc await_id(child: ProcessHandle, wanted: Int) -> Result[Map[Any], Error] {
  loop {
    guard let line = child.read_stdout_line(65536, timeout: 20s)? else { fail "acp stdout closed" }
    let message = json.decode(line as Str)?.require(Map[Any])?
    if "id" in message {
      let id = message.get("id")?.require(Int)?
      return Ok(message) when id == wanted
    }
  }
}

proc rpc(child: ProcessHandle, id: Int, method: Str, params: Map[Any]) -> Result[Map[Any], Error] {
  write_line(child, {jsonrpc: "2.0", id: id, method: method, params: params})
  let message = await_id(child, id)?
  let error_value = message.get("error") ?? null
  fail f"rpc error {method}: {json.encode(error_value)?}" when error_value != null
  message.get("result")?.require()?
}

proc drive_ask(root: Path, home: Path, work: Path, runtime: Path, modules: Str) {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
  let _ = rpc(child, 1, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}})?
  let created = rpc(child, 2, "session/new", {cwd: f"{work}", mcpServers: []})?
  let id = created.get("sessionId")?.require(Str)?
  let done = rpc(child, 3, "session/prompt", {sessionId: id, prompt: [{type: "text", text: "hello"}]})?
  assert done.get("stopReason")? == "end_turn"
  child.close_stdin()
  let status = wait child?
  assert status.exited_with(0)
}

proc write_settings(root: Path, home: Path, work: Path, port: Int, modules: Str) {
  (home / ".fx").mkdir()
  work.mkdir()
  (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let settings = {permission: {"*": "deny"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
  (home / ".fx/settings.json").write(json.encode(settings)?)
}

proc write_skill(dir: Path, id: Str, description: Str, explicit: Bool, body: Str) {
  dir.mkdir()
  let flag = if explicit { "disable-model-invocation: true\n" } else { "" }
  (dir / "SKILL.md").write(f"---\nname: {id}\ndescription: {description}\n{flag}---\n\n{body}\n")
}

test acp_profile_context_reaches_the_system_prompt {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    let listener = net.listen("127.0.0.1", 0)?
    write_settings(root, home, work, listener.port, modules)
    let profile = home / ".fx"
    let instructions = profile / ".agents/instructions"
    instructions.mkdir()
    (instructions / "AGENTS.md").write("Trusted profile marker: follow the contract.\n")
    write_skill(profile / ".agents/skills/auto-skill", "auto-skill", "automatic helper", false, "AUTO SECRET BODY")
    write_skill(profile / ".agents/skills/manual-skill", "manual-skill", "explicit helper", true, "MANUAL SECRET BODY")
    (work / "AGENTS.md").write("Workspace marker: project guidance.\n")
    let outcome = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_prompt(listener, home, true)
        "listen"
      } else {
        drive_ask(root, home, work, runtime, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcome and "drive" in outcome
  }
}

test acp_without_profile_context_sends_no_system_message {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    let listener = net.listen("127.0.0.1", 0)?
    write_settings(root, home, work, listener.port, modules)
    let outcome = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_prompt(listener, home, false)
        "listen"
      } else {
        drive_ask(root, home, work, runtime, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcome and "drive" in outcome
  }
}
