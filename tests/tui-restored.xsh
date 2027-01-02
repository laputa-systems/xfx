##! Restored session history: stored turn messages project into FX's tool groups, and a
##! resumed TUI launch renders the groups, failed calls and markdown replies FX shows.

use bytes
use fs
use json
use net
use process
use time
use tui.commands
use tui.input as input
use tui.screen
use tui.story
use tui.style
use tui.view
use unix

proc tool_call(id: Str, name: Str, arguments: Map[Any]) -> Any {
  {id: id, type: "function", function: {name: name, arguments: json.encode(arguments) ?? ""}}
}

proc call_message(calls: List[Any]) -> Any {
  {role: "assistant", content: "", tool_calls: calls}
}

proc tool_message(id: Str, content: Str) -> Any {
  {role: "tool", tool_call_id: id, content: content}
}

proc shell_body(code: Int, stdout: Str, stderr: Str) -> Str {
  json.encode({exit_code: code, signal: null, stdout: stdout, stderr: stderr, truncated: false}) ?? "{}"
}

proc read_body(path: Str, line: Str) -> Str {
  f"<path>{path}</path>\n<content>\n1\t{line}\n</content>"
}

proc read_missing_body() -> Str {
  json.encode({error: {type: "tool_read_error", reason: "file_not_found", message: "read_file could not find the requested file"}}) ?? "{}"
}

test tui_restored_tool_groups_match_the_live_projection {
  let messages: List[Any] = [
    {role: "user", content: "update note.txt and check it"},
    {role: "assistant", content: "I will edit note.txt and check it.", tool_calls: [tool_call("w1", "write_file", {path: "note.txt", content: "hello\nworld\n"})]},
    tool_message("w1", "wrote note.txt (12 bytes)"),
    call_message([tool_call("e1", "edit_file", {path: "note.txt", old_string: "world", new_string: "fx world\nsecond line"})]),
    tool_message("e1", "edited note.txt"),
    call_message([tool_call("sh1", "shell", {action: "run", command: "wc -l note.txt && cat note.txt"})]),
    tool_message("sh1", shell_body(0, "3 note.txt\n", "")),
    {role: "assistant", content: "CODING_TURN_DONE"},
  ]
  let entries = story.history_entries(messages)
  assert entries.len() == 4
  assert entries[0] == screen.Prompt("update note.txt and check it")
  assert entries[1] == screen.Reply("I will edit note.txt and check it.")
  assert entries[3] == screen.Reply("CODING_TURN_DONE")
  let calls = story.history_calls(messages)
  assert calls.len() == 3
  assert [call.status for call in calls] == ["completed", "completed", "completed"]
  let new_string = (calls[1].arguments.get("new_string") ?? null).require(Str) ?? ""
  assert new_string == "fx world\nsecond line"
  # Consecutive steps without a reply between them form one group, as live turns show.
  match entries[2] {
    screen.ToolGroup(group) => { assert group == calls }
    else => { fail "expected one tool group" }
  }
  let rows = story.group_rows(calls, 100, "/ws", commands.default_palette())
  assert [style.row_text(row) for row in rows] == [
    "● Edited a file, ran a command ✓",
    "├ Edited note.txt +4/-1 · 2 changes",
    "└ Ran wc, cat",
  ]
  assert story.recap(calls) == "1 file changed +4 -1 · ran 1 command · "
}

