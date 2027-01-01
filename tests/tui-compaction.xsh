##! Interactive TUI compaction through a real PTY, loopback provider and CLI/TUI resume.

use bytes
use fs
use json
use net
use process
use session.store
use time
use unix
use tui.input as input

proc first_prompt() -> Str { "first prompt alpha alpha alpha alpha alpha alpha alpha alpha" }
proc first_reply() -> Str { "first reply beta beta beta beta beta beta beta beta" }
proc second_prompt() -> Str { "second prompt gamma gamma gamma gamma gamma gamma gamma gamma" }
proc second_reply() -> Str { "second reply delta delta delta delta delta delta delta delta" }
proc summary_text() -> Str { "SUMMARY-OF-THE-THREAD decisions and open tasks" }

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

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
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

proc message_roles(messages: List[Any]) -> Result[List[Str], Error] {
  Ok([value.require(Map[Any])?.get("role")?.require(Str)? for value in messages])
}

proc content_at(messages: List[Any], index: Int) -> Result[Str, Error] {
  let content = messages[index].require(Map[Any])?.get("content") ?? null
  Ok(content.require(Str) ?? "")
}

type Peer = {conn: TcpConnection, body: Str}

# Accept the next loopback request; a session-title request (FX asks for the title
# alongside the first turn) is answered wherever it arrives, recorded for the
# assertions and never returned.
proc accept_request(listener: TcpListener, wait_time: Duration, title_log: Path) -> Result[Peer, Error] {
  loop {
    let peer = listener.accept(timeout: wait_time)?
    let body = read_request(peer)?
    if "Generate a short title" in body {
      assert "Reply with only the title" in body
      title_log.write_atomic(body)
      answer(peer, final_sse("", 2, 0)?)
      continue
    }
    return Ok(Peer(conn: peer, body:))
  }
}

proc serve_compaction_requests(listener: TcpListener, title_log: Path) {
  let first = accept_request(listener, 60s, title_log)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  let messages_one = request_one.get("messages")?.require(List[Any])?
  assert messages_one.len() == 2
  assert message_roles(messages_one)? == ["system", "user"]
  assert content_at(messages_one, 1)? == first_prompt()
  answer(first.conn, final_sse(first_reply(), 12, 3)?)

  let second = accept_request(listener, 60s, title_log)?
  let body_two = second.body
  let request_two: Map[Any] = json.decode(body_two)?.require()?
  let messages_two = request_two.get("messages")?.require(List[Any])?
  assert messages_two.len() == 4
  assert message_roles(messages_two)? == ["system", "user", "assistant", "user"]
  assert content_at(messages_two, 1)? == first_prompt()
  assert content_at(messages_two, 2)? == first_reply()
  assert content_at(messages_two, 3)? == second_prompt()
  let second_size = body_two.byte_len()
  answer(second.conn, final_sse(second_reply(), 14, 4)?)

  let third = accept_request(listener, 90s, title_log)?
  let body_three = third.body
  let request_three: Map[Any] = json.decode(body_three)?.require()?
  let messages_three = request_three.get("messages")?.require(List[Any])?
  assert messages_three.len() == 1
  assert message_roles(messages_three)? == ["user"]
  let prompt_text = content_at(messages_three, 0)?
  assert "Summarize the conversation so far for continuing the work" in prompt_text
  assert "Capture decisions, files, open tasks, facts" in prompt_text
  assert first_prompt() in prompt_text and first_reply() in prompt_text
  assert second_prompt() in prompt_text and second_reply() in prompt_text
  assert request_three.get("tools")?.require(List[Any])?.is_empty()
  answer(third.conn, final_sse(summary_text(), 20, 5)?)

  let fourth = accept_request(listener, 60s, title_log)?
  let body_four = fourth.body
  let request_four: Map[Any] = json.decode(body_four)?.require()?
  let messages_four = request_four.get("messages")?.require(List[Any])?
  assert messages_four.len() == 3
  assert message_roles(messages_four)? == ["system", "user", "user"]
  let summary_context = content_at(messages_four, 1)?
  assert summary_context.starts_with(store.SUMMARY_PREFIX)
  assert summary_text() in summary_context
  assert content_at(messages_four, 2)? == "after compact"
  assert first_prompt() not in body_four and first_reply() not in body_four
  assert second_prompt() not in body_four and second_reply() not in body_four
  assert body_four.byte_len() < second_size
  answer(fourth.conn, final_sse("after compact reply", 8, 2)?)

  let fifth = accept_request(listener, 60s, title_log)?
  let body_five = fifth.body
  let request_five: Map[Any] = json.decode(body_five)?.require()?
  let messages_five = request_five.get("messages")?.require(List[Any])?
  assert messages_five.len() == 4
  assert message_roles(messages_five)? == ["user", "user", "assistant", "user"]
  assert content_at(messages_five, 0)? == summary_context
  assert content_at(messages_five, 1)? == "after compact"
  assert content_at(messages_five, 2)? == "after compact reply"
  assert content_at(messages_five, 3)? == "resumed prompt"
  assert first_prompt() not in body_five and second_reply() not in body_five
  answer(fifth.conn, final_sse("resumed reply", 7, 1)?)

  let sixth = accept_request(listener, 60s, title_log)?
  let body_six = sixth.body
  let request_six: Map[Any] = json.decode(body_six)?.require()?
  let messages_six = request_six.get("messages")?.require(List[Any])?
  assert messages_six.len() == 7
  assert message_roles(messages_six)? == ["system", "user", "user", "assistant", "user", "assistant", "user"]
  assert content_at(messages_six, 1)? == summary_context
  assert content_at(messages_six, 2)? == "after compact"
  assert content_at(messages_six, 3)? == "after compact reply"
  assert content_at(messages_six, 4)? == "resumed prompt"
  assert content_at(messages_six, 5)? == "resumed reply"
  assert content_at(messages_six, 6)? == "resumed tui prompt"
  assert first_prompt() not in body_six and second_reply() not in body_six
  answer(sixth.conn, final_sse("resumed tui reply", 6, 1)?)

  # FX asks the model once for a title alongside the first turn; the title request
  # carries the title instructions and the first prompt as its user message.
  let title_body = title_log.read_text()?
  assert "Generate a short title" in title_body
  let title_request: Map[Any] = json.decode(title_body)?.require()?
  let title_messages = title_request.get("messages")?.require(List[Any])?
  assert message_roles(title_messages)? == ["system", "user"]
  assert content_at(title_messages, 1)? == first_prompt()
  Ok(())
}

