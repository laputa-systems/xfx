use json
use session.store
use tui.screen
use tui.input as input

const READ_SSE = r"""data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call-local","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"note.txt\"}"}}]},"finish_reason":null}]}

data: {"id":"chat-tool","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: [DONE]

"""

const REPLY_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"local reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":12,"completion_tokens":3,"total_tokens":15}}

data: [DONE]

"""

const TITLE_SSE = r"""data: {"id":"chat-title","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-title","model":"local-model","choices":[],"usage":{"prompt_tokens":2,"completion_tokens":0,"total_tokens":2}}

data: [DONE]

"""

const RESUMED_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"resumed reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":9,"completion_tokens":2,"total_tokens":11}}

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

type Peer = {conn: TcpConnection, body: Str}

proc answer_sse(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

# Accept the next loopback request; a session-title request is answered transparently
# wherever it arrives (FX asks for the title alongside the first turn) and never returned.
proc accept_request(listener: TcpListener, wait_time: Duration) -> Result[Peer, Error] {
  loop {
    let peer = listener.accept(timeout: wait_time)?
    let body = read_request(peer)?
    if "Generate a short title" in body {
      assert "Reply with only the title" in body
      answer_sse(peer, TITLE_SSE)
      continue
    }
    return Ok(Peer(conn: peer, body:))
  }
}

proc strip_ansi(text: Str) -> Str {
  var out = ""
  var index = 0
  let total = text.count_chars()
  loop {
    break when index >= total
    let ch = text[index..index + 1]
    if ch == "\u{1b}" {
      let next = if index + 1 < total { text[index + 1..index + 2] } else { "" }
      if next == "[" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          index += 1
          let code = c.ord() ?? 0
          break when code >= 64 and code <= 126
        }
        continue
      }
      if next == "]" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          if c == "\u{7}" {
            index += 1
            break
          }
          if c == "\u{1b}" and index + 1 < total and text[index + 1..index + 2] == "\\" {
            index += 2
            break
          }
          index += 1
        }
        continue
      }
      index += 2
      continue
    }
    out += ch
    index += 1
  }
  out
}

proc has(text: Str, needle: Str) -> Bool {
  text.find(needle) != null or strip_ansi(text).find(needle) != null
}

proc read_until(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when has(text, needle)
    assert left > 0, f"timed out waiting for {needle}; got {text[-600..]}"
    left -= 1
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when ready.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      let split = input.utf8_split(bytes.concat([tail, part]))
      text += split.text
      tail = split.rest
    }
  }
}

proc serve_editor(listener: TcpListener, home: Path) {
  let first = accept_request(listener, 25s)?
  let request = first.body
  let messages = json.decode(request)?.require(Request)?.messages
  assert messages[-1].require(Message)?.content == "hello edited"
  answer_sse(first.conn, REPLY_SSE)
  (home / "requests.txt").write_atomic("1")
  Ok(())
}

proc serve_session(listener: TcpListener, home: Path, expected = "hello") {
  let first = accept_request(listener, 25s)?
  let request_one = first.body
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
  answer_sse(first.conn, READ_SSE)
  (home / "requests.txt").write_atomic("1")
  let second = accept_request(listener, 25s)?
  let request_two = second.body
  let second_messages = json.decode(request_two)?.require(Request)?.messages
  assert second_messages[0].require(SystemMessage)?.role == "system"
  let tool = second_messages[-1].require(ToolMessage)?
  assert tool.role == "tool" and tool.tool_call_id == "call-local"
  assert tool.content.find("note.txt") != null
  answer_sse(second.conn, REPLY_SSE)
  (home / "requests.txt").write_atomic("2")
  Ok(())
}

proc drive_session(master: Int, replica: Int, tty_name: Str, home: Path, runtime: Path, root: Path, modules: Str) {
  # wide enough that the statusline shows session usage (full access in the second launch)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  (home / "report.xsh").write("let a = unix.tty_attrs(0)?\nprint f\"raw={a.raw} echo={a.echo}\"\n")
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --ask --provider omlx --model local-model --effort low 2>{home}/child.err"
  let report = f"env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' '{runtime}' '{home}/report.xsh' > '{home}/tty.txt' 2>&1"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'; {report}"])
  let child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var tail = b""
  var ready_tries = 0
  while text.find("Run /help for commands") == null and ready_tries < 150 {
    ready_tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert has(text, "ask · local-model · ?/131k · auto80%"), f"no ask statusline after 15s; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  let _ = unix.write_fd(master, bytes.from_text("hello\r"))?
  text = read_until(master, text, "Permission needed · Choose one", 100)?
  assert has(text, "Would you like to allow read?")
  assert has(text, "note.txt")
  let _ = unix.write_fd(master, bytes.from_text("y"))?
  # Turn usage 12/3 plus the title request's 2 input tokens.
  text = read_until(master, text, "in14 · ↓3", 200)?
  assert has(text, "local reply")
  assert has(text, "┃ hello")
  let _ = unix.write_fd(master, bytes.from_text("\u{3}\u{3}"))?
  text = read_until(master, text, "\u{1b}[<u", 100)?
  var tries = 0
  while tries < 1000 {
    tries += 1
    let restored = (home / "tty.txt").read_text() ?? { |_| "" }
    break when "raw=false echo=true" in restored
    time.sleep(10ms)
  }
  assert tries < 1000, "tui child did not exit or restore the terminal"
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
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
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
  var tail = b""
  var ready_tries = 0
  while text.find("Run /help for commands") == null and ready_tries < 150 {
    ready_tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert has(text, "Run /help for commands"), f"no welcome frame after 15s; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  let _ = unix.write_fd(master, bytes.from_text("hello"))?
  let _ = unix.write_fd(master, bytes.from_text("\u{7}"))?
  text = read_until(master, text, "┃ hello edited", 300)?
  let cooked = (home / "editor-stty.txt").read_text()?
  assert " icanon" in cooked and "-icanon" not in cooked, f"editor did not run on a cooked terminal: {cooked}"
  assert " echo " in cooked or "\techo" in cooked or "lflags:" in cooked, f"stty output missing: {cooked}"
  let _ = unix.write_fd(master, bytes.from_text("\r"))?
  # Turn usage 12/3 plus the title request's 2 input tokens.
  text = read_until(master, text, "in14 · ↓3", 300)?
  assert has(text, "local reply")
  assert has(text, "┃ hello edited")
  let _ = unix.write_fd(master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(master, "", "\u{1b}[<u", 100)?
  var tries = 0
  while tries < 1000 {
    tries += 1
    let restored = (home / "tty.txt").read_text() ?? { |_| "" }
    break when "raw=false echo=true" in restored
    time.sleep(10ms)
  }
  assert tries < 1000, "tui child did not exit or restore the terminal"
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

type CliResult = {exit: Int, stdout: Str, stderr: Str}

proc serve_resume_two_launches(listener: TcpListener) {
  let first = accept_request(listener, 40s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  let messages_one = request_one.get("messages")?.require(List[Any])?
  assert messages_one.len() == 2
  assert messages_one[0].require(Map[Any])?.get("role")? == "system"
  assert messages_one[1].require(Map[Any])?.get("content")? == "hello"
  answer_sse(first.conn, READ_SSE)

  let second = accept_request(listener, 40s)?
  let request_two: Map[Any] = json.decode(second.body)?.require()?
  let messages_two = request_two.get("messages")?.require(List[Any])?
  assert messages_two.len() == 4
  let roles_two = [row.require(Map[Any])?.get("role")?.require(Str)? for row in messages_two]
  assert roles_two == ["system", "user", "assistant", "tool"]
  let tool_two = messages_two[-1].require(Map[Any])?
  assert tool_two.get("role")? == "tool" and tool_two.get("tool_call_id")? == "call-local"
  assert "note.txt" in tool_two.get("content")?.require(Str)?
  answer_sse(second.conn, REPLY_SSE)

  # FX asks for the title alongside the first turn; accept_request answered it.
  let third = accept_request(listener, 40s)?
  let request_three: Map[Any] = json.decode(third.body)?.require()?
  let messages_three = request_three.get("messages")?.require(List[Any])?
  assert messages_three.len() == 6
  let roles = [row.require(Map[Any])?.get("role")?.require(Str)? for row in messages_three]
  assert roles == ["system", "user", "assistant", "tool", "assistant", "user"]
  assert messages_three[1].require(Map[Any])?.get("content")? == "hello"
  let call_row = messages_three[2].require(Map[Any])?
  let tool_calls = call_row.get("tool_calls")?.require(List[Any])?
  assert tool_calls.len() == 1
  let tool_call = tool_calls[0].require(Map[Any])?
  assert tool_call.get("id")? == "call-local"
  assert tool_call.get("function")?.require(Map[Any])?.get("name")? == "read_file"
  let tool_result = messages_three[3].require(Map[Any])?
  assert tool_result.get("tool_call_id")? == "call-local"
  assert "note.txt" in tool_result.get("content")?.require(Str)?
  assert messages_three[4].require(Map[Any])?.get("content")? == "local reply"
  assert messages_three[5].require(Map[Any])?.get("content")? == "again"
  answer_sse(third.conn, RESUMED_SSE)
  Ok(())
}

proc drive_resume_launches(home: Path, work: Path, runtime: Path, root: Path, modules: Str) {
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let base_tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low"
  let pty_one = unix.open_pty()?
  defer unix.close_fd(pty_one.master)
  defer unix.close_fd(pty_one.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty_one.replica)?
  let first_command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {base_tui} 2>{home}/child1.err; echo tui=$? > '{home}/status1.txt'"])
  let _first = unix.spawn_with_tty(first_command, tty: pty_one.name)?
  var text = ""
  var tail = b""
  var tries = 0
  while text.find("Run /help for commands") == null and tries < 200 {
    tries += 1
    let ready = unix.poll_fd(pty_one.master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(pty_one.master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert has(text, "Run /help for commands"), f"no welcome frame; text={text}; err={(home / "child1.err").read_text() ?? "none"}"
  let _ = unix.write_fd(pty_one.master, bytes.from_text("hello\r"))?
  # The title request adds 2 input tokens after the first committed turn.
  text = read_until(pty_one.master, text, "in14 · ↓3", 300)?
  assert has(text, "local reply")
  let _ = unix.write_fd(pty_one.master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(pty_one.master, text, "\u{1b}[<u", 200)?
  var waited = 0
  while waited < 2000 {
    waited += 1
    break when (home / "status1.txt").exists() ?? false
    time.sleep(10ms)
  }
  assert (home / "status1.txt").read_text()? == "tui=0\n"

  let sessions = fs.children(home / ".fx/sessions/v2", ordered: true)?.collect()
  assert sessions.len() == 1
  let session_id = sessions[0].name
  let pty_two = unix.open_pty()?
  defer unix.close_fd(pty_two.master)
  defer unix.close_fd(pty_two.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty_two.replica)?
  let second_command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {base_tui} --resume {session_id} 2>{home}/child2.err; echo tui=$? > '{home}/status2.txt'"])
  let _second = unix.spawn_with_tty(second_command, tty: pty_two.name)?
  var restored = ""
  var restored_tail = b""
  var restored_tries = 0
  while (restored.find("┃ hello") == null or restored.find("in14 · ↓3") == null) and restored_tries < 200 {
    restored_tries += 1
    let ready = unix.poll_fd(pty_two.master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(pty_two.master, 65536) {
        let split = input.utf8_split(bytes.concat([restored_tail, chunk]))
        restored += split.text
        restored_tail = split.rest
      }
    }
  }
  assert has(restored, "┃ hello"), f"restored history missing; text={restored}; err={(home / "child2.err").read_text() ?? "none"}"
  assert has(restored, "local reply")
  # Restored history renders FX's tool-group rows, not the older ToolStart/ToolEnd lines.
  assert has(restored, "● Read note.txt")
  assert has(restored, "in14 · ↓3")
  assert has(restored, "session resumed: hello")
  assert !has(restored, "Run /help for commands")
  let _ = unix.write_fd(pty_two.master, bytes.from_text("again\r"))?
  restored = read_until(pty_two.master, restored, "in23 · ↓5", 300)?
  assert has(restored, "resumed reply")
  let _ = unix.write_fd(pty_two.master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(pty_two.master, restored, "\u{1b}[<u", 200)?
  var waited_two = 0
  while waited_two < 2000 {
    waited_two += 1
    break when (home / "status2.txt").exists() ?? false
    time.sleep(10ms)
  }
  assert (home / "status2.txt").read_text()? == "tui=0\n"
  Ok(())
}

test tui_session_resumes_committed_session_in_a_new_launch {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    (work / "note.txt").write("secret note")
    (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_resume_two_launches(listener)
        "listen"
      } else {
        drive_resume_launches(home, work, runtime, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    let sessions = fs.children(fx_home / "sessions/v2", ordered: true)?.collect()
    assert sessions.len() == 1
    let session_id = sessions[0].name
    assert rx"^[0-9a-f]{32}$".matches(session_id)
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let records = [json.decode(line)?.require(Map[Any])? for line in log_text.trim().lines()]
    let kinds = [record.get("kind")?.require(Str)? for record in records]
    assert kinds == ["session_created", "turn_pending", "effect_pending", "turn_pending", "turn_committed", "turn_pending", "turn_committed"]
    let first_usage = records[4].get("usage")?.require(List[Any])?
    assert first_usage.len() == 2
    assert first_usage[1].require(Map[Any])?.get("prompt_tokens")? == 12
    assert first_usage[1].require(Map[Any])?.get("output_tokens")? == 3
    let second_usage = records[6].get("usage")?.require(List[Any])?
    assert second_usage.len() == 1
    assert second_usage[0].require(Map[Any])?.get("prompt_tokens")? == 9
    assert second_usage[0].require(Map[Any])?.get("output_tokens")? == 2
    assert second_usage[0].require(Map[Any])?.get("input_tokens")? == 9
    let observe_command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' observe --json --session {session_id} --store '{fx_home}'"
    let observed = run.capture --text --timeout=30s sh -c $observe_command
    let finished = observed?
    assert finished.status.ok, finished.stderr
    let doc: Map[Any] = json.decode(finished.stdout)?.require()?
    assert doc.get("schema")? == "session.observe/v1"
    let session = doc.get("session")?.require(Map[Any])?
    assert session.get("id")? == session_id and session.get("provenance")? == "legacy"
    assert session.get("workspace")?.require(Map[Any])?.get("cwd")? == f"{work}"
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 6
    let first = entries[0].require(Map[Any])?
    assert first.get("role")? == "user" and first.get("text")? == "hello" and first.get("committed")? == true
    let call = entries[1].require(Map[Any])?
    assert call.get("kind")? == "tool_call" and call.get("tool")? == "read_file" and call.get("call_id")? == "call-local"
    let result = entries[2].require(Map[Any])?
    assert result.get("kind")? == "tool_result" and result.get("call_id")? == "call-local"
    assert "note.txt" in result.get("text")?.require(Str)?
    assert entries[3].require(Map[Any])?.get("text")? == "local reply"
    assert entries[4].require(Map[Any])?.get("text")? == "again"
    assert entries[5].require(Map[Any])?.get("text")? == "resumed reply"
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 3
    assert usage[1].require(Map[Any])?.get("prompt_tokens")? == 12
    assert usage[1].require(Map[Any])?.get("output_tokens")? == 3
    assert usage[2].require(Map[Any])?.get("prompt_tokens")? == 9
    assert usage[2].require(Map[Any])?.get("output_tokens")? == 2
  }
}

proc run_tui_cli(runtime: Path, root: Path, modules: Str, home: Path, work: Path, fx_home: Path, rest: List[Str]) -> Result[CliResult, Error] {
  let argv = collect {
    yield f"{runtime}"
    yield f"{root}/src/main.xsh"
    yield "--"
    yield @rest
  }
  let quoted = [item.replace("'", with: "'\"'\"'") for item in argv]
  let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' " + [f"'{item}'" for item in quoted].join(" ")
  let result = run.capture --text --timeout=30s sh -c $command
  let finished = result?
  Ok({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})
}

test tui_session_resume_refuses_unusable_sessions {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    let other = home / "other"
    work.mkdir()
    other.mkdir()
    (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    (other / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: "http://127.0.0.1:9/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let foreign_id = "11111111111111111111111111111111"
    let foreign = store.begin(fx_home, f"{other}", foreign_id, "omlx", "local-model", false)?
    store.pending(foreign, [{role: "user", content: "foreign prompt"}])
    store.finish(foreign, [{role: "user", content: "foreign prompt"}, {role: "assistant", content: "foreign reply"}])
    let foreign_log = fx_home / f"sessions/v2/{foreign_id}/log.jsonl"
    let foreign_text = foreign_log.read_text()?
    let pending_id = "22222222222222222222222222222222"
    let pending = store.begin(fx_home, f"{work}", pending_id, "omlx", "local-model", false)?
    store.pending(pending, [{role: "user", content: "pending prompt"}])
    let pending_log = fx_home / f"sessions/v2/{pending_id}/log.jsonl"
    let pending_text = pending_log.read_text()?
    let unknown_id = "33333333333333333333333333333333"
    let base = ["tui", "--provider", "omlx", "--model", "local-model"]
    let help = run_tui_cli(runtime, root, modules, home, work, fx_home, ["tui", "--help"])?
    assert help.exit == 0, help.stderr
    assert "--resume ID  resume a committed session in this workspace" in help.stdout
    let bad = run_tui_cli(runtime, root, modules, home, work, fx_home, [@base, "--resume", "not-a-session-id"])?
    assert bad.exit == 2 and "invalid --resume session id" in bad.stderr
    let unknown = run_tui_cli(runtime, root, modules, home, work, fx_home, [@base, "--resume", unknown_id])?
    assert unknown.exit == 1 and "not found" in unknown.stderr
    let pending_run = run_tui_cli(runtime, root, modules, home, work, fx_home, [@base, "--resume", pending_id])?
    assert pending_run.exit == 1 and "unavailable, invalid or interrupted session" in pending_run.stderr
    let foreign_run = run_tui_cli(runtime, root, modules, home, work, fx_home, [@base, "--resume", foreign_id])?
    assert foreign_run.exit == 1 and "unavailable, invalid or interrupted session" in foreign_run.stderr
    assert pending_log.read_text()? == pending_text
    assert foreign_log.read_text()? == foreign_text
    let names = [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)?]
    assert names == [foreign_id, pending_id]
    let unknown_dir = fx_home / f"sessions/v2/{unknown_id}"
    assert !unknown_dir.exists()?
  }
}

test tui_store_committed_reports_history_and_usage {
  tempdir dir {
    let id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "omlx", "local-model", false)?
    store.pending(s, [{role: "user", content: "first"}])
    let rows: List[Any] = [{prompt_tokens: 7, output_tokens: 3}, {prompt_tokens: 12, output_tokens: 3}]
    let messages: List[Any] = [{role: "user", content: "first"}, {role: "assistant", content: "reply"}]
    store.finish(s, messages, rows)
    let reopened = store.begin(dir, workspace, id, "omlx", "local-model", true)?
    let found = store.committed(reopened)?
    assert found.history.len() == 2
    assert found.inputs == 19 and found.outputs == 6
    let state = screen.restore([screen.Prompt("first"), screen.Reply("reply")], screen.Usage(inputs: found.inputs, outputs: found.outputs, context: 0))
    assert !state.busy and state.entries == [screen.Prompt("first"), screen.Reply("reply")]
    assert state.usage == screen.Usage(inputs: 19, outputs: 6, context: 0)
    assert store.history(reopened)?.len() == 2
  }
}
