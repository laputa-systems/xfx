##! The TUI's writing pickers driven over a real PTY: /settings toggles, the /model picker,
##! theme files under `<home>/themes`, and /fork's Enter, with settings.json, the session
##! store and the provider requests checked for each.

use bytes
use fs
use json
use net
use process
use session.child
use session.store as store
use time
use tui.input as input
use tui.settings_file as settings_file

type Message = {role: Str, content: Str}
type Request = {model: Str, messages: List[Any]}

proc reply_sse(model: Str, text: Str, prompt_tokens: Int, output_tokens: Int) -> Str {
  let first = "data: {\"id\":\"chat-local\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"" + text + "\"},\"finish_reason\":null}]}"
  let stop = "data: {\"id\":\"chat-local\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}"
  let usage = f"""data: {{"id":"chat-local","model":"{model}","choices":[],"usage":{{"prompt_tokens":{prompt_tokens},"completion_tokens":{output_tokens},"total_tokens":{prompt_tokens + output_tokens}}}}}"""
  first + "\n\n" + stop + "\n\n" + usage + "\n\ndata: [DONE]\n\n"
}

proc title_sse(model: Str) -> Str {
  "data: {\"id\":\"chat-title\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" +
    "data: {\"id\":\"chat-title\",\"model\":\"" + model + "\",\"choices\":[],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":0,\"total_tokens\":2}}\n\n" +
    "data: [DONE]\n\n"
}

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

