##! Interactive permission modes: FX full-access default, --ask/--auto, /permissions and Shift+Tab.

use bytes
use config.identity
use fs
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use session.store
use time
use unix
use tui.input as input

type ToolCall = {id: Str, name: Str, arguments: Str}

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

proc last_frame(text: Str) -> Str {
  let parts = text.split(separator: "\u{1b}[?25l\u{1b}[2J")
  strip_ansi(parts[-1])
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

proc tool_names(request: Map[Any]) -> Result[List[Str], Error] {
  let rows = request.get("tools")?.require(List[Any])?
  let names: List[Str] = collect {
    for item in rows {
      let fields = item.require(Map[Any])?
      let function_value = fields.get("function")?.require(Map[Any])?
      yield function_value.get("name")?.require(Str)?
    }
  }
  Ok(names)
}

proc messages_of(request: Map[Any]) -> Result[List[Any], Error] {
  request.get("messages")?.require()?
}

proc content_at(messages: List[Any], index: Int) -> Result[Str, Error] {
  let fields = messages[index].require(Map[Any])?
  Ok(fields.get("content")?.require(Str) ?? "")
}

proc last_content(messages: List[Any]) -> Result[Str, Error] {
  content_at(messages, messages.len() - 1)
}

proc system_text(request: Map[Any]) -> Result[Str, Error] {
  let messages = messages_of(request)?
  content_at(messages, 0)
}

proc full_access_tools() -> List[Str] {
  ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent", "ask_user_question"]
}

proc classifier_reply(decision: Str) -> Result[Str, Error] {
  sse([
    {id: "chat-classifier", model: "local-model", choices: [{index: 0, delta: {tool_calls: [{index: 0, id: "permission_decision_1", type: "function", function: {name: "permission_decision", arguments: json.encode({risk: "low", decision: decision, rationale: "test fixture"})?}}]}, finish_reason: null}]},
    {id: "chat-classifier", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]},
  ])
}

proc stencil_settings(port: Int) -> Map[Any] {
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  {
    permission: {"*": "deny", read: "allow", edit: "allow", shell: "ask", bash: "ask", terminal: "ask", subagent: "deny", toolbox: "deny", web_fetch: "deny", web_search: "deny"},
    tools: ["read_file", "write_file", "edit_file", "shell"],
    provider: "omlx",
    auto_upgrade: false,
    providers: {omlx: provider},
    models: {omlx: "local-model"},
  }
}