proc drive_compaction_session(home: Path, work: Path, runtime: Path, root: Path, modules: Str) {
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let base_tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low"
  let pty_one = unix.open_pty()?
  defer unix.close_fd(pty_one.master)
  defer unix.close_fd(pty_one.replica)
  # wide enough that the default full-access statusline shows usage beside the danger note
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty_one.replica)?
  let first_command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {base_tui} 2>{home}/child1.err; echo tui=$? > '{home}/status1.txt'"])
  let _first = unix.spawn_with_tty(first_command, tty: pty_one.name)?
  var text = ""
  var tail = b""
  var tries = 0
  while text.find("Run /help for commands") == null and tries < 400 {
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
  let _ = unix.write_fd(pty_one.master, bytes.from_text(first_prompt() + "\r"))?
  text = read_until(pty_one.master, text, "in14 · ↓3", 600)?
  assert has(text, first_reply())
  let _ = unix.write_fd(pty_one.master, bytes.from_text(second_prompt() + "\r"))?
  text = read_until(pty_one.master, text, "in28 · ↓7", 600)?
  assert has(text, second_reply())
  let _ = unix.write_fd(pty_one.master, bytes.from_text("/compact\r"))?
  text = read_until(pty_one.master, text, "Context compacted (0s)", 900)?
  assert has(text, "Compaction can drop the saved thinking of local-model")
  text = read_until(pty_one.master, text, "in28 · ↓7", 600)?
  let _ = unix.write_fd(pty_one.master, bytes.from_text("after compact\r"))?
  text = read_until(pty_one.master, text, "in36 · ↓9", 600)?
  assert has(text, "after compact reply")
  let _ = unix.write_fd(pty_one.master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(pty_one.master, text, "\u{1b}[<u", 200)?
  var waited = 0
  while waited < 2000 {
    waited += 1
    break when (home / "status1.txt").exists() ?? false
    time.sleep(10ms)
  }
  assert (home / "status1.txt").exists() ?? false, f"first tui launch did not exit; err={(home / "child1.err").read_text() ?? "none"}"
  assert (home / "status1.txt").read_text()? == "tui=0\n"

  let sessions = fs.children(home / ".fx/sessions/v2", ordered: true)?.collect()
  assert sessions.len() == 1
  let session_id = sessions[0].name
  assert rx"^[0-9a-f]{32}$".matches(session_id)
  let ask_command = f"cd '{work}' && env -i {env} '{runtime}' '{root}/src/main.xsh' -- ask --resume {session_id} --json -- 'resumed prompt' > '{home}/resume.json' 2> '{home}/resume.err'"
  let ask_result = run.capture --text --timeout=60s sh -c $ask_command
  let finished = ask_result?
  assert finished.status.ok, f"ask resume failed: {finished.stderr}; err={(home / "resume.err").read_text() ?? "none"}"
  let receipt: Map[Any] = json.decode((home / "resume.json").read_text()?)?.require()?
  assert receipt.get("session_id")? == session_id
  assert receipt.get("output")? == "resumed reply"
  let receipt_usage = receipt.get("usage")?.require(Map[Any])?
  assert receipt_usage.get("input_tokens")? == 7 and receipt_usage.get("output_tokens")? == 1

  let pty_two = unix.open_pty()?
  defer unix.close_fd(pty_two.master)
  defer unix.close_fd(pty_two.replica)
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty_two.replica)?
  let second_command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {base_tui} --resume {session_id} 2>{home}/child2.err; echo tui=$? > '{home}/status2.txt'"])
  let _second = unix.spawn_with_tty(second_command, tty: pty_two.name)?
  var restored = ""
  var restored_tail = b""
  var restored_tries = 0
  while (restored.find("session resumed: ") == null or restored.find("in43 · ↓10") == null) and restored_tries < 400 {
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
  assert has(restored, "session resumed: "), f"resumed tui launch made no resume notice; err={(home / "child2.err").read_text() ?? "none"}"
  assert has(restored, "in43 · ↓10"), f"resumed usage missing; text={restored}; err={(home / "child2.err").read_text() ?? "none"}"
  assert has(restored, "SUMMARY-OF-THE-THREAD decisions and open tasks")
  assert has(restored, "after compact reply")
  assert has(restored, "resumed reply")
  let _ = unix.write_fd(pty_two.master, bytes.from_text("resumed tui prompt\r"))?
  restored = read_until(pty_two.master, restored, "in49 · ↓11", 600)?
  assert has(restored, "resumed tui reply")
  let _ = unix.write_fd(pty_two.master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(pty_two.master, restored, "\u{1b}[<u", 200)?
  var waited_two = 0
  while waited_two < 2000 {
    waited_two += 1
    break when (home / "status2.txt").exists() ?? false
    time.sleep(10ms)
  }
  assert (home / "status2.txt").exists() ?? false, f"resumed tui launch did not exit; err={(home / "child2.err").read_text() ?? "none"}"
  assert (home / "status2.txt").read_text()? == "tui=0\n"
  Ok(())
}

test tui_compaction_command_compacts_history_and_resumes {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    (work / "xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
    let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
    let settings = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
    (fx_home / "settings.json").write(json.encode(settings)?)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_compaction_requests(listener, home / "title-request.json")
        "listen"
      } else {
        drive_compaction_session(home, work, runtime, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    let sessions = fs.children(fx_home / "sessions/v2", ordered: true)?.collect()
    assert sessions.len() == 1
    let session_id = sessions[0].name
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let records = [json.decode(line)?.require(Map[Any])? for line in log_text.trim().lines()]
    let kinds = [record.get("kind")?.require(Str)? for record in records]
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_pending", "turn_committed"]
    let compact_record = records[5]
    assert compact_record.get("seq")? == 6
    assert compact_record.get("summarized")? == 4
    assert compact_record.get("through_seq")? == 5
    assert compact_record.get("summary")? == summary_text()
    assert compact_record.get("model")? == "local-model"
    assert compact_record.get("provider")? == "omlx"
    let compact_usage = compact_record.get("usage")?.require(List[Any])?
    assert compact_usage.len() == 1
    let compact_row = compact_usage[0].require(Map[Any])?
    assert compact_row.get("purpose")? == "compaction"
    assert compact_row.get("prompt_tokens")? == 20 and compact_row.get("output_tokens")? == 5
    assert first_prompt() in log_text and first_reply() in log_text and second_reply() in log_text

    let observe_command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' observe --json --session {session_id} --store '{fx_home}'"
    let observed = run.capture --text --timeout=30s sh -c $observe_command
    let observed_result = observed?
    assert observed_result.status.ok, observed_result.stderr
    let doc: Map[Any] = json.decode(observed_result.stdout)?.require()?
    assert doc.get("schema")? == "session.observe/v1"
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 12
    assert entries[0].require(Map[Any])?.get("text")? == first_prompt()
    assert entries[1].require(Map[Any])?.get("text")? == first_reply()
    assert entries[2].require(Map[Any])?.get("text")? == second_prompt()
    assert entries[3].require(Map[Any])?.get("text")? == second_reply()
    let marker = entries[4].require(Map[Any])?
    assert marker.get("kind")? == "compaction" and marker.get("text")? == "compacted 4 messages into a summary"
    let summary_entry = entries[5].require(Map[Any])?
    assert summary_entry.get("kind")? == "summary" and summary_entry.get("text")? == summary_text()
    assert entries[6].require(Map[Any])?.get("text")? == "after compact"
    assert entries[7].require(Map[Any])?.get("text")? == "after compact reply"
    assert entries[8].require(Map[Any])?.get("text")? == "resumed prompt"
    assert entries[9].require(Map[Any])?.get("text")? == "resumed reply"
    assert entries[10].require(Map[Any])?.get("text")? == "resumed tui prompt"
    assert entries[11].require(Map[Any])?.get("text")? == "resumed tui reply"
    for entry in entries {
      assert entry.require(Map[Any])?.get("committed")? == true
    }
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 6
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage]
    assert purposes == ["primary", "primary", "compaction", "primary", "primary", "primary"]
    assert usage[0].require(Map[Any])?.get("prompt_tokens")? == 12 and usage[0].require(Map[Any])?.get("output_tokens")? == 3
    assert usage[1].require(Map[Any])?.get("prompt_tokens")? == 14 and usage[1].require(Map[Any])?.get("output_tokens")? == 4
    let observed_compact = usage[2].require(Map[Any])?
    assert observed_compact.get("prompt_tokens")? == 20 and observed_compact.get("output_tokens")? == 5
    assert observed_compact.get("model")? == "local-model"
    let lineage = doc.get("session")?.require(Map[Any])?.get("lineage")?.require(Map[Any])?
    assert lineage.get("relation")? == null
  }
}