proc answer_sse(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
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

# The text of the last painted frame: the bytes after the last clear-screen frame start.
proc last_frame(text: Str) -> Str {
  let parts = text.split(separator: "\u{1b}[?25l\u{1b}[2J")
  strip_ansi(parts[-1])
}

# Wait until the last painted frame shows `needle`, reading the PTY as it arrives.
proc wait_frame(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when needle in last_frame(text)
    assert left > 0, f"timed out waiting for {needle} in the last frame; last frame: {last_frame(text)}"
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

proc send(master: Int, text: Str) {
  let _ = unix.write_fd(master, bytes.from_text(text))?
}

# A small pause so a bare arrow key has been applied before the next key.
proc pause(millis: Int) {
  time.sleep(time.millis(millis))
}

# The loopback provider for the picker drive: replies to the three prompts in order,
# answers the title request transparently, and records every request's model.
proc serve_pickers(listener: TcpListener, home: Path) {
  var served = 0
  var running = true
  while running {
    let accepted = listener.accept(timeout: 25s)
    if let Ok(peer) = accepted {
      let body = read_request(peer)?
      let request = json.decode(body)?.require(Request)?
      if "Generate a short title" in body {
        assert "Reply with only the title" in body
        answer_sse(peer, title_sse(request.model))
        continue
      }
      let previous = (home / "requests.jsonl").read_text() ?? { |_| "" }
      (home / "requests.jsonl").write_atomic(previous + f"{request.model}\n")
      let prompt = request.messages[-1].require(Message)?.content
      if prompt == "first prompt" {
        answer_sse(peer, reply_sse(request.model, "first reply", 5, 2))
        served += 1
      } else if prompt == "second prompt" {
        answer_sse(peer, reply_sse(request.model, "second reply", 6, 2))
        served += 1
      } else if prompt == "forked prompt" {
        answer_sse(peer, reply_sse(request.model, "forked reply", 7, 3))
        served += 1
        running = false
      } else {
        answer_sse(peer, reply_sse(request.model, "unexpected reply", 1, 1))
        served += 1
      }
    } else {
      running = false
    }
  }
  assert served == 3, f"expected 3 model turns, served {served}"
  Ok(())
}

proc settings_of(fx_home: Path) -> Str {
  (fx_home / "settings.json").read_text() ?? { |_| "" }
}

proc drive_pickers(master: Int, replica: Int, tty_name: Str, home: Path, fx_home: Path, runtime: Path, root: Path, modules: Str) {
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' COLORTERM='truecolor' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --auto --provider omlx --model local-model --effort low 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var tail = b""
  var ready_tries = 0
  while text.find("Run /help for commands") == null and ready_tries < 400 {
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
  assert text.find("Run /help for commands") != null, f"no welcome frame; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  text = wait_frame(master, text, "auto · local-model · ?/131k · auto80%", 100)?

  # --- /settings: Down to Status line session, Right turns it on and saves it ----------
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 100)?
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "statusline: session: on", 100)?
  let after_session = settings_of(fx_home)
  assert "\"session\":true" in after_session, after_session
  assert "\"keep\"" in after_session and "nested" in after_session, f"unknown key lost: {after_session}"
  assert "\"local-model\"" in after_session, after_session
  send(master, "\u{1b}")
  pause(200)

  # --- context off: the context and auto-compaction segments leave the statusline -----
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 100)?
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "statusline: context: off", 100)?
  assert "\"context\":false" in settings_of(fx_home)
  send(master, "\u{1b}")
  text = wait_frame(master, text, "auto · local-model", 100)?
  assert !("?/131k" in last_frame(text)), last_frame(text)
  # ...and back on again.
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 100)?
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "statusline: context: on", 100)?
  assert "\"context\":true" in settings_of(fx_home)
  send(master, "\u{1b}")
  text = wait_frame(master, text, "?/131k", 100)?

  # --- /model: Down to alt-model, Enter switches and saves -----------------------------
  send(master, "/model\r")
  text = wait_frame(master, text, "Provider catalog", 100)?
  assert "local-model" in last_frame(text) and "alt-model" in last_frame(text), last_frame(text)
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\r")
  text = wait_frame(master, text, "Switched to alt-model (effort: default, speed: normal)", 100)?
  text = wait_frame(master, text, "auto · alt-model · ?/131k · auto80%", 100)?
  let after_model = settings_of(fx_home)
  assert "\"alt-model\"" in after_model, after_model
  assert "\"keep\"" in after_model, f"unknown key lost: {after_model}"

  # --- theme files: /theme mine recolours and saves; a broken file says why ------------
  send(master, "/theme mine\r")
  text = wait_frame(master, text, "theme: mine", 100)?
  assert "\"theme\":\"mine\"" in settings_of(fx_home), settings_of(fx_home)
  assert "\u{1b}[0;38;2;255;0;255m" in text, "the theme file's hint colour (#ff00ff) did not paint"
  text = wait_frame(master, text, "auto · alt-model", 100)?
  assert "?/131k" in last_frame(text), last_frame(text)
  send(master, "/theme broken\r")
  text = wait_frame(master, text, "is not valid JSON", 100)?
  assert "fx keeps mine" in last_frame(text), last_frame(text)
  assert "\"theme\":\"mine\"" in settings_of(fx_home)

  # --- two turns, then /fork before the second prompt -----------------------------------
  send(master, "first prompt\r")
  text = wait_frame(master, text, "first reply", 200)?
  # Wait for the turn to settle (usage totals update only at Settled) before the next
  # prompt; a prompt typed while the turn is still open is a steering message.
  text = wait_frame(master, text, "in7 · ↓2", 200)?
  send(master, "second prompt\r")
  text = wait_frame(master, text, "second reply", 200)?
  text = wait_frame(master, text, "in13 · ↓4", 200)?
  let before_ids = [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)? if entry.kind == "dir"]
  let original_id = before_ids[0]
  send(master, "/fork\r")
  text = wait_frame(master, text, "Select a prompt to fork before", 100)?
  let menu = last_frame(text)
  assert "1  first prompt" in menu and "2  second prompt" in menu, menu
  assert "Fork at this exact point" in menu, menu
  send(master, "\u{1b}[A")
  pause(150)
  send(master, "\r")
  text = wait_frame(master, text, "session forked: first prompt (fork)", 100)?
  let forked_frame = last_frame(text)
  assert "Resume the original session with:" in forked_frame, forked_frame
  assert f"fx --resume {original_id[0..8]}" in forked_frame, f"fork notice did not name the original session: {forked_frame}"
  # The composer carries the prompt the fork was taken before.
  text = wait_frame(master, text, "┃ second prompt", 100)?
  let after_ids = [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)? if entry.kind == "dir"]
  assert after_ids.len() == 2, f"expected the source and one fork, got {json.encode(after_ids)?}"
  var fork_id = ""
  for name in after_ids {
    if name != original_id { fork_id = name }
  }
  let fork_summary = store.inspect(fx_home, fork_id)?
  assert fork_summary.turns == 1, f"fork should hold the turn before the second prompt, got {fork_summary.turns}"
  assert fork_summary.title == "first prompt (fork)", fork_summary.title
  let work_path = f"{home / "work"}"
  assert fork_summary.workspace == work_path, fork_summary.workspace
  let source_summary = store.inspect(fx_home, original_id)?
  assert source_summary.turns == 2, "the source session changed"
  # /resume lists the original, not the fork on screen.
  send(master, "\u{15}")
  pause(150)
  send(master, "/resume\r")
  text = wait_frame(master, text, "Sessions 1", 100)?
  let picker = last_frame(text)
  assert "first prompt" in picker and "2 turns" in picker, picker
  send(master, "\u{1b}")
  pause(200)
  # The fork continues as a real journal under the switched model.
  send(master, "forked prompt\r")
  text = wait_frame(master, text, "forked reply", 200)?
  text = wait_frame(master, text, "in14 · ↓5", 200)?
  let fork_after = store.inspect(fx_home, fork_id)?
  assert fork_after.turns == 2, f"fork did not commit its new turn: {fork_after.turns}"
  let request_lines = (home / "requests.jsonl").read_text()?.trim().lines()
  assert request_lines == ["alt-model", "alt-model", "alt-model"], f"requests used {json.encode(request_lines)?}"
  send(master, "\u{3}\u{3}")
  var tries = 0
  while tries < 500 {
    tries += 1
    let status = (home / "status.txt").read_text() ?? { |_| "" }
    break when status == "tui=0\n"
    time.sleep(10ms)
  }
  assert tries < 500, "tui child did not exit"
  Ok(())
}

