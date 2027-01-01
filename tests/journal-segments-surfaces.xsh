##! Segmented journal resume across headless ask, ACP and the TUI.

use bytes
use fs
use hash
use json
use net
use process
use session.observe
use session.store
use time
use tui.input as input

type RunResult = {exit: Int, stdout: Str, stderr: Str}
type Client = {child: ProcessHandle, responses: Map[Int, Map[Any]], next_id: Int}
type Call = {client: Client, result: Map[Any]}

proc root_of() -> Result[Path, Error] {
  fs.cwd()?.resolve()?
}

proc modules_path(root: Path) -> Str {
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  f"{root}/src:{modules}"
}

proc digest_text(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

proc sealed_dir(home: Path, id: Str) -> Path {
  home / f"sessions/v2/{id}/segments"
}

proc active_path(home: Path, id: Str) -> Path {
  home / f"sessions/v2/{id}/log.jsonl"
}

proc sealed_names(home: Path, id: Str) -> Result[List[Str], Error] {
  let dir = sealed_dir(home, id)
  return Ok([]) unless dir.exists() ?? false
  Ok([entry.name for entry in fs.children(dir, ordered: true)?])
}

proc sealed_digests(home: Path, id: Str) -> Result[List[Str], Error] {
  Ok([digest_text((sealed_dir(home, id) / name).read_text()?) for name in sealed_names(home, id)?])
}

proc seed_rolled(fx_home: Path, workspace: Str, id: Str, label: Str, turns: Int) -> Result[store.Store, Error] {
  let s = store.begin(fx_home, workspace, id, "omlx", "local-model", false)?
  let chunk = "R".repeat(100000)?
  var history = []
  var done = 0
  loop {
    break when done >= turns and sealed_names(fx_home, id)?.len() >= 2 and (fx_home / f"sessions/v2/{id}/log.jsonl").read_text()?.byte_len() >= 380000
    assert done < 16, "seed did not roll the journal"
    done += 1
    let prompt: Map[Any] = {role: "user", content: f"{done}:{chunk}"}
    store.pending(s, [@history, prompt])
    let next: List[Any] = [@history, prompt, {role: "assistant", content: f"{label} reply {done}"}]
    store.finish(s, next, [{prompt_tokens: 20 + done, output_tokens: 3 + done, purpose: "primary"}])
    store.compact(s, store.CompactionRecord(summary: f"{label} summary {done}", summarized: next.len(), model: "local-model", provider: "omlx", usage: [{prompt_tokens: 5, output_tokens: 1, purpose: "compaction"}]))
    history = [store.summary_message(f"{label} summary {done}")]
  }
  Ok(s)
}

proc meta_settings(port: Int, compaction: Any) -> Map[Any] {
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let settings: Map[Any] = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
  return settings when compaction == null
  settings.set("compaction", compaction)
}

proc run_xfx(root: Path, modules: Str, home: Path, work: Path, rest: List[Str]) -> Result[RunResult, Error] {
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let argv = [f"{xsh}", f"{root}/src/main.xsh", @rest]
  let quoted = [item.replace("'", with: "'\"'\"'") for item in argv]
  let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' " + [f"'{item}'" for item in quoted].join(" ")
  let result = run.capture --text --timeout=120s sh -c $command
  let finished = result?
  let exit = if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }
  Ok(RunResult(exit:, stdout: finished.stdout, stderr: finished.stderr))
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
  assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 4194304
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  assert body.len() == sizes[0]
  Ok(body.utf8() ?? "")
}

proc text_sse(text: Str, usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  let rows: List[Any] = [
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}},
  ]
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

type Usage = {inputs: Int, outputs: Int}

proc usage_sums(rows: List[Any]) -> Result[Usage, Error] {
  var inputs = 0
  var outputs = 0
  for value in rows {
    let row = value.require(Map[Any])?
    inputs += row.get("prompt_tokens")?.require(Int)?
    outputs += row.get("output_tokens")?.require(Int)?
  }
  Ok(Usage(inputs:, outputs:))
}