proc settings_with(port: Int, permission_map: Map[Any], tools: List[Str]) -> Map[Any] {
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  {permission: permission_map, tools: tools, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
}

proc write_fixture_files(home: Path, root: Path, modules: Str, settings: Map[Any]) {
  (home / ".fx").mkdir()
  (home / "work").mkdir()
  (home / ".agents/instructions").mkdir()
  (home / ".agents/instructions/AGENTS.md").write("Trusted marker: follow the contract.")
  (home / "work/note.txt").write("secret note")
  (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
  (home / ".fx/settings.json").write(json.encode(settings)?)
  Ok(())
}

proc launch_command(runtime: Path, root: Path, home: Path, modules: Str, tui_args: Str) -> Command {
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui {tui_args} 2>{home}/child.err"
  process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
}

proc read_ready(master: Int, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = ""
  var tail = b""
  var tries = 0
  while !has(text, needle) and tries < attempts {
    tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert has(text, needle), f"no {needle} frame after {attempts} polls; text={strip_ansi(text)[-800..]}"
  Ok(text)
}

proc wait_exit(home: Path) {
  wait until (home / "status.txt").exists() ?? false within 20s every 10ms
  assert (home / "status.txt").exists() ?? false, f"tui launch did not exit; err={(home / "child.err").read_text() ?? "none"}"
  let status = (home / "status.txt").read_text()?
  assert status == "tui=0\n", f"unexpected exit {status}; err={(home / "child.err").read_text() ?? "none"}"
  Ok(())
}

proc leave_tui(master: Int, text: Str) {
  # the first Ctrl+C arms the exit cue; the second exits and restores the terminal
  let _ = unix.write_fd(master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(master, text, "\u{1b}[<u", 300)?
  Ok(())
}

test permission_modes_parse_and_decide {
  assert pmode.mode_of("ask") == pmode.Ask
  assert pmode.mode_of("ASK") == pmode.Ask
  assert pmode.mode_of("auto") == pmode.Auto
  assert pmode.mode_of("full-access") == pmode.FullAccess
  assert pmode.mode_of("Full Access") == pmode.FullAccess
  assert pmode.mode_of(" yolo ") == pmode.FullAccess
  assert pmode.mode_of("full") == null and pmode.mode_of("danger") == null
  assert pmode.mode_name(pmode.Ask) == "ask" and pmode.mode_name(pmode.Auto) == "auto" and pmode.mode_name(pmode.FullAccess) == "full-access"
  assert pmode.mode_label(pmode.Ask) == "ask" and pmode.mode_label(pmode.Auto) == "auto" and pmode.mode_label(pmode.FullAccess) == "full access"
  assert pmode.mode_cycle(pmode.Ask) == .Auto and pmode.mode_cycle(pmode.Auto) == .FullAccess and pmode.mode_cycle(pmode.FullAccess) == .Ask

  let configured: Map[Any] = {"*": "deny", read: "allow", shell: "ask", edit: "deny"}
  assert permission.decide_mode(pmode.Ask, configured, "read", "note.txt") == .Allow
  assert permission.decide_mode(pmode.Ask, configured, "shell", null) == .Ask
  assert permission.decide_mode(pmode.Ask, configured, "edit", "note.txt") == .Deny
  assert permission.decide_mode(pmode.Ask, configured, "toolbox", null) == .Deny
  assert permission.decide_mode(pmode.FullAccess, configured, "shell", null) == .Allow
  assert permission.decide_mode(pmode.FullAccess, configured, "edit", "note.txt") == .Allow
  assert permission.decide_mode(pmode.FullAccess, configured, "toolbox", null) == .Allow
  assert permission.decide_mode(pmode.FullAccess, configured, "mcp_mail_send", null) == .Allow
  let empty: Map[Any] = {}
  assert permission.decide_mode(pmode.Ask, empty, "read", "note.txt") == .Deny
  assert permission.decide_mode(pmode.Ask, empty, "shell", null) == .Deny
  assert permission.decide_mode(pmode.Auto, empty, "read", "note.txt") == .Allow
  assert permission.decide_mode(pmode.Auto, empty, "edit", "note.txt") == .Allow
  assert permission.decide_mode(pmode.Auto, empty, "shell", null) == .Ask
  assert permission.decide_mode(pmode.Auto, empty, "mcp_mail_send", null) == .Ask
  assert permission.decide_mode(pmode.Auto, configured, "shell", null) == .Ask
  assert permission.decide_mode(pmode.Auto, configured, "edit", "note.txt") == .Deny
  assert permission.decide_mode(pmode.Auto, configured, "read", "note.txt") == .Allow
  let mapped_read: Map[Any] = {read: {"note.txt": "ask"}}
  assert permission.decide_mode(pmode.Auto, mapped_read, "read", "note.txt") == .Ask
  assert permission.decide_mode(pmode.FullAccess, mapped_read, "read", "note.txt") == .Allow

  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let settings = stencil_settings(9)
    (fx_home / "settings.json").write(json.encode(settings)?)
    let defaulted = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui"]) } ?? { fail f"unexpected ({.message})" }
    assert defaulted.permission_mode == .FullAccess
    let asked = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui", "--ask"]) } ?? { fail f"unexpected ({.message})" }
    assert asked.permission_mode == .Ask
    let auto = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui", "--auto"]) } ?? { fail f"unexpected ({.message})" }
    assert auto.permission_mode == .Auto
    let full = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui", "--full-access"]) } ?? { fail f"unexpected ({.message})" }
    assert full.permission_mode == .FullAccess
    let yolo = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui", "--yolo"]) } ?? { fail f"unexpected ({.message})" }
    assert yolo.permission_mode == .FullAccess
    let named = env ({FX_HOME: f"{fx_home}"}) { identity.parse_tui(["tui", "--permission-mode", "auto"]) } ?? { fail f"unexpected ({.message})" }
    assert named.permission_mode == .Auto
    let acp = env ({FX_HOME: f"{fx_home}"}) { identity.parse_acp(["acp"]) } ?? { fail f"unexpected ({.message})" }
    assert acp.permission_mode == .Ask
    let headless = env ({FX_HOME: f"{fx_home}"}) { identity.parse(["ask", "--no-save", "--", "hi"]) } ?? { fail f"unexpected ({.message})" }
    assert headless.permission_mode == .Ask
    assert headless.tools == ["read_file", "write_file", "edit_file", "shell"]
  }
}

type Peer = {conn: TcpConnection, body: Str}

# Accept the next loopback request; a session-title request (FX asks for the title
# alongside the first turn, and the parity request carries the title instructions and
# adds 2 input tokens) is answered wherever it arrives and never returned.
proc accept_request(listener: TcpListener, wait_time: Duration) -> Result[Peer, Error] {
  loop {
    let peer = listener.accept(timeout: wait_time)?
    let body = read_request(peer)?
    if "Generate a short title" in body {
      assert "Reply with only the title" in body
      answer(peer, final_sse("", 2, 0)?)
      continue
    }
    return Ok(Peer(conn: peer, body:))
  }
}

proc serve_default_full_access(listener: TcpListener) {
  # Turn one: edit, shell, MCP through toolbox and a subagent, all without a prompt.
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == [@full_access_tools(), "mcp_mail_send"]
  let system = system_text(request_one)?
  assert "<toolbox>" in system and "mail (1 tools): mcp_mail_send" in system
  let messages_one = messages_of(request_one)?
  assert last_content(messages_one)? == "do work"
  let write_call = ToolCall(id: "call-edit", name: "write_file", arguments: json.encode({path: "note.txt", content: "edited by full access\n"})?)
  let shell_call = ToolCall(id: "call-shell", name: "shell", arguments: json.encode({action: "run", command: "printf shell-ok > shell.txt"})?)
  let toolbox_call = ToolCall(id: "call-toolbox", name: "toolbox", arguments: json.encode({run: "mcp_mail_send", arguments: {text: "hi"}})?)
  let subagent_call = ToolCall(id: "call-subagent", name: "subagent", arguments: json.encode({action: "spawn", prompt: "child task"})?)
  answer(first.conn, tool_sse([write_call, shell_call, toolbox_call, subagent_call], 7, 3)?)

  # The subagent child inherits full access and runs with the leaf tools.
  let child_peer = accept_request(listener, 90s)?
  let child_request: Map[Any] = json.decode(child_peer.body)?.require()?
  assert tool_names(child_request)? == ["read_file", "write_file", "edit_file", "shell"]
  assert last_content(messages_of(child_request)?)? == "child task"
  answer(child_peer.conn, final_sse("child reply", 5, 2)?)

  let second = accept_request(listener, 90s)?
  let parent_after: Map[Any] = json.decode(second.body)?.require()?
  assert tool_names(parent_after)? == [@full_access_tools(), "mcp_mail_send"]
  let results_after = messages_of(parent_after)?
  assert results_after.len() == 7
  let edit_result = content_at(results_after, 3)?
  assert "wrote note.txt" in edit_result, edit_result
  let shell_result = content_at(results_after, 4)?
  assert "\"exit_code\":0" in shell_result, shell_result
  let toolbox_result = content_at(results_after, 5)?
  assert "MAIL:hi" in toolbox_result, toolbox_result
  let subagent_result = content_at(results_after, 6)?
  assert "\"status\":\"completed\"" in subagent_result and "child reply" in subagent_result, subagent_result
  answer(second.conn, final_sse("all done", 6, 2)?)

  # Turn two in the same session: another shell action with no prompt.
  let third = accept_request(listener, 90s)?
  let request_two: Map[Any] = json.decode(third.body)?.require()?
  assert tool_names(request_two)? == [@full_access_tools(), "mcp_mail_send"]
  assert last_content(messages_of(request_two)?)? == "again"
  let again_call = ToolCall(id: "call-again", name: "shell", arguments: json.encode({action: "run", command: "printf again > again.txt"})?)
  answer(third.conn, tool_sse([again_call], 4, 2)?)
  let fourth = accept_request(listener, 90s)?
  let after_again: Map[Any] = json.decode(fourth.body)?.require()?
  assert "\"exit_code\":0" in last_content(messages_of(after_again)?)?
  answer(fourth.conn, final_sse("second done", 5, 1)?)

  # A resumed launch of the same session is full access again.
  let fifth = accept_request(listener, 90s)?
  let request_three: Map[Any] = json.decode(fifth.body)?.require()?
  assert tool_names(request_three)? == [@full_access_tools(), "mcp_mail_send"]
  assert last_content(messages_of(request_three)?)? == "resume work"
  let resume_call = ToolCall(id: "call-resume", name: "shell", arguments: json.encode({action: "run", command: "printf resumed > resumed.txt"})?)
  answer(fifth.conn, tool_sse([resume_call], 3, 1)?)
  let sixth = accept_request(listener, 90s)?
  let after_resume: Map[Any] = json.decode(sixth.body)?.require()?
  assert "\"exit_code\":0" in last_content(messages_of(after_resume)?)?
  answer(sixth.conn, final_sse("resumed done", 4, 1)?)
  Ok(())
}

proc drive_default_full_access(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "full access · local-model · ?/131k", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("do work\r"))?
  text = read_until(pty.master, text, "in15 · ↓5", 600)?
  assert has(text, "all done")
  assert !has(text, "[y/n]"), f"full access prompted: {text[-800..]}"
  assert (home / "work/note.txt").read_text()? == "edited by full access\n"
  assert (home / "work/shell.txt").read_text()? == "shell-ok"
  assert (home / "mail.started").exists() ?? false
  let _ = unix.write_fd(pty.master, bytes.from_text("again\r"))?
  text = read_until(pty.master, text, "in24 · ↓8", 600)?
  assert has(text, "second done")
  assert !has(text, "[y/n]")
  assert (home / "work/again.txt").read_text()? == "again"
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

proc drive_resumed_full_access(home: Path, runtime: Path, root: Path, modules: Str, parent_id: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, f"--resume {parent_id} --provider omlx --model local-model --effort low"), tty: pty.name)?
  var restored = read_ready(pty.master, "full access · local-model · ?/131k", 400)?
  # The restored transcript is larger than a live one, so its statusline can arrive in a
  # later read than the readiness needle; wait for the usage totals it carries.
  restored = read_until(pty.master, restored, "in24 · ↓8", 150)?
  assert has(restored, "in24 · ↓8")
  assert has(restored, "┃ do work")
  let _ = unix.write_fd(pty.master, bytes.from_text("resume work\r"))?
  restored = read_until(pty.master, restored, "in31 · ↓10", 600)?
  assert has(restored, "resumed done")
  assert !has(restored, "[y/n]")
  assert (home / "work/resumed.txt").read_text()? == "resumed"
  leave_tui(pty.master, restored)
  wait_exit(home)
  Ok(())
}

test tui_defaults_to_full_access_tools_and_no_prompts {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    # The stencil launcher's shared settings: shell ask, subagent and toolbox deny, four tools.
    write_fixture_files(home, root, modules, stencil_settings(port))
    let fixture = root / "dev/mcp-mail-fixture.xsh"
    let mcp = {mcp: {mail: {command: f"{runtime}", args: [f"{fixture}", "2025-11-25", f"{home}/mail.started"]}}}
    (home / ".fx/mcp.json").write(json.encode(mcp)?, mode: 0o600)
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_default_full_access(listener)
        "served"
      } else {
        drive_default_full_access(home, runtime, root, modules)
        let sessions = fs.children(home / ".fx/sessions/v2", ordered: true)?.collect()
        assert sessions.len() == 2
        let parent_id = [entry.name for entry in sessions if !((entry.path / "child.json").exists() ?? false)][0]
        let log_text = (home / ".fx" / f"sessions/v2/{parent_id}/log.jsonl").read_text()?
        assert "full-access" not in log_text and "full_access" not in log_text and "permission_mode" not in log_text
        assert "\"kind\":\"turn_committed\"" in log_text
        let _ = (home / "status.txt").remove()
        drive_resumed_full_access(home, runtime, root, modules, parent_id)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}

proc serve_ask_mode(listener: TcpListener) {
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "shell", "ask_user_question"]
  let read_call = ToolCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)
  let write_call = ToolCall(id: "call-write", name: "write_file", arguments: json.encode({path: "denied.txt", content: "never"})?)
  let shell_call = ToolCall(id: "call-shell", name: "shell", arguments: json.encode({action: "run", command: "printf denied > denied.txt"})?)
  answer(first.conn, tool_sse([read_call, write_call, shell_call], 7, 3)?)
  let second = accept_request(listener, 90s)?
  let after: Map[Any] = json.decode(second.body)?.require()?
  let results = messages_of(after)?
  assert "secret note" in content_at(results, 3)?
  assert "tool_permission_denied" in content_at(results, 4)?
  assert "tool_permission_denied" in content_at(results, 5)?
  answer(second.conn, final_sse("ask one done", 6, 2)?)
  let third = accept_request(listener, 90s)?
  let request_two: Map[Any] = json.decode(third.body)?.require()?
  assert last_content(messages_of(request_two)?)? == "second"
  let allowed_call = ToolCall(id: "call-allowed", name: "shell", arguments: json.encode({action: "run", command: "printf allowed > allowed.txt"})?)
  answer(third.conn, tool_sse([allowed_call], 4, 2)?)
  let fourth = accept_request(listener, 90s)?
  let after_allowed: Map[Any] = json.decode(fourth.body)?.require()?
  assert "\"exit_code\":0" in last_content(messages_of(after_allowed)?)?
  answer(fourth.conn, final_sse("ask two done", 5, 1)?)
  Ok(())
}