test tui_pickers_write_settings_apply_theme_and_fork_over_a_pty {
  let root = fs.cwd()?.resolve()?
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (fx_home / "themes").mkdir()
    (fx_home / "themes/mine.json").write("""{"type":"dark","colors":{"hint":"#ff00ff"}}""")
    (fx_home / "themes/broken.json").write("{ not json\n")
    (home / "work").mkdir()
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata, "alt-model": metadata}}
    let settings = {keep: {nested: 7}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_pickers(listener, home)
        "listen"
      } else {
        drive_pickers(pty.master, pty.replica, pty.name, home, fx_home, xsh, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    # The settings file keeps its unknown key and every saved choice.
    let final_settings = settings_file.load(fx_home)
    assert final_settings.models["omlx"] == "alt-model"
    assert final_settings.statusline_session == true and final_settings.statusline_context == true
    assert final_settings.theme == "mine"
    assert "\"keep\"" in settings_of(fx_home)
  }
}

# The loopback provider for the fork-with-subagents drive: answers any model request and
# exits once the drive writes `stop`.
proc serve_idle(listener: TcpListener, home: Path) {
  loop {
    break when (home / "stop").exists() ?? false
    let accepted = listener.accept(timeout: 100ms)
    if let Ok(peer) = accepted {
      let body = read_request(peer)?
      let request = json.decode(body)?.require(Request)?
      if "Generate a short title" in body {
        answer_sse(peer, title_sse(request.model))
      } else {
        answer_sse(peer, reply_sse(request.model, "unexpected reply", 1, 1))
      }
    }
  }
  Ok(())
}