test journal_segments_resume_in_headless_ask_across_a_roll {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "11111111111111111111111111111111"
    let s = seed_rolled(fx_home, workspace, session_id, "ask", 5)?
    let committed_before = store.committed(s)?
    let turns = store.inspect(fx_home, session_id)?.turns
    let names_before = sealed_names(fx_home, session_id)?
    assert names_before.len() >= 2, f"seed left {names_before.len()} sealed segments"
    let digests_before = sealed_digests(fx_home, session_id)?
    let active_before = active_path(fx_home, session_id).read_text()?
    # 110000 bytes keeps the resumed submission over the roll threshold while staying under
    # Linux's 128 KiB single-argv limit (MAX_ARG_STRLEN) when passed to `ask --`.
    # 70000 bytes is below Linux's 128 KiB single-argv limit (MAX_ARG_STRLEN) when passed to
    # `ask --`; the seed below leaves the active segment near MAX_LOG so this prompt still
    # forces a roll on resume (roll requires active + 2 * record > MAX_LOG).
    let prompt_text = "P".repeat(70000)? + " next step"
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, {auto: false}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let peer = listener.accept(timeout: 90s)?
        let body = read_request(peer)?
        assert "ask summary" in body and "next step" in body
        assert !("R".repeat(200)? in body)
        assert body.byte_len() < 220000, f"resumed request is {body.byte_len()} bytes"
        answer(peer, text_sse("rolled reply", 9, 2)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", prompt_text])?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("session_id")? == session_id
    assert receipt.get("output")? == "rolled reply"
    let usage = receipt.get("usage")?.require(Map[Any])?
    assert usage.get("input_tokens")? == 9 and usage.get("output_tokens")? == 2
    let names_after = sealed_names(fx_home, session_id)?
    assert names_after.len() == names_before.len() + 1, f"expected a roll on resume: {names_after.len()} vs {names_before.len()}"
    assert names_after[-1] == f"{names_after.len():06}.jsonl"
    assert (sealed_dir(fx_home, session_id) / names_after[-1]).read_text()? == active_before
    let digests_after = sealed_digests(fx_home, session_id)?
    for index in range(names_before.len()) {
      assert digests_after[index] == digests_before[index], f"sealed segment {names_before[index]} changed"
    }
    let active_after = active_path(fx_home, session_id).read_text()?
    assert active_after.byte_len() <= store.MAX_LOG
    let records = [json.decode(line)?.require(Map[Any])? for line in active_after.trim().lines()]
    let kinds = [record.get("kind")?.require(Str)? for record in records]
    assert kinds == ["session_created", "turn_pending", "turn_committed"], kinds.join(",")
    let committed_after = store.committed(s)?
    assert committed_after.history.len() == 3
    assert committed_after.history[0].require(Map[Any])?.get("content")?.require(Str)?.starts_with(store.SUMMARY_PREFIX) == true
    assert committed_after.history[1].require(Map[Any])?.get("content")? == prompt_text
    assert committed_after.history[2].require(Map[Any])?.get("content")? == "rolled reply"
    assert committed_after.inputs == committed_before.inputs + 9
    assert committed_after.outputs == committed_before.outputs + 2
    assert store.inspect(fx_home, session_id)?.turns == turns + 1
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let rows = doc.get("usage")?.require(List[Any])?
    assert rows.len() == turns * 2 + 1, f"usage rows {rows.len()}"
    let sums = usage_sums(rows)?
    assert sums.inputs == committed_after.inputs and sums.outputs == committed_after.outputs
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == turns * 4 + 2, f"entries {entries.len()}"
    assert entries[-1].require(Map[Any])?.get("text")? == "rolled reply"
  }
}

proc write_line(child: ProcessHandle, value: Map[Any]) {
  let text = json.encode(value)? + "\n"
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 10s)?
    rest = rest.slice(count)
  }
}

proc read_one(child: ProcessHandle) -> Result[Map[Any], Error] {
  guard let line = child.read_stdout_line(65536, timeout: 20s)? else { fail "acp stdout closed" }
  json.decode(line as Str)?.require()?
}

proc await_response(input: Client, wanted: Int) -> Result[Client, Error] {
  var client = input
  loop {
    return Ok(client) when wanted in client.responses
    let message = read_one(client.child)?
    if "id" in message and !("method" in message) {
      let id = message.get("id")?.require(Int)?
      client = {...client, responses: client.responses.set(id, message)}
    }
  }
}

proc rpc(input: Client, method: Str, params: Map[Any]) -> Result[Call, Error] {
  let id = input.next_id
  let pending = {...input, next_id: id + 1}
  write_line(pending.child, {jsonrpc: "2.0", id: id, method: method, params: params})
  let client = await_response(pending, id)?
  let message = client.responses.get(id)?.require(Map[Any])?
  let error_value = message.get("error") ?? null
  fail f"rpc error {method}: {json.encode(error_value)?}" when error_value != null
  let result = message.get("result")?.require(Map[Any])?
  Ok(Call(client:, result:))
}