test tui_restored_status_and_failed_rows_come_from_stored_results {
  assert story.stored_status("shell", shell_body(0, "", "")) == "completed"
  assert story.stored_status("shell", shell_body(3, "out-line", "err-line\n")) == "error"
  assert story.stored_status("shell", json.encode({error: {type: "tool_shell_error", reason: "timeout", message: "slow"}}) ?? "") == "error"
  assert story.stored_status("read_file", read_body("note.txt", "hi")) == "completed"
  assert story.stored_status("read_file", read_missing_body()) == "error"
  assert story.stored_status("write_file", "wrote note.txt (3 bytes)") == "completed"
  assert story.stored_status("edit_file", "edited note.txt") == "completed"
  assert story.stored_status("edit_file", json.encode({error: {type: "tool_edit_error", reason: "old_string_missing", message: "missing"}}) ?? "") == "error"

  let messages: List[Any] = [
    {role: "user", content: "inspect note.txt then run a failing command"},
    call_message([tool_call("r1", "read_file", {path: "note.txt"})]),
    tool_message("r1", read_body("note.txt", "hi")),
    {role: "assistant", content: "Reading done.", tool_calls: [tool_call("fail1", "shell", {action: "run", command: "printf out-line; printf err-line >&2; exit 3"}), tool_call("read1", "read_file", {path: "missing.txt"})]},
    tool_message("fail1", shell_body(3, "out-line", "err-line\n")),
    tool_message("read1", read_missing_body()),
  ]
  let entries = story.history_entries(messages)
  assert entries.len() == 4
  assert entries[0] == screen.Prompt("inspect note.txt then run a failing command")
  assert entries[2] == screen.Reply("Reading done.")
  let calls = story.history_calls(messages)
  assert [call.status for call in calls] == ["completed", "error", "error"]
  # A lone read is its own row and the two failures share a group.
  match entries[1] {
    screen.ToolGroup(group) => { assert group.len() == 1 and group[0].name == "read_file" }
    else => { fail "expected the read row group" }
  }
  match entries[3] {
    screen.ToolGroup(group) => { assert group.len() == 2 }
    else => { fail "expected the failed group" }
  }
  let palette = commands.default_palette()
  assert [style.row_text(row) for row in story.group_rows([calls[0]], 100, "", palette)] == ["● Read note.txt"]
  assert [style.row_text(row) for row in story.group_rows([calls[1], calls[2]], 100, "", palette)] == [
    "● Ran a command ✗",
    "├ Exited 3 printf · out-lineerr-line",
    "└ Couldn't read missing.txt · Path not found: missing.txt",
  ]
  assert story.recap(calls) == "Ran 1 command · "
}

test tui_restored_replies_render_markdown_and_skip_questions {
  let messages: List[Any] = [
    {role: "user", content: "one"},
    call_message([tool_call("a", "read_file", {path: "note.txt"})]),
    tool_message("a", read_body("note.txt", "hi")),
    {role: "assistant", content: "middle", tool_calls: [tool_call("q1", "ask_user_question", {questions: []})]},
    tool_message("q1", "answered"),
    call_message([tool_call("b", "shell", {action: "run", command: "printf hi"})]),
    tool_message("b", shell_body(0, "hi", "")),
    {role: "assistant", content: "SECOND **TURN** DONE"},
  ]
  let entries = story.history_entries(messages)
  assert entries.len() == 5
  assert entries[0] == screen.Prompt("one")
  assert entries[2] == screen.Reply("middle")
  assert entries[4] == screen.Reply("SECOND **TURN** DONE")
  # ask_user_question is not part of the tool story, and an unanswered call is left out.
  assert story.history_calls(messages).len() == 2
  let orphan = story.history_entries([{role: "assistant", content: "", tool_calls: [tool_call("x", "shell", {action: "run", command: "echo"})]}])
  assert orphan.len() == 0
  # Restored replies render through the Markdown renderer: the bold markers become styling.
  let restored = screen.restore(entries, screen.Usage(inputs: 0, outputs: 0, context: 0))
  let rows = view.transcript(restored, 100, commands.default_palette(), "")
  let texts = [style.row_text(row) for row in rows]
  assert "  SECOND TURN DONE" in texts
  assert !("  SECOND **TURN** DONE" in texts)
  var bold_turn = false
  for row in rows {
    if style.row_text(row) == "  SECOND TURN DONE" {
      for span in row {
        if span.text == "TURN" and span.style.bold { bold_turn = true }
      }
    }
  }
  assert bold_turn
}