proc drive_ask_mode(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--ask --provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "ask · local-model · ?/131k · auto80%", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("first\r"))?
  text = read_until(pty.master, text, "Permission needed · Choose one", 600)?
  let _ = unix.write_fd(pty.master, bytes.from_text("n"))?
  text = read_until(pty.master, text, "in15 · ↓5", 600)?
  assert has(text, "ask one done")
  assert (home / "work/denied.txt").exists()? == false
  let _ = unix.write_fd(pty.master, bytes.from_text("second\r"))?
  let second_text = read_until(pty.master, "", "Permission needed · Choose one", 600)?
  let _ = unix.write_fd(pty.master, bytes.from_text("y"))?
  text = read_until(pty.master, second_text, "in24 · ↓8", 600)?
  assert has(text, "ask two done")
  assert (home / "work/allowed.txt").read_text()? == "allowed"
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_ask_mode_follows_settings_and_prompts {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    write_fixture_files(home, root, modules, settings_with(port, {read: "allow", edit: "deny", shell: "ask"}, ["read_file", "write_file", "shell"]))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_ask_mode(listener)
        "served"
      } else {
        drive_ask_mode(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}

proc serve_auto_mode(listener: TcpListener) {
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "edit_file", "shell", "ask_user_question"]
  let read_call = ToolCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)
  let edit_call = ToolCall(id: "call-edit", name: "edit_file", arguments: json.encode({path: "note.txt", old_string: "secret note", new_string: "auto edited"})?)
  let write_call = ToolCall(id: "call-write", name: "write_file", arguments: json.encode({path: "auto.txt", content: "auto write"})?)
  let shell_call = ToolCall(id: "call-shell", name: "shell", arguments: json.encode({action: "run", command: "printf auto > auto-run.txt"})?)
  answer(first.conn, tool_sse([read_call, edit_call, write_call, shell_call], 7, 3)?)
  # Auto mode asks the safety review about the shell call before prompting; a caution holds it.
  let reviewer = accept_request(listener, 90s)?
  let review_request: Map[Any] = json.decode(reviewer.body)?.require()?
  assert tool_names(review_request)? == ["permission_decision"]
  answer(reviewer.conn, classifier_reply("caution")?)
  let second = accept_request(listener, 90s)?
  let after: Map[Any] = json.decode(second.body)?.require()?
  let results = messages_of(after)?
  assert "secret note" in content_at(results, 3)?
  assert "edited note.txt" in content_at(results, 4)?
  assert "wrote auto.txt" in content_at(results, 5)?
  assert "tool_permission_denied" in content_at(results, 6)?
  answer(second.conn, final_sse("auto done", 6, 2)?)
  Ok(())
}