proc drive_fork_children(master: Int, replica: Int, tty_name: Str, home: Path, fx_home: Path, runtime: Path, root: Path, modules: Str, source_id: Str) {
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' COLORTERM='truecolor' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --auto --provider omlx --model local-model --effort low --resume {source_id} 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var tail = b""
  var ready_tries = 0
  while text.find("session resumed") == null and ready_tries < 400 {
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
  assert text.find("session resumed") != null, f"no resumed frame; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  text = wait_frame(master, text, "first reply", 100)?

  # /fork on a source with a subagent asks FX's question in place of the list.
  send(master, "/fork\r")
  text = wait_frame(master, text, "Select a prompt to fork before", 100)?
  let menu = last_frame(text)
  assert "1  first prompt" in menu and "Fork at this exact point" in menu, menu
  send(master, "\r")
  text = wait_frame(master, text, "Bring 1 subagent into the fork?", 100)?
  text = wait_frame(master, text, "n or esc no", 100)?
  let question = last_frame(text)
  assert "Fork" in question and "first prompt" in question, question
  assert "enter yes" in question and "n or esc no" in question, question
  assert !("1  first prompt" in question), question

  # Enter answers yes: the fork takes a copy of the subagent under itself.
  send(master, "\r")
  text = wait_frame(master, text, "session forked: first prompt (fork)", 100)?
  let forked = last_frame(text)
  assert "Resume the original session with:" in forked, forked
  assert f"fx --resume {source_id[0..8]}" in forked, f"the fork notice did not name the source: {forked}"
  let after_first = [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)? if entry.kind == "dir"]
  var fork_id = ""
  for name in after_first {
    continue when name == source_id or name == "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5"
    let known = child.load(fx_home, name)?
    if known == null { fork_id = name }
  }
  assert !fork_id.is_empty(), f"no fork session among {json.encode(after_first)?}"
  guard let origin = store.fork_origin(fx_home, fork_id)? else { fail "the fork recorded no origin" }
  assert origin.id == source_id, origin.id
  let fork_summary = store.inspect(fx_home, fork_id)?
  assert fork_summary.turns == 1 and fork_summary.title == "first prompt (fork)", f"{fork_summary.turns} {fork_summary.title}"
  # The fork's own subagent is a copy parented to the fork; the source's child is untouched.
  guard let source_kid = child.load(fx_home, "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5")? else { fail "the source's child record is gone" }
  assert source_kid.parent == source_id and source_kid.state == child.STATE_COMPLETED
  var copied = ""
  let entries = fs.children(fx_home / "sessions/v2", ordered: true)?
  for entry in entries {
    continue unless entry.kind == "dir"
    let loaded = child.load(fx_home, entry.name)?
    if let record = loaded {
      if record.parent == fork_id {
        copied = entry.name
        assert record.state == child.STATE_COMPLETED and record.prompt == "child task", record.prompt
        if let result = record.result { assert result.text == "child answer", result.text } else { fail "the copied child lost its result" }
        guard let kid_origin = store.fork_origin(fx_home, entry.name)? else { fail "the copied child has no origin" }
        assert kid_origin.id == "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5", kid_origin.id
        assert store.inspect(fx_home, entry.name)?.turns == 1
      }
    }
  }
  assert !copied.is_empty(), "the fork did not copy the source's subagent"

  # A fork of the fork asks again; `n` forks without bringing its subagent.
  send(master, "/fork\r")
  text = wait_frame(master, text, "Select a prompt to fork before", 100)?
  send(master, "\r")
  text = wait_frame(master, text, "Bring 1 subagent into the fork?", 100)?
  send(master, "n")
  # The second fork's notice names the first fork as its source; the first notice named the
  # source session, so this line appears only on the new fork's screen.
  text = wait_frame(master, text, f"fx --resume {fork_id[0..8]}", 100)?
  let after_second = [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)? if entry.kind == "dir"]
  var fork_two = ""
  for name in after_second {
    continue when name == source_id or name == "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5" or name == fork_id or name == copied
    let known = child.load(fx_home, name)?
    if known == null { fork_two = name }
  }
  assert !fork_two.is_empty(), f"no second fork among {json.encode(after_second)?}"
  var parented = 0
  for entry in entries {
    continue unless entry.kind == "dir"
    let loaded = child.load(fx_home, entry.name)?
    if let record = loaded {
      if record.parent == fork_two { parented += 1 }
    }
  }
  assert parented == 0, f"`n` still copied {parented} subagent(s) into the fork"

  # /resume shows the fork by its (fork) title, not the session on screen.
  send(master, "\u{15}")
  pause(150)
  send(master, "/resume\r")
  text = wait_frame(master, text, "Current workspace", 100)?
  let picker = last_frame(text)
  assert "first prompt (fork)" in picker, picker
  send(master, "\u{1b}")
  pause(200)

  send(master, "\u{3}\u{3}")
  var tries = 0
  var status = ""
  while tries < 500 {
    tries += 1
    if !(unix.poll_fd(master, ["readable"], timeout_ms: 10)?).is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
    status = (home / "status.txt").read_text() ?? { |_| "" }
    break when status == "tui=0\n"
    time.sleep(10ms)
  }
  assert tries < 500, f"tui child did not exit; last frame: {last_frame(text)}; err={(home / "child.err").read_text() ?? "none"}"
  Ok(())
}