type RequestPeer = {conn: TcpConnection, body: Str}
type SeedCall = {id: Str, name: Str, arguments: Str}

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

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc tool_sse(calls: List[SeedCall], usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(calls.len()) {
      let call = calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      yield {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
    }
    yield {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield {id: "chat-tool", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}}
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

# Accept the next loopback request; a session-title request is answered transparently
# and never returned.
proc accept_request(listener: TcpListener, wait_time: Duration) -> Result[RequestPeer, Error] {
  loop {
    let peer = listener.accept(timeout: wait_time)?
    let body = read_request(peer)?
    if "Generate a short title" in body {
      answer(peer, final_sse("", 2, 0)?)
      continue
    }
    return Ok(RequestPeer(conn: peer, body:))
  }
}

proc messages_of(request: Map[Any]) -> Result[List[Any], Error] {
  request.get("messages")?.require()?
}

proc last_content(messages: List[Any]) -> Result[Str, Error] {
  let fields = messages[-1].require(Map[Any])?
  Ok(fields.get("content")?.require(Str) ?? "")
}

proc serve_seed_turn(listener: TcpListener) {
  let first = accept_request(listener, 120s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert last_content(messages_of(request_one)?)? == "fix note.txt"
  let read_call = SeedCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)
  let edit_call = SeedCall(id: "call-edit", name: "edit_file", arguments: json.encode({path: "note.txt", old_string: "secret note", new_string: "edited note"})?)
  answer(first.conn, tool_sse([read_call, edit_call], 5, 4)?)
  let second = accept_request(listener, 120s)?
  let request_two: Map[Any] = json.decode(second.body)?.require()?
  # Headless ask sends no system message: prompt, assistant tool calls and both results.
  assert messages_of(request_two)?.len() == 4
  let shell_call = SeedCall(id: "call-fail", name: "shell", arguments: json.encode({action: "run", command: "printf out-line; printf err-line >&2; exit 3"})?)
  answer(second.conn, tool_sse([shell_call], 6, 3)?)
  let third = accept_request(listener, 120s)?
  answer(third.conn, final_sse("ALL **DONE**", 9, 2)?)
  Ok(())
}

proc run_seed_ask(root: Path, modules: Str, home: Path, work: Path) -> Result[Str, Error] {
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let argv = [f"{xsh}", f"{root}/src/main.xsh", "ask", "--provider", "omlx", "--model", "local-model", "--effort", "low", "--json", "--", "fix note.txt"]
  let quoted = [item.replace("'", with: "'\"'\"'") for item in argv]
  let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' " + [f"'{item}'" for item in quoted].join(" ")
  let result = run.capture --text --timeout=120s sh -c $command
  let finished = result?
  let exit = if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }
  assert exit == 0, finished.stderr
  let receipt: Map[Any] = json.decode(finished.stdout)?.require()?
  let id = receipt.get("session_id")?.require(Str)?
  Ok(id)
}

proc drive_restored_tools(root: Path, modules: Str, home: Path, work: Path) {
  let session_id = run_seed_ask(root, modules, home, work)?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low --resume {session_id} 2>{home}/child.err; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: pty.name)?
  var restored = ""
  var tail = b""
  var tries = 0
  while tries < 900 and (restored.find("Exited 3 printf") == null or restored.find("ALL DONE") == null or restored.find("session resumed:") == null) {
    tries += 1
    let ready = unix.poll_fd(pty.master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(pty.master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        restored += split.text
        tail = split.rest
      }
    }
  }
  let shown = strip_ansi(restored)
  assert shown.find("session resumed: fix note.txt") != null, f"resume notice missing; err={(home / "child.err").read_text() ?? "none"}; text={shown[-800..]}"
  assert shown.find("● Edited a file, ran a command, read a file ✗") != null, f"group header missing; text={shown[-1200..]}"
  assert shown.find("├ Read note.txt") != null
  assert shown.find("├ Edited note.txt +1/-1") != null
  assert shown.find("└ Exited 3 printf · out-lineerr-line") != null
  assert shown.find("ALL DONE") != null and shown.find("**DONE**") == null
  assert shown.find("1 file changed +1 -1 · ran 1 command ·") != null
  assert (work / "note.txt").read_text()? == "edited note\n"
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{3}\u{3}"))?
  var waited = 0
  while waited < 3000 and !((home / "status.txt").exists() ?? false) {
    waited += 1
    time.sleep(10ms)
  }
  assert (home / "status.txt").exists() ?? false, f"resumed tui did not exit; err={(home / "child.err").read_text() ?? "none"}"
  assert (home / "status.txt").read_text()? == "tui=0\n"
  Ok(())
}

test tui_restored_tool_groups_in_a_resumed_session {
  let root = fs.cwd()?.resolve()?
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    let work = home / "work"
    fx_home.mkdir()
    work.mkdir()
    (work / "note.txt").write("secret note\n")
    (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "allow"}, tools: ["read_file", "write_file", "edit_file", "shell"], provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let outcomes = ["seed", "drive"] |> par-map(jobs: 2) { |job|
      if job == "seed" {
        serve_seed_turn(listener)
        "served"
      } else {
        drive_restored_tools(root, modules, home, work)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes[0] == "served" and outcomes[1] == "driven"
  }
}
