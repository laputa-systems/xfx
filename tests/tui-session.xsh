use json

const READ_SSE = r"""data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call-local","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":null}]}

data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]

"""

const REPLY_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"local reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

type Message = {role: Str, content: Str}
type SystemMessage = {role: Str, content: Str}
type ToolMessage = {role: Str, tool_call_id: Str, content: Str}
type Request = {model: Str, stream: Bool, reasoning_effort: Str, messages: List[Any]}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  assert body.len() == sizes[0]
  Ok(body.utf8() ?? "")
}

proc read_until(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  loop {
    return Ok(text) when text.find(needle) != null
    assert left > 0, f"timed out waiting for {needle}; got {text[-600..]}"
    left -= 1
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when ready.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      text += part.utf8() ?? ""
    }
  }
}

proc serve_editor(listener: TcpListener, home: Path) {
  let first = listener.accept(timeout: 25s)?
  let request = read_request(first)?
  let messages = json.decode(request)?.require(Request)?.messages
  assert messages[-1].require(Message)?.content == "hello edited"
  first.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  first.send(bytes.from_text(REPLY_SSE))
  let _ = first.close()
  (home / "requests.txt").write_atomic("1")
  Ok(())
}

proc serve_session(listener: TcpListener, home: Path, expected = "hello") {
  let first = listener.accept(timeout: 25s)?
  let request_one = read_request(first)?
  let first_messages = json.decode(request_one)?.require(Request)?.messages
  let first_system = first_messages[0].require(SystemMessage)?
  assert first_system.role == "system"
  assert "Trusted marker" in first_system.content
  assert "Workspace marker" in first_system.content
  assert "untrusted project content" in first_system.content
  assert "Explicit-only skills" in first_system.content
  assert "- manual: manual helper" in first_system.content
  assert "MANUAL BODY SECRET" not in first_system.content
  assert first_messages[-1].require(Message)?.content == expected
  first.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  first.send(bytes.from_text(READ_SSE))
  let _ = first.close()
  (home / "requests.txt").write_atomic("1")
  let second = listener.accept(timeout: 25s)?
  let request_two = read_request(second)?
  let second_messages = json.decode(request_two)?.require(Request)?.messages
  assert second_messages[0].require(SystemMessage)?.role == "system"
  let tool = second_messages[-1].require(ToolMessage)?
  assert tool.role == "tool" and tool.tool_call_id == "call-local"
  assert tool.content.find("note.txt") != null
  second.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  second.send(bytes.from_text(REPLY_SSE))
  let _ = second.close()
  (home / "requests.txt").write_atomic("2")
  Ok(())
}

proc drive_session(master: Int, replica: Int, tty_name: Str, home: Path, runtime: Path, root: Path, modules: Str) {
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  (home / "report.xsh").write("let a = unix.tty_attrs(0)?\nprint f\"raw={a.raw} echo={a.echo}\"\n")
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low 2>{home}/child.err"
  let report = f"env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' '{runtime}' '{home}/report.xsh' > '{home}/tty.txt' 2>&1"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'; {report}"])
  let child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var ready_tries = 0
  while text.find("ready") == null and ready_tries < 150 {
    ready_tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) { text += chunk.utf8() ?? "" }
    }
  }
  assert text.find("ready") != null, f"no ready frame after 15s; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  let _ = unix.write_fd(master, bytes.from_text("hello\r"))?
  text = read_until(master, text, "allow read note.txt? [y/n]", 100)?
  let _ = unix.write_fd(master, bytes.from_text("y"))?
  text = read_until(master, text, "end_turn", 200)?
  assert text.find("local reply") != null
  assert text.find("in 12 out 3") != null
  assert text.find("> hello") != null
  let _ = unix.write_fd(master, bytes.from_text("\u{3}"))?
  text = read_until(master, text, "\u{1b}[?1049l", 100)?
  var exited = false
  var tries = 0
  while !exited and tries < 200 {
    tries += 1
    let events = unix.reap_child_events()?.collect()
    for event in events {
      if event.pid == child.pid {
        assert event.status.exited_with(0)
        exited = true
      }
    }
    if !exited { time.sleep(10ms) }
  }
  assert exited
  assert (home / "status.txt").read_text()? == "tui=0\n"
  assert (home / "tty.txt").read_text()? == "raw=false echo=true\n"
  Ok(())
}

