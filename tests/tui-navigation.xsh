use json
use session.store
use tui.sessions
use tui.input as input

const ALPHA_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"alpha follow"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":9,"completion_tokens":2,"total_tokens":11}}

data: [DONE]

"""

const FRESH_SSE = r"""data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{"role":"assistant","content":"fresh reply"},"finish_reason":null}]}

data: {"id":"chat-local","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-local","model":"local-model","choices":[],"usage":{"prompt_tokens":4,"completion_tokens":1,"total_tokens":5}}

data: [DONE]

"""

const TITLE_SSE = r"""data: {"id":"chat-title","model":"local-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

data: {"id":"chat-title","model":"local-model","choices":[],"usage":{"prompt_tokens":2,"completion_tokens":0,"total_tokens":2}}

data: [DONE]

"""

const OLDER = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
const NEWER = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
const PENDING = "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3"
const FOREIGN = "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4"
const EMPTY = "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5"
const BROKEN_ONE = "f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6"
const BROKEN_TWO = "f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7"
const UNKNOWN = "1234567890abcdef1234567890abcdef"

proc commit_turn(home: Path, workspace: Str, id: Str, prompt: Str, reply: Str, usage_in: Int, usage_out: Int) {
  let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
  let messages: List[Any] = [{role: "user", content: prompt}, {role: "assistant", content: reply}]
  store.pending(s, [{role: "user", content: prompt}])
  let usage: List[Any] = [{prompt_tokens: usage_in, output_tokens: usage_out}]
  store.finish(s, messages, usage)
  Ok(())
}

proc prepare_sessions(fx_home: Path, work: Path, other: Path) {
  commit_turn(fx_home, f"{work}", OLDER, "alpha prompt", "alpha reply", 5, 2)
  time.sleep(30ms)
  commit_turn(fx_home, f"{work}", NEWER, "beta prompt", "beta reply", 7, 3)
  let pending = store.begin(fx_home, f"{work}", PENDING, "omlx", "local-model", false)?
  store.pending(pending, [{role: "user", content: "pending prompt"}])
  commit_turn(fx_home, f"{other}", FOREIGN, "foreign prompt", "foreign reply", 3, 1)
  let _ = store.begin(fx_home, f"{work}", EMPTY, "omlx", "local-model", false)?
  for id in [BROKEN_ONE, BROKEN_TWO] {
    let dir = fx_home / f"sessions/v2/{id}"
    dir.mkdir()
    (dir / "log.jsonl").write("not json\n")
  }
  Ok(())
}

proc last_frame(text: Str) -> Str {
  let parts = text.split(separator: "\u{1b}[?25l\u{1b}[2J")
  strip_ansi(parts[-1])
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

type Peer = {conn: TcpConnection, body: Str}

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

proc send(master: Int, text: Str) {
  let _ = unix.write_fd(master, bytes.from_text(text))?
  Ok(())
}

proc message_roles(messages: List[Any]) -> List[Str] {
  [row.require(Map[Any])?.get("role")?.require(Str)? for row in messages]
}

proc serve_navigation(listener: TcpListener) {
  let first = accept_request(listener, 40s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  let messages_one = request_one.get("messages")?.require(List[Any])?
  assert message_roles(messages_one) == ["system", "user", "assistant", "user"]
  assert messages_one[1].require(Map[Any])?.get("content")? == "alpha prompt"
  assert messages_one[2].require(Map[Any])?.get("content")? == "alpha reply"
  assert messages_one[3].require(Map[Any])?.get("content")? == "after alpha"
  answer_sse(first.conn, ALPHA_SSE)
  let second = accept_request(listener, 40s)?
  let request_two: Map[Any] = json.decode(second.body)?.require()?
  let messages_two = request_two.get("messages")?.require(List[Any])?
  assert message_roles(messages_two) == ["system", "user"]
  assert messages_two[1].require(Map[Any])?.get("content")? == "fresh prompt"
  answer_sse(second.conn, FRESH_SSE)
  Ok(())
}

proc session_names(fx_home: Path) -> List[Str] {
  [entry.name for entry in fs.children(fx_home / "sessions/v2", ordered: true)?]
}

proc log_snapshot(fx_home: Path, ids: List[Str]) -> Map[Str] {
  {id: (fx_home / f"sessions/v2/{id}/log.jsonl").read_text() ?? "" for id in ids}
}

proc drive_navigation(master: Int, replica: Int, tty_name: Str, home: Path, fx_home: Path, work: Path, runtime: Path, root: Path, modules: Str) {
  let saved = unix.tty_attrs(replica)?
  assert saved.echo and !saved.raw
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {tui}; echo tui=$? > '{home}/status.txt'"])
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
  assert has(text, "Run /help for commands"), f"no welcome frame; text={text}; err={(home / "child.err").read_text() ?? "none"}"
  let older_short = "a1a1a1a1"
  let newer_short = "b2b2b2b2"
  let pending_short = "c3c3c3c3"
  let foreign_short = "d4d4d4d4"
  let empty_short = "e5e5e5e5"
  let broken_short = "f6f6f6f6"
  let before_names = session_names(fx_home)
  let before_logs = log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO])

  send(master, "/sessions\r")
  text = read_until(master, text, "sessions in this workspace: 2 committed (* = current)", 300)?
  assert has(text, f"1. {newer_short} ")
  assert has(text, f"2. {older_short} ")
  let first_index = text.find(f"1. {newer_short} ") ?? -1
  let second_index = text.find(f"2. {older_short} ") ?? -1
  assert first_index >= 0 and second_index > first_index
  assert has(text, "beta prompt") and has(text, "alpha prompt")
  assert "foreign prompt" not in text and foreign_short not in text
  assert "pending prompt" not in text and pending_short not in text
  assert broken_short not in text and empty_short not in text
  assert has(text, "1 other-workspace session hidden")
  assert has(text, "skipped: 1 pending, 1 empty, 2 unusable")
  assert has(text, "current session ") and has(text, "is not listed")
  assert has(text, "/resume <number|id> switches sessions; /new starts a fresh session")
  assert session_names(fx_home) == before_names
  assert log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO]) == before_logs

  send(master, "/resume 2\r")
  text = read_until(master, text, "session resumed: alpha prompt", 300)?
  assert has(text, "┃ alpha prompt") and has(text, "alpha reply")
  assert has(text, "0s (↑4 ↓2)")
  assert has(text, "full access · local-model · ?/131k · CH? · auto80% · in5 · ↓2 · cost?")
  let resumed_logs = log_snapshot(fx_home, [OLDER, NEWER])
  assert resumed_logs[OLDER] == before_logs[OLDER] and resumed_logs[NEWER] == before_logs[NEWER]

  send(master, "/sessions\r")
  text = read_until(master, text, f"* 2. {older_short} ", 300)?
  assert has(text, "sessions in this workspace: 2 committed (* = current)")

  send(master, "/resume 9\r")
  text = read_until(master, text, "no session 9 in the listing; run /sessions", 300)?
  send(master, "/resume nothex\r")
  text = read_until(master, text, "usage: /resume <number|id> (id is 1-32 lowercase hex)", 300)?
  send(master, f"/resume {UNKNOWN}\r")
  text = read_until(master, text, f"session {UNKNOWN} not found", 300)?
  send(master, f"/resume {FOREIGN}\r")
  text = read_until(master, text, f"session {foreign_short} belongs to another workspace", 300)?
  send(master, f"/resume {EMPTY}\r")
  text = read_until(master, text, f"session {empty_short} has no committed turns", 300)?
  send(master, f"/resume {BROKEN_ONE}\r")
  text = read_until(master, text, f"session {broken_short} is unusable:", 300)?
  send(master, f"/resume {OLDER}\r")
  text = read_until(master, text, f"already in session {older_short}", 300)?
  send(master, f"/resume {PENDING}\r")
  text = read_until(master, text, f"session {pending_short} is pending an unfinished turn", 300)?
  let latest_refusals = last_frame(text)
  assert "┃ alpha prompt" in latest_refusals and "alpha reply" in latest_refusals
  assert f"session {pending_short} is pending an unfinished turn" in latest_refusals
  assert "in5 · ↓2 · cost?" in latest_refusals
  assert session_names(fx_home) == before_names, f"refusals created a session: {json.encode(session_names(fx_home))?} vs {json.encode(before_names)?}"
  assert log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO]) == before_logs

  send(master, "after alpha\r")
  text = read_until(master, text, "in14 · ↓4", 400)?
  assert has(text, "alpha follow")
  let older_records = [json.decode(line)?.require(Map[Any])? for line in (fx_home / f"sessions/v2/{OLDER}/log.jsonl").read_text()?.trim().lines()]
  assert [record.get("kind")?.require(Str)? for record in older_records] == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed"]
  let after_alpha = log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO])
  assert after_alpha[OLDER].byte_len() > before_logs[OLDER].byte_len()
  for id in [NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO] {
    assert after_alpha[id] == before_logs[id], f"session {id} changed during resume prompt"
  }

  send(master, "/new\r")
  var new_tries = 0
  while "┃ alpha prompt" in last_frame(text) and new_tries < 300 {
    new_tries += 1
    let ready_new = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready_new.is_empty() {
      if let Ok(part) = unix.read_fd(master, 65536) { text += part.utf8() ?? "" }
    }
  }
  let latest_new = last_frame(text)
  assert "┃ alpha prompt" not in latest_new and "alpha reply" not in latest_new
  assert "full access · local-model · ?/131k · auto80%" in latest_new

  send(master, "fresh prompt\r")
  # The fresh session's turn (4/1) plus its title request's 2 input tokens.
  text = read_until(master, text, "in6 · ↓1", 400)?
  assert has(text, "fresh reply")
  let names_after = session_names(fx_home)
  let added = [name for name in names_after if name not in before_names]
  assert added.len() == 1, f"expected one fresh session directory, got {json.encode(added)?}"
  let fresh_id = added[0]
  assert fresh_id != OLDER and fresh_id != NEWER
  assert rx"^[0-9a-f]{32}$".matches(fresh_id)
  let fresh_records = [json.decode(line)?.require(Map[Any])? for line in (fx_home / f"sessions/v2/{fresh_id}/log.jsonl").read_text()?.trim().lines()]
  assert [record.get("kind")?.require(Str)? for record in fresh_records] == ["session_created", "turn_pending", "turn_committed"]
  let after_fresh = log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO])
  assert after_fresh == after_alpha

  send(master, "/sessions\r")
  text = read_until(master, text, "sessions in this workspace: 3 committed", 300)?
  let latest_list = last_frame(text)
  let fresh_short = fresh_id[0..8]
  assert f"* 1. {fresh_short} " in latest_list, latest_list
  assert f"2. {older_short} " in latest_list
  assert f"3. {newer_short} " in latest_list

  send(master, "\u{3}\u{3}")
  let _ = read_until(master, text, "\u{1b}[<u", 200)?
  wait until (home / "status.txt").exists() ?? false within 20s every 10ms
  assert (home / "status.txt").read_text()? == "tui=0\n"
  Ok(())
}

proc expect_refused(home: Path, workspace: Str, current: Str, argument: Str, needle: Str, provider = "omlx", model = "local-model") {
  if let .Refused(reason) = sessions.resume(home, workspace, provider, model, current, argument)? {
    assert needle in reason, f"expected {needle} in {reason}"
  } else {
    fail f"expected refusal containing {needle}"
  }
  Ok(())
}

test tui_session_navigation_lists_scopes_and_resolves_sessions {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    let other = home / "other"
    other.mkdir()
    prepare_sessions(fx_home, work, other)
    let before = log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO])
    let listing = sessions.list(fx_home, f"{work}")?
    assert listing.total == 2
    assert listing.rows.len() == 2
    assert listing.rows[0].id == NEWER and listing.rows[1].id == OLDER
    assert listing.rows[0].prompt == "beta prompt" and listing.rows[0].messages == 2
    assert listing.rows[1].prompt == "alpha prompt"
    assert listing.hidden == 1 and listing.pending == 1 and listing.empty == 1 and listing.unusable == 2
    let lines = sessions.render(listing, NEWER)
    assert lines[0] == "sessions in this workspace: 2 committed (* = current)"
    assert lines[1].starts_with("* 1. b2b2b2b2 ") and "\"beta prompt\"" in lines[1] and "2 msgs" in lines[1]
    assert lines[2].starts_with("  2. a1a1a1a1 ") and "\"alpha prompt\"" in lines[2]
    assert "1 other-workspace session hidden" in lines
    assert "skipped: 1 pending, 1 empty, 2 unusable" in lines
    let fresh = sessions.render(listing, "99999999999999999999999999999999")
    assert "current session 99999999 is not listed" in fresh
    assert sessions.short_id(NEWER) == "b2b2b2b2"

    if let listed = sessions.command("/sessions") {
      match listed {
        sessions.List => {}
        else => fail "expected list command"
      }
    } else { fail "expected list command" }
    if let resumed = sessions.command(" /resume  2 ") {
      if let .Resume(argument) = resumed {
        assert argument == "2"
      } else { fail "expected resume command" }
    } else { fail "expected resume command" }
    if let started = sessions.command("/new") {
      match started {
        sessions.New => {}
        else => fail "expected new command"
      }
    } else { fail "expected new command" }
    assert sessions.command("plain prompt") == null
    assert sessions.command("/unknown") == null

    if let .Switched(id, history, inputs, outputs) = sessions.resume(fx_home, f"{work}", "omlx", "local-model", "", "1")? {
      assert id == NEWER and history.len() == 2 and inputs == 7 and outputs == 3
    } else { fail "expected switched session" }
    if let .Switched(id, history, inputs, outputs) = sessions.resume(fx_home, f"{work}", "omlx", "local-model", "", "2")? {
      assert id == OLDER
      assert history[0].require(Map[Any])?.get("content")? == "alpha prompt"
      assert inputs == 5 and outputs == 2
    } else { fail "expected switched session" }
    if let .Switched(id, history, inputs, outputs) = sessions.resume(fx_home, f"{work}", "omlx", "local-model", "", "a1a1")? {
      assert id == OLDER and history.len() == 2 and inputs == 5 and outputs == 2
    } else { fail "expected prefix resume" }
    if let .Same(id) = sessions.resume(fx_home, f"{work}", "omlx", "local-model", NEWER, NEWER)? {
      assert id == NEWER
    } else { fail "expected same session" }
    expect_refused(fx_home, f"{work}", "", FOREIGN, "belongs to another workspace")
    expect_refused(fx_home, f"{work}", "", PENDING, "pending an unfinished turn")
    expect_refused(fx_home, f"{work}", "", EMPTY, "has no committed turns")
    expect_refused(fx_home, f"{work}", "", BROKEN_ONE, "is unusable:")
    expect_refused(fx_home, f"{work}", "", "f", "is ambiguous")
    expect_refused(fx_home, f"{work}", "", UNKNOWN, "not found")
    expect_refused(fx_home, f"{work}", "", "9", "no session 9 in the listing")
    expect_refused(fx_home, f"{work}", "", "", "usage: /resume")
    expect_refused(fx_home, f"{work}", "", "nothex", "usage: /resume")
    expect_refused(fx_home, f"{work}", "", "1", "uses omlx/local-model, not other/model", provider: "other", model: "model")
    assert log_snapshot(fx_home, [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO]) == before
    assert session_names(fx_home) == [OLDER, NEWER, PENDING, FOREIGN, EMPTY, BROKEN_ONE, BROKEN_TWO]
  }
}

test tui_session_navigation_bounds_listing_to_twenty {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    for index in range(21) {
      let id = random.secure_bytes(16)?.hex()
      commit_turn(fx_home, f"{work}", id, f"prompt {index}", f"reply {index}", 1, 1)
    }
    let listing = sessions.list(fx_home, f"{work}")?
    assert listing.total == 21
    assert listing.rows.len() == 20
    let lines = sessions.render(listing, "00000000000000000000000000000000")
    assert lines[0] == "sessions in this workspace: 21 committed, showing newest 20 (* = current)"
  }
}

test tui_session_navigation_lists_resumes_and_starts_new_sessions_in_the_tui {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    let other = home / "other"
    other.mkdir()
    (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    prepare_sessions(fx_home, work, other)
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    # wide enough for the full restored and fresh statuslines
    let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_navigation(listener)
        "listen"
      } else {
        drive_navigation(pty.master, pty.replica, pty.name, home, fx_home, work, runtime, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
  }
}