test tui_pickers_fork_asks_for_and_copies_subagents_over_a_pty {
  let root = fs.cwd()?.resolve()?
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (home / "work").mkdir()
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let work_path = f"{home / "work"}"
    let source_id = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4"
    let kid_id = "b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5"
    let source = store.begin(fx_home, work_path, source_id, "omlx", "local-model", false)?
    let kid = store.begin(fx_home, work_path, kid_id, "omlx", "local-model", false)?
    store.pending(kid, [{role: "user", content: "child task"}])
    store.finish(kid, [{role: "user", content: "child task"}, {role: "assistant", content: "child answer"}], [{prompt_tokens: 2, output_tokens: 3}])
    let stamp = time.now()
    child.save(fx_home, kid_id, child.ChildRecord(parent: source_id, owner: source_id, workspace: work_path, prompt: "child task",
      created_at: stamp, updated_at: stamp, model: "local-model", effort: "low", state: child.STATE_COMPLETED, mode: child.MODE_BACKGROUND,
      attempts: 1, result: child.make_result("child answer", 1, 2, 3)))? 
    store.pending(source, [{role: "user", content: "first prompt"}])
    store.finish(source, [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}], [{prompt_tokens: 4, output_tokens: 5}])
    let title: Map[Any] = {title: "first prompt", prompt_tokens: 2, output_tokens: 0}
    (fx_home / f"sessions/v2/{source_id}/title.json").write(json.encode(title)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_idle(listener, home)
        "listen"
      } else {
        drive_fork_children(pty.master, pty.replica, pty.name, home, fx_home, xsh, root, modules, source_id)
        (home / "stop").write("1")
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
  }
}