proc drive_acp(root: Path, home: Path, modules: Str, runtime: Path, work: Path, session_id: Str) -> Result[Str, Error] {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low 2>'{home}/child.err'"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
  var client = Client(child:, responses: {}, next_id: 1)
  let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}})?
  client = init.client
  let resumed = rpc(client, "session/resume", {sessionId: session_id, cwd: f"{work}", mcpServers: []})?
  client = resumed.client
  let done = rpc(client, "session/prompt", {sessionId: session_id, prompt: [{type: "text", text: "continue across segments"}]})?
  client = done.client
  assert done.result.get("stopReason")? == "end_turn"
  let usage = done.result.get("usage")?.require(Map[Any])?
  assert usage.get("inputTokens")? == 9 and usage.get("outputTokens")? == 3
  client.child.close_stdin()
  let status = wait client.child?
  assert status.exited_with(0)
  Ok("done")
}

test journal_segments_acp_session_resume_recovers_pending_turn_in_newest_segment {
  let root = root_of()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "22222222222222222222222222222222"
    let s = seed_rolled(fx_home, workspace, session_id, "acp", 5)?
    let committed_before = store.committed(s)?
    let turns = store.inspect(fx_home, session_id)?.turns
    let names_before = sealed_names(fx_home, session_id)?
    assert names_before.len() >= 2
    let digests_before = sealed_digests(fx_home, session_id)?
    let history = store.history(s)?
    store.pending(s, [@history, {role: "user", content: "interrupted prompt"}])
    assert sealed_names(fx_home, session_id)? == names_before
    assert "\"kind\":\"turn_pending\"" in active_path(fx_home, session_id).read_text()?
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, {auto: false}))?)
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        let peer = listener.accept(timeout: 60s)?
        let body = read_request(peer)?
        assert "acp summary" in body and "continue across segments" in body
        assert !("R".repeat(200)? in body)
        answer(peer, text_sse("resumed answer", 9, 3)?)
        "SERVER"
      } else {
        match drive_acp(root, home, modules, runtime, work, session_id) {
          Ok(text) => "CLIENT:" + text
          Err(cause) => "CLIENT-ERROR:" + cause.message
        }
      }
    } |> collect()
    let _ = listener.close()
    assert "SERVER" in outcomes and "CLIENT:done" in outcomes, outcomes.join(" ; ")
    assert sealed_names(fx_home, session_id)? == names_before
    let digests_after = sealed_digests(fx_home, session_id)?
    for index in range(names_before.len()) {
      assert digests_after[index] == digests_before[index]
    }
    let active_text = active_path(fx_home, session_id).read_text()?
    assert active_text.byte_len() <= store.MAX_LOG
    let records = [json.decode(line)?.require(Map[Any])? for line in active_text.trim().lines()]
    var interrupted_text = ""
    var saw_commit = false
    for record in records {
      if record.get("kind")? == "turn_interrupted" {
        assert record.get("reason")? == "interrupted" and record.get("turn")? == turns + 1
        assert record.get("seq")? != null
        interrupted_text = "interrupted"
      }
      if record.get("kind")? == "turn_committed" {
        saw_commit = true
      }
    }
    assert interrupted_text == "interrupted" and saw_commit
    let committed_after = store.committed(s)?
    assert committed_after.history.len() == 3
    assert committed_after.history[0].require(Map[Any])?.get("content")?.require(Str)?.starts_with(store.SUMMARY_PREFIX) == true
    assert committed_after.history[1].require(Map[Any])?.get("content")? == "continue across segments"
    assert committed_after.history[2].require(Map[Any])?.get("content")? == "resumed answer"
    assert committed_after.inputs == committed_before.inputs + 9
    assert committed_after.outputs == committed_before.outputs + 3
    assert store.inspect(fx_home, session_id)?.turns == turns + 1
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let lifecycle = doc.get("lifecycle")?.require(List[Any])?
    assert lifecycle.len() == 1 and lifecycle[0].require(Map[Any])?.get("kind")? == "interrupted"
    assert lifecycle[0].require(Map[Any])?.get("turn_id")? == turns + 1
    let rows = doc.get("usage")?.require(List[Any])?
    let sums = usage_sums(rows)?
    assert sums.inputs == committed_after.inputs and sums.outputs == committed_after.outputs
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

proc read_until_fd(fd: Int, collected: Str, needles: List[Str], attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    var ready = true
    let visible = strip_ansi(text)
    for needle in needles {
      if !(needle in text) and !(needle in visible) { ready = false }
    }
    return Ok(text) when ready
    let wanted = needles.join(" | ")
    assert left > 0, f"timed out waiting for {wanted}; got {text[-800..]}"
    left -= 1
    let readable = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when readable.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      let split = input.utf8_split(bytes.concat([tail, part]))
      text += split.text
      tail = split.rest
    }
  }
}