proc drive_auto_mode(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--auto --provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "auto · local-model · ?/131k · auto80%", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("auto work\r"))?
  text = read_until(pty.master, text, "Permission needed · Choose one", 600)?
  let _ = unix.write_fd(pty.master, bytes.from_text("n"))?
  text = read_until(pty.master, text, "in15 · ↓5", 600)?
  assert has(text, "auto done")
  assert (home / "work/note.txt").read_text()? == "auto edited"
  assert (home / "work/auto.txt").read_text()? == "auto write"
  assert (home / "work/auto-run.txt").exists()? == false
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_auto_mode_follows_fx_defaults {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let empty_policy: Map[Any] = {}
    write_fixture_files(home, root, modules, settings_with(port, empty_policy, ["read_file", "write_file", "edit_file", "shell"]))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_auto_mode(listener)
        "served"
      } else {
        drive_auto_mode(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}

proc serve_permissions_switch(listener: TcpListener) {
  # Turn one under the default full access.
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == full_access_tools()
  let one_call = ToolCall(id: "call-one", name: "shell", arguments: json.encode({action: "run", command: "printf one > one.txt"})?)
  answer(first.conn, tool_sse([one_call], 7, 3)?)
  let second = accept_request(listener, 90s)?
  let after_one: Map[Any] = json.decode(second.body)?.require()?
  assert "\"exit_code\":0" in last_content(messages_of(after_one)?)?
  answer(second.conn, final_sse("one done", 6, 2)?)

  # Turn two after `/permissions ask`: the configured settings tools and rules apply.
  let third = accept_request(listener, 90s)?
  let request_two: Map[Any] = json.decode(third.body)?.require()?
  assert tool_names(request_two)? == ["read_file", "write_file", "edit_file", "shell", "ask_user_question"]
  let read_call = ToolCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)
  let shell_call = ToolCall(id: "call-two", name: "shell", arguments: json.encode({action: "run", command: "printf two > two.txt"})?)
  answer(third.conn, tool_sse([read_call, shell_call], 4, 2)?)
  let fourth = accept_request(listener, 90s)?
  let after_two: Map[Any] = json.decode(fourth.body)?.require()?
  let results_two = messages_of(after_two)?
  assert "secret note" in content_at(results_two, results_two.len() - 2)?
  assert "tool_permission_denied" in last_content(results_two)?
  answer(fourth.conn, final_sse("two done", 5, 1)?)

  # Turn three after `/permissions yolo`: full access again, no prompt.
  let fifth = accept_request(listener, 90s)?
  let request_three: Map[Any] = json.decode(fifth.body)?.require()?
  assert tool_names(request_three)? == full_access_tools()
  let three_call = ToolCall(id: "call-three", name: "shell", arguments: json.encode({action: "run", command: "printf three > three.txt"})?)
  answer(fifth.conn, tool_sse([three_call], 4, 2)?)
  let sixth = accept_request(listener, 90s)?
  let after_three: Map[Any] = json.decode(sixth.body)?.require()?
  assert "\"exit_code\":0" in last_content(messages_of(after_three)?)?
  answer(sixth.conn, final_sse("three done", 5, 1)?)
  Ok(())
}