# Wait until the last painted frame no longer shows `needle`, reading the PTY as it arrives.
proc wait_frame_without(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when !(needle in last_frame(text))
    assert left > 0, f"timed out waiting for a frame without {needle}; last frame: {last_frame(text)}"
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

# The loopback provider for the pager and settings-row drive: six scripted prompts, each
# turn reporting 5 input and 2 output tokens, and the title request answered transparently.
proc serve_nav(listener: TcpListener, home: Path) {
  var served = 0
  var running = true
  while running {
    let accepted = listener.accept(timeout: 30s)
    if let Ok(peer) = accepted {
      let body = read_request(peer)?
      let request = json.decode(body)?.require(Request)?
      if "Generate a short title" in body {
        assert "Reply with only the title" in body
        answer_sse(peer, title_sse(request.model))
        continue
      }
      let previous = (home / "nav-requests.jsonl").read_text() ?? { |_| "" }
      (home / "nav-requests.jsonl").write_atomic(previous + f"{request.model}\n")
      let prompt = request.messages[-1].require(Message)?.content
      var reply = "unexpected reply"
      if prompt == "alpha" { reply = "ALPHA_REPLY" }
      if prompt == "beta" { reply = "BETA_REPLY" }
      if prompt == "gamma" { reply = "GAMMA_REPLY" }
      if prompt == "delta" { reply = "DELTA_REPLY" }
      if prompt == "hidden prompt" { reply = "HIDDEN_REPLY" }
      if prompt == "shown prompt" { reply = "SHOWN_REPLY" }
      answer_sse(peer, reply_sse(request.model, reply, 5, 2))
      served += 1
      if served == 6 { running = false }
    } else {
      running = false
    }
  }
  assert served == 6, f"expected 6 model turns, served {served}"
  Ok(())
}

proc drive_nav(master: Int, replica: Int, tty_name: Str, home: Path, fx_home: Path, runtime: Path, root: Path, modules: Str) {
  let _ = unix.set_window_size(rows: 30, cols: 100, fd: replica)?
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' COLORTERM='truecolor' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --auto --provider omlx --model local-model --effort low 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var tail = b""
  var ready_tries = 0
  while text.find("Run /help for commands") == null and ready_tries < 400 {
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
  assert text.find("Run /help for commands") != null, f"no welcome frame; err={(home / "child.err").read_text() ?? "none"}"
  text = wait_frame(master, text, "auto · local-model · ?/131k · auto80%", 100)?

  # --- four turns and the Ctrl+O full transcript pager --------------------------------
  send(master, "alpha\r")
  text = wait_frame(master, text, "ALPHA_REPLY", 300)?
  text = wait_frame(master, text, "in7 · ↓2", 300)?
  send(master, "beta\r")
  text = wait_frame(master, text, "BETA_REPLY", 300)?
  text = wait_frame(master, text, "in12 · ↓4", 300)?
  send(master, "gamma\r")
  text = wait_frame(master, text, "GAMMA_REPLY", 300)?
  text = wait_frame(master, text, "in17 · ↓6", 300)?
  send(master, "delta\r")
  text = wait_frame(master, text, "DELTA_REPLY", 300)?
  text = wait_frame(master, text, "in22 · ↓8", 300)?

  # Inline PageUp leaves the transcript where it is and the composer keeps the keys.
  send(master, "\u{1b}[5~")
  pause(200)
  text = wait_frame(master, text, "┃", 100)?
  assert "auto · local-model" in last_frame(text), last_frame(text)

  send(master, "\u{f}")
  text = wait_frame(master, text, "esc close · pgup/pgdn scroll", 200)?
  let pager = last_frame(text)
  assert !("auto · local-model" in pager), pager
  assert "Turn · " in pager, pager
  assert "┃ delta" in pager, pager
  # PageUp scrolls to the top of the projection, PageDown returns to the tail.
  send(master, "\u{1b}[5~")
  text = wait_frame(master, text, "Run /help for commands", 200)?
  assert "esc close · pgup/pgdn scroll" in last_frame(text), last_frame(text)
  send(master, "\u{1b}[6~")
  text = wait_frame_without(master, text, "Run /help for commands", 200)?
  assert "esc close · pgup/pgdn scroll" in last_frame(text), last_frame(text)
  # Esc closes the pager and brings the composer and statusline back.
  send(master, "\u{1b}")
  text = wait_frame(master, text, "auto · local-model", 200)?

  # --- /settings: the functional rows ------------------------------------------------
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 200)?
  send(master, "\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B")
  pause(250)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "message background: saved", 200)?
  assert "\u{1b}[0;38;5;255;48;5;236m" in text, "message background fill did not paint"
  assert !("auto · local-model" in last_frame(text)), last_frame(text)
  send(master, "\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B")
  pause(250)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "sound: on", 200)?
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "sound: max", 200)?
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "sound: off", 200)?
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "history: saved", 200)?
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "Rex session names: saved", 200)?
  let after_settings = settings_of(fx_home)
  assert "\"message_background\":true" in after_settings, after_settings
  assert "\"turn_end\":false" in after_settings and "\"max\":false" in after_settings, after_settings
  assert "\"enabled\":false" in after_settings, after_settings
  assert "\"rex_session_rename\":false" in after_settings, after_settings
  send(master, "\u{1b}")
  pause(250)

  # Prompt history off: the hidden prompt is not recorded, so Up recalls "/settings" instead.
  send(master, "hidden prompt\r")
  text = wait_frame(master, text, "HIDDEN_REPLY", 300)?
  text = wait_frame(master, text, "in27 · ↓10", 300)?
  send(master, "\u{1b}[A")
  text = wait_frame(master, text, "┃ /settings", 200)?
  send(master, "\u{15}")
  pause(200)
  # Turn Prompt history back on; a prompt submitted now is recorded and Up recalls it.
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 200)?
  send(master, "\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B\u{1b}[B")
  pause(300)
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "history: saved", 200)?
  send(master, "\u{1b}")
  pause(250)
  send(master, "shown prompt\r")
  text = wait_frame(master, text, "SHOWN_REPLY", 300)?
  text = wait_frame(master, text, "in32 · ↓12", 300)?
  send(master, "\u{1b}[A")
  text = wait_frame(master, text, "┃ shown promptauto · local-model", 200)?

  send(master, "\u{3}")
  pause(150)
  send(master, "\u{3}")
  var tries = 0
  while tries < 500 {
    tries += 1
    let status = (home / "status.txt").read_text() ?? { |_| "" }
    break when status == "tui=0\n"
    time.sleep(10ms)
  }
  assert tries < 500, f"tui child did not exit: status={(home / "status.txt").read_text() ?? "missing"} err={(home / "child.err").read_text() ?? ""} frame={last_frame(text)}"
  Ok(())
}

test tui_nav_pager_and_settings_rows_over_a_pty {
  let root = fs.cwd()?.resolve()?
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (home / "work").mkdir()
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_nav(listener, home)
        "listen"
      } else {
        drive_nav(pty.master, pty.replica, pty.name, home, fx_home, xsh, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    let final_settings = settings_file.load(fx_home)
    assert final_settings.message_background
    assert final_settings.sound_level == "off"
    assert final_settings.prompt_history
    assert !final_settings.rex_session_rename
  }
}