proc serve_tui_reply(listener: TcpListener) {
  let peer = listener.accept(timeout: 40s)?
  let body = read_request(peer)?
  assert "tui summary" in body and "again" in body
  assert !("R".repeat(200)? in body)
  let messages = map_of_request(body)?
  let roles = [row.require(Map[Any])?.get("role")?.require(Str)? for row in messages]
  assert roles == ["system", "user", "user"], roles.join(",")
  answer(peer, text_sse("tui reply", 9, 2)?)
  Ok(())
}

proc map_of_request(body: Str) -> Result[List[Any], Error] {
  let doc: Map[Any] = json.decode(body)?.require()?
  Ok(doc.get("messages")?.require()?)
}

proc drive_tui_resume(master: Int, replica: Int, tty_name: Str, home: Path, work: Path, runtime: Path, root: Path, modules: Str, session_id: Str, committed_before: store.Committed, summary_label: Str) {
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low --resume {session_id} 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{work}' && {tui}; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: tty_name)?
  # The restored statusline leaves compaction request tokens out of its totals.
  let shown = store.totals(store.Store(home: home / ".fx", id: session_id, workspace: f"{work.resolve()?}", provider: "omlx", model: "local-model"))?
  let footer = f"in{shown.inputs} · ↓{shown.outputs}"
  var text = read_until_fd(master, "", ["session resumed:", "┃ Conversation summary (compacted context):", f"┃ {summary_label}", footer], 300)?
  assert "Conversation summary (compacted context):" in strip_ansi(text)
  let _ = unix.write_fd(master, bytes.from_text("again\r"))?
  text = read_until_fd(master, text, ["tui reply", f"in{shown.inputs + 9} · ↓{shown.outputs + 2}"], 400)?
  let _ = unix.write_fd(master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until_fd(master, text, ["\u{1b}[<u"], 200)?
  wait until (home / "status.txt").exists() ?? false within 20s every 10ms
  assert (home / "status.txt").read_text()? == "tui=0\n"
  Ok(())
}

test journal_segments_tui_resume_restores_and_continues_a_rolled_session {
  let root = root_of()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "33333333333333333333333333333333"
    let s = seed_rolled(fx_home, workspace, session_id, "tui", 5)?
    let committed_before = store.committed(s)?
    let turns = store.inspect(fx_home, session_id)?.turns
    let names_before = sealed_names(fx_home, session_id)?
    assert names_before.len() >= 2
    let digests_before = sealed_digests(fx_home, session_id)?
    let summary_message = committed_before.history[0].require(Map[Any])?.get("content")?.require(Str)?
    assert summary_message.starts_with(store.SUMMARY_PREFIX)
    let summary_label = summary_message.split(separator: "\n")[1]
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, {auto: false}))?)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        match serve_tui_reply(listener) {
          Ok(_) => "listen"
          Err(cause) => "listen-error:" + cause.message
        }
      } else {
        match drive_tui_resume(pty.master, pty.replica, pty.name, home, work, runtime, root, modules, session_id, committed_before, summary_label) {
          Ok(_) => "drive"
          Err(cause) => "drive-error:" + cause.message
        }
      }
    } |> collect()
    let _ = listener.close()
    assert "listen" in outcomes and "drive" in outcomes, outcomes.join(" ; ")
    assert sealed_names(fx_home, session_id)? == names_before
    let digests_after = sealed_digests(fx_home, session_id)?
    for index in range(names_before.len()) {
      assert digests_after[index] == digests_before[index]
    }
    let active_text = active_path(fx_home, session_id).read_text()?
    assert active_text.byte_len() <= store.MAX_LOG
    assert "\"kind\":\"turn_pending\"" in active_text and "\"kind\":\"turn_committed\"" in active_text
    let committed_after = store.committed(s)?
    assert committed_after.history.len() == 3
    assert committed_after.history[2].require(Map[Any])?.get("content")? == "tui reply"
    assert committed_after.inputs == committed_before.inputs + 9
    assert committed_after.outputs == committed_before.outputs + 2
    assert store.inspect(fx_home, session_id)?.turns == turns + 1
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let rows = doc.get("usage")?.require(List[Any])?
    let sums = usage_sums(rows)?
    assert sums.inputs == committed_after.inputs and sums.outputs == committed_after.outputs
  }
}