proc drive_permissions_switch(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "full access · local-model · ?/131k", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("first\r"))?
  text = read_until(pty.master, text, "in15 · ↓5", 600)?
  assert (home / "work/one.txt").read_text()? == "one"
  assert !has(text, "[y/n]")

  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions\r"))?
  text = read_until(pty.master, text, "Configured rules", 400)?
  # The panel's last rows may arrive in a later pty read than the first ones.
  text = read_until(pty.master, text, "Change mode", 400)?
  assert has(text, "  Mode                full access")
  assert has(text, "  Change mode         /permissions ask, auto, full-access, or reset")

  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}"))?
  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions ask\r"))?
  text = read_until(pty.master, text, "permissions: mode set to ask", 400)?
  text = read_until(pty.master, text, "ask · local-model · 0k/131k 0% · CH? · auto80% · in15 · ↓5 · cost?", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("second\r"))?
  text = read_until(pty.master, text, "Permission needed · Choose one", 600)?
  let _ = unix.write_fd(pty.master, bytes.from_text("n"))?
  text = read_until(pty.master, text, "in24 · ↓8", 600)?
  assert (home / "work/two.txt").exists()? == false

  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions bad\r"))?
  let usage_text = read_until(pty.master, "", "usage: /permissions [ask|auto|full-access|reset]", 400)?
  assert "usage: /permissions [ask|auto|full-access|reset]" in usage_text

  # /permissions yolo switches to full access, whose danger note takes the statusline row
  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions yolo\r"))?
  text = read_until(pty.master, text, "full access · local-model · 0k/131k 0% · CH? · auto80% · in24 · ↓8 · cost?", 400)?
  assert has(text, "Full access enabled: fx permission checks disabled")
  let _ = unix.write_fd(pty.master, bytes.from_text("third\r"))?
  text = read_until(pty.master, text, "in33 · ↓11", 600)?
  assert (home / "work/three.txt").read_text()? == "three"
  assert last_frame(text).find("[y/n]") == null

  # Shift+Tab cycles full access -> ask -> auto -> full access.
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}[Z"))?
  text = read_until(pty.master, text, "ask · local-model · 0k/131k 0% · CH? · auto80% · in33 · ↓11 · cost?", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}[Z"))?
  text = read_until(pty.master, text, "auto · local-model · 0k/131k 0% · CH? · auto80% · in33 · ↓11 · cost?", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}[Z"))?
  text = read_until(pty.master, text, "full access · local-model · 0k/131k 0% · CH? · auto80% · in33 · ↓11 · cost?", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions auto\r"))?
  text = read_until(pty.master, text, "auto · local-model · 0k/131k 0% · CH? · auto80% · in33 · ↓11 · cost?", 400)?
  let _ = unix.write_fd(pty.master, bytes.from_text("/permissions reset\r"))?
  text = read_until(pty.master, text, "permissions reset to ask", 400)?
  text = read_until(pty.master, text, "ask · local-model · 0k/131k 0% · CH? · auto80% · in33 · ↓11 · cost?", 400)?

  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_permissions_command_and_shift_tab_switch_modes {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    write_fixture_files(home, root, modules, stencil_settings(port))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_permissions_switch(listener)
        "served"
      } else {
        drive_permissions_switch(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}

proc serve_headless_shell(listener: TcpListener) {
  let first = listener.accept(timeout: 60s)?
  let request_one: Map[Any] = json.decode(read_request(first)?)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "edit_file", "shell"]
  let shell_call = ToolCall(id: "call-shell", name: "shell", arguments: json.encode({action: "run", command: "printf headless > headless.txt"})?)
  answer(first, tool_sse([shell_call], 7, 3)?)
  let second = listener.accept(timeout: 60s)?
  let after: Map[Any] = json.decode(read_request(second)?)?.require()?
  assert "tool_permission_denied" in last_content(messages_of(after)?)?
  answer(second, final_sse("headless done", 6, 2)?)
  Ok(())
}

proc drive_headless_ask(home: Path, work: Path, runtime: Path, root: Path, modules: Str) {
  let command = f"cd '{work}' && env -i HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' ask --no-save --json --provider omlx --model local-model --effort low -- 'headless shell'"
  let result = run.capture --text --timeout=60s sh -c $command
  let finished = result?
  assert finished.status.ok, finished.stderr
  let receipt = json.decode(finished.stdout)?.require(Map[Any])?
  assert receipt.get("output")? == "headless done"
  let calls = receipt.get("tool_calls")?.require(List[Any])?
  assert calls.len() == 1
  let text = calls[0].require(Map[Any])?.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
  assert "tool_permission_denied" in text, text
  assert (work / "headless.txt").exists()? == false
  Ok(())
}

test headless_ask_keeps_configured_permissions {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    # The stencil launcher's shared settings: shell ask, subagent and toolbox deny, four tools.
    write_fixture_files(home, root, modules, stencil_settings(port))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_headless_shell(listener)
        "served"
      } else {
        drive_headless_ask(home, home / "work", runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}

proc run_tui_cli(runtime: Path, root: Path, modules: Str, home: Path, rest: List[Str]) -> Result[Map[Any], Error] {
  let argv = collect {
    yield f"{runtime}"
    yield f"{root}/src/main.xsh"
    yield "--"
    yield @rest
  }
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let command = f"cd '{home}/work' && env -i {env} " + [f"'{item}'" for item in argv].join(" ")
  let result = run.capture --text --timeout=30s sh -c $command
  let finished = result?
  Ok({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})
}

test tui_help_lists_permission_mode_flags {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (home / "work").mkdir()
    (fx_home / "settings.json").write(json.encode(stencil_settings(9))?)
    let help = run_tui_cli(runtime, root, modules, home, ["tui", "--help"])?
    assert help.get("exit")? == 0, json.encode(help)?
    let stdout = help.get("stdout")?.require(Str) ?? ""
    assert "--ask  ask mode:" in stdout
    assert "--auto  auto mode:" in stdout
    assert "--full-access  full-access mode (the default):" in stdout
    assert "--yolo  older name for --full-access" in stdout
    assert "--permission-mode MODE  ask, auto or full-access" in stdout
    assert "/permissions [ask|auto|full-access|reset]" in stdout
    assert "tui starts in full access" in stdout
    let base = ["tui", "--provider", "omlx", "--model", "local-model"]
    let bad = run_tui_cli(runtime, root, modules, home, [@base, "--permission-mode", "danger"])?
    assert bad.get("exit")? == 2 and "unknown permission mode" in (bad.get("stderr")?.require(Str) ?? "")
    let conflict = run_tui_cli(runtime, root, modules, home, [@base, "--ask", "--auto"])?
    assert conflict.get("exit")? == 2 and "conflicting permission mode options" in (conflict.get("stderr")?.require(Str) ?? "")
    let both = run_tui_cli(runtime, root, modules, home, [@base, "--yolo", "--full-access"])?
    assert both.get("exit")? == 2 and "conflicting permission mode options" in (both.get("stderr")?.require(Str) ?? "")
    let ask_flag = run_tui_cli(runtime, root, modules, home, ["ask", "--ask", "--", "hi"])?
    assert ask_flag.get("exit")? == 2 and "unknown ask option" in (ask_flag.get("stderr")?.require(Str) ?? "")
    let acp_flag = run_tui_cli(runtime, root, modules, home, ["acp", "--ask"])?
    assert acp_flag.get("exit")? == 2 and "unknown acp option" in (acp_flag.get("stderr")?.require(Str) ?? "")
  }
}