test tui_session_prompt_permission_and_restore {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    (home / ".fx").mkdir()
    (home / "work").mkdir()
    (home / ".agents/instructions").mkdir()
    (home / ".agents/instructions/AGENTS.md").write("Trusted marker: follow the contract.")
    (home / "work/AGENTS.md").write("Workspace marker: project notes.")
    (home / ".agents/skills/manual").mkdir()
    (home / ".agents/skills/manual/SKILL.md").write("---\nname: manual\ndescription: manual helper\ndisable-model-invocation: true\n---\n\nMANUAL BODY SECRET\n")
    (home / "work/note.txt").write("secret note")
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {read: {"note.txt": "ask"}}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (home / ".fx/settings.json").write(json.encode(settings)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_session(listener, home)
        "listen"
      } else {
        drive_session(pty.master, pty.replica, pty.name, home, runtime, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    var sessions = 0
    var log_text = ""
    for entry in fs.children(home / ".fx/sessions/v2", ordered: true)? {
      sessions += 1
      log_text = (entry.path / "log.jsonl").read_text()?
    }
    assert sessions == 1
    assert "Trusted marker" not in log_text
    assert "\"system\"" not in log_text
    assert "Workspace marker" not in log_text
  }
}

proc drive_editor_session(master: Int, replica: Int, tty_name: Str, home: Path, runtime: Path, root: Path, modules: Str) {
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  (home / "report.xsh").write("let a = unix.tty_attrs(0)?\nprint f\"raw={a.raw} echo={a.echo}\"\n")
  let editor = home / "editor.sh"
  editor.write("#!/bin/sh\nstty -a > \"$HOME/editor-stty.txt\" 2>&1\nprintf '%s edited\\n' \"$(cat \"$1\")\" > \"$1\"\n", mode: 0o755)
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' VISUAL='{editor}' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low 2>{home}/child.err"
  let report = f"env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' '{runtime}' '{home}/report.xsh' > '{home}/tty.txt' 2>&1"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'; {report}"])
  let child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var ready_tries = 0
  while text.find("ready") == null and ready_tries < 150 {
    ready_tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) { text += chunk.utf8() ?? "" }
    }
  }
  assert text.find("ready") != null, f"no ready frame after 15s; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  let _ = unix.write_fd(master, bytes.from_text("hello"))?
  let _ = unix.write_fd(master, bytes.from_text("\u{7}"))?
  text = read_until(master, text, "> hello edited", 300)?
  let cooked = (home / "editor-stty.txt").read_text()?
  assert " icanon" in cooked and "-icanon" not in cooked, f"editor did not run on a cooked terminal: {cooked}"
  assert " echo " in cooked or "\techo" in cooked or "lflags:" in cooked, f"stty output missing: {cooked}"
  let _ = unix.write_fd(master, bytes.from_text("\r"))?
  text = read_until(master, text, "end_turn", 300)?
  assert text.find("local reply") != null
  assert text.find("in 12 out 3") != null
  assert text.find("> hello edited") != null
  let _ = unix.write_fd(master, bytes.from_text("\u{3}"))?
  let _ = read_until(master, "", "\u{1b}[?1049l", 100)?
  var exited = false
  var tries = 0
  while !exited and tries < 600 {
    tries += 1
    let events = unix.reap_child_events()?.collect()
    for event in events {
      if event.pid == child.pid {
        assert event.status.exited_with(0)
        exited = true
      }
    }
    if !exited { time.sleep(10ms) }
  }
  assert exited
  assert (home / "status.txt").read_text()? == "tui=0\n"
  assert (home / "tty.txt").read_text()? == "raw=false echo=true\n"
  Ok(())
}

test tui_session_external_editor_round_trip {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    (home / ".fx").mkdir()
    (home / "work").mkdir()
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "deny"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (home / ".fx/settings.json").write(json.encode(settings)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_editor(listener, home)
        "listen"
      } else {
        drive_editor_session(pty.master, pty.replica, pty.name, home, runtime, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
  }
}
