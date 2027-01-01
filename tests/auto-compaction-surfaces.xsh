##! Automatic threshold compaction in ACP sessions and the interactive TUI.

use bytes
use fs
use json
use net
use process
use session.compact
use session.observe
use session.store
use time
use unix
use tui.input as input

const SUMMARY_ACP = "ACP AUTO SUMMARY decisions and open tasks"
const SUMMARY_TUI = "TUI AUTO SUMMARY decisions and open tasks"
const SEED_PROMPT_ONE = "seed prompt one alpha alpha alpha alpha alpha alpha alpha alpha"
const SEED_REPLY_ONE = "seed reply one beta beta beta beta beta beta beta beta"
const SEED_PROMPT_TWO = "seed prompt two gamma gamma gamma gamma gamma gamma gamma gamma"
const SEED_REPLY_TWO = "seed reply two delta delta delta delta delta delta delta delta"

type Client = {child: ProcessHandle, responses: Map[Int, Map[Any]], next_id: Int}
type Call = {client: Client, result: Map[Any]}

proc modules_path(root: Path) -> Str {
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  f"{root}/src:{modules}"
}

proc write_settings(home: Path, port: Int, window: Int, compaction: Map[Any]) {
  let metadata = {context_window: window, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let settings: Map[Any] = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
  (home / ".fx/settings.json").write(json.encode(settings.set("compaction", compaction))?)
}

proc seed_two_turns(fx_home: Path, workspace: Str, id: Str) -> Result[List[Any], Error] {
  let s = store.begin(fx_home, workspace, id, "omlx", "local-model", false)?
  let first: List[Any] = [{role: "user", content: SEED_PROMPT_ONE}, {role: "assistant", content: SEED_REPLY_ONE}]
  let row_one: Map[Any] = {prompt_tokens: 12, output_tokens: 3, input_tokens: 12, model: "local-model", purpose: "primary"}
  store.pending(s, [first[0]])
  store.finish(s, first, [row_one])
  let second: List[Any] = [@first, {role: "user", content: SEED_PROMPT_TWO}, {role: "assistant", content: SEED_REPLY_TWO}]
  let row_two: Map[Any] = {prompt_tokens: 14, output_tokens: 4, input_tokens: 14, model: "local-model", purpose: "primary"}
  store.pending(s, [@first, second[2]])
  store.finish(s, second, [row_two])
  store.history(s)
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

proc messages_of(body: Str) -> Result[List[Any], Error] {
  let doc: Map[Any] = json.decode(body)?.require()?
  Ok(doc.get("messages")?.require()?)
}

proc role_at(messages: List[Any], index: Int) -> Result[Str, Error] {
  let fields = messages[index].require(Map[Any])?
  Ok(fields.get("role")?.require()?)
}

proc content_at(messages: List[Any], index: Int) -> Result[Str, Error] {
  let fields = messages[index].require(Map[Any])?
  let content = fields.get("content") ?? null
  if let Ok(text) = content.require(Str) { return Ok(text) }
  Ok("")
}

proc kinds_of(log_text: Str) -> Result[List[Str], Error] {
  let records = [json.decode(line)?.require(Map[Any])? for line in log_text.trim().lines()]
  Ok([record.get("kind")?.require(Str)? for record in records])
}

proc write_line(child: ProcessHandle, value: Map[Any]) {
  let text = json.encode(value)? + "\n"
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 10s)?
    rest = rest.slice(count)
  }
  Ok(())
}

proc read_one(child: ProcessHandle) -> Result[Map[Any], Error] {
  guard let line = child.read_stdout_line(65536, timeout: 30s)? else { fail "acp stdout closed" }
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

proc drive_acp(root: Path, modules: Str, home: Path, work: Path, session_id: Str, prompt: Str) -> Result[Map[Any], Error] {
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low 2>'{home}/acp.err'"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 90s)?
  var client = Client(child:, responses: {}, next_id: 1)
  let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}})?
  client = init.client
  let capabilities = init.result.get("agentCapabilities")?.require(Map[Any])?
  let sessions = capabilities.get("sessionCapabilities")?.require(Map[Any])?
  assert "resume" in sessions
  let resumed = rpc(client, "session/resume", {sessionId: session_id, cwd: f"{work}", mcpServers: []})?
  client = resumed.client
  let done = rpc(client, "session/prompt", {sessionId: session_id, prompt: [{type: "text", text: prompt}]})?
  client = done.client
  let result = done.result
  client.child.close_stdin()
  let status = wait client.child?
  assert status.exited_with(0), f"acp exited {status.exit_code() ?? -1}: {(home / "acp.err").read_text() ?? ""}"
  Ok(result)
}

test auto_compaction_fires_in_an_acp_session_prompt {
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (fx_home / ".agents/instructions").mkdir()
    (fx_home / ".agents/instructions/AGENTS.md").write("ACP profile marker\n")
    let workspace = f"{work.resolve()?}"
    let session_id = "41414141414141414141414141414141"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    let tokens = compact.estimate_tokens(history, "", "acp next") + compact.estimate_tokens([], "ACP profile marker", "")
    let listener = net.listen("127.0.0.1", 0)?
    write_settings(home, listener.port, 131072, {threshold_tokens: tokens - 60, threshold_bytes: store.MAX_LOG})
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first = listener.accept(timeout: 120s)?
        let body_one = read_request(first)?
        let doc_one: Map[Any] = json.decode(body_one)?.require()?
        let messages_one = doc_one.get("messages")?.require(List[Any])?
        assert messages_one.len() == 1 and role_at(messages_one, 0)? == "user"
        let prompt = content_at(messages_one, 0)?
        assert "Summarize the conversation so far for continuing the work" in prompt
        assert SEED_PROMPT_ONE in prompt and SEED_REPLY_TWO in prompt
        assert doc_one.get("tools")?.require(List[Any])?.is_empty() == true
        answer(first, text_sse(SUMMARY_ACP, 20, 5)?)
        let second = listener.accept(timeout: 120s)?
        let body_two = read_request(second)?
        let messages_two = messages_of(body_two)?
        assert messages_two.len() == 3
        assert role_at(messages_two, 0)? == "system"
        assert "ACP profile marker" in content_at(messages_two, 0)?
        let context = content_at(messages_two, 1)?
        assert context.starts_with(store.SUMMARY_PREFIX) and SUMMARY_ACP in context
        assert role_at(messages_two, 2)? == "user" and content_at(messages_two, 2)? == "acp next"
        assert !(SEED_PROMPT_ONE in body_two) and !(SEED_REPLY_ONE in body_two)
        assert !(SEED_PROMPT_TWO in body_two) and !(SEED_REPLY_TWO in body_two)
        answer(second, text_sse("acp reply", 9, 2)?)
        "served"
      } else {
        json.encode(drive_acp(root, modules, home, work, session_id, "acp next")?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let result: Map[Any] = json.decode(jobs[1])?.require()?
    assert result.get("stopReason")? == "end_turn"
    let usage = result.get("usage")?.require(Map[Any])?
    assert usage.get("inputTokens")? == 29 and usage.get("outputTokens")? == 7 and usage.get("totalTokens")? == 36
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let usage_rows = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage_rows]
    assert purposes == ["primary", "primary", "compaction", "primary"], purposes.join(",")
    var prompt_total = 0
    var output_total = 0
    for row in usage_rows {
      let fields = row.require(Map[Any])?
      prompt_total += fields.get("prompt_tokens")?.require(Int)?
      output_total += fields.get("output_tokens")?.require(Int)?
    }
    assert prompt_total == 55 and output_total == 14
  }
}

proc read_pipe_until(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when text.find(needle) != null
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

proc drive_tui(root: Path, modules: Str, home: Path, work: Path, session_id: Str) -> Result[Str, Error] {
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let command = f"cd '{work}' && env -i {env} '{xsh}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low --resume {session_id} 2>{home}/tui.err; echo tui=$? > '{home}/status.txt'"
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  # wide enough that the full-access statusline shows usage beside the danger note
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
  let _child = unix.spawn_with_tty(process.command_argv("/bin/sh", ["sh", "-c", command]), tty: pty.name)?
  var text = ""
  var tail = b""
  var tries = 0
  while (text.find("session resumed:") == null or text.find("in26 · ↓7") == null) and tries < 600 {
    tries += 1
    let ready = unix.poll_fd(pty.master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(pty.master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert text.find("session resumed:") != null, f"no resume notice; text={text[-300..]}; err={(home / "tui.err").read_text() ?? "none"}"
  assert text.find("in26 · ↓7") != null, f"seeded usage missing; err={(home / "tui.err").read_text() ?? "none"}"
  let _ = unix.write_fd(pty.master, bytes.from_text("tui next\r"))?
  text = read_pipe_until(pty.master, text, "in55 · ↓14", 900)?
  assert text.find("tui reply") != null, "tui reply missing"
  assert text.find("compacted 4 messages into a summary; conversation continues") != null, "compaction notice missing"
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_pipe_until(pty.master, text, "\u{1b}[<u", 300)?
  wait until (home / "status.txt").exists() ?? false within 20s every 10ms
  assert (home / "status.txt").exists() ?? false, f"tui did not exit; err={(home / "tui.err").read_text() ?? "none"}"
  assert (home / "status.txt").read_text()? == "tui=0\n"
  Ok("done")
}

test auto_compaction_fires_in_the_tui_without_the_compact_command {
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "42424242424242424242424242424242"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    assert history.len() == 4
    let listener = net.listen("127.0.0.1", 0)?
    write_settings(home, listener.port, 131072, {threshold_tokens: 50, threshold_bytes: store.MAX_LOG})
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first = listener.accept(timeout: 120s)?
        let body_one = read_request(first)?
        let doc_one: Map[Any] = json.decode(body_one)?.require()?
        let messages_one = doc_one.get("messages")?.require(List[Any])?
        assert messages_one.len() == 1 and role_at(messages_one, 0)? == "user"
        let prompt = content_at(messages_one, 0)?
        assert "Summarize the conversation so far for continuing the work" in prompt
        assert SEED_PROMPT_ONE in prompt and SEED_REPLY_TWO in prompt
        assert doc_one.get("tools")?.require(List[Any])?.is_empty() == true
        answer(first, text_sse(SUMMARY_TUI, 20, 5)?)
        let second = listener.accept(timeout: 120s)?
        let body_two = read_request(second)?
        let messages_two = messages_of(body_two)?
        assert messages_two.len() == 3
        assert role_at(messages_two, 0)? == "system"
        let context = content_at(messages_two, 1)?
        assert context.starts_with(store.SUMMARY_PREFIX) and SUMMARY_TUI in context
        assert role_at(messages_two, 2)? == "user" and content_at(messages_two, 2)? == "tui next"
        assert !(SEED_PROMPT_ONE in body_two) and !(SEED_REPLY_ONE in body_two)
        assert !(SEED_PROMPT_TWO in body_two) and !(SEED_REPLY_TWO in body_two)
        answer(second, text_sse("tui reply", 9, 2)?)
        "served"
      } else {
        drive_tui(root, modules, home, work, session_id)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served" and jobs[1] == "done"
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let usage_rows = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage_rows]
    assert purposes == ["primary", "primary", "compaction", "primary"], purposes.join(",")
    let total = store.committed(store.Store(home: fx_home, id: session_id, workspace:, provider: "omlx", model: "local-model"))?
    assert total.inputs == 55 and total.outputs == 14
  }
}

test auto_compaction_compaction_only_session_resumes_in_tui_and_acp {
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "43434343434343434343434343434343"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    assert history.len() == 4
    let s = store.Store(home: fx_home, id: session_id, workspace:, provider: "omlx", model: "local-model")
    let compact_row: Map[Any] = {prompt_tokens: 21, output_tokens: 6, input_tokens: 21, model: "local-model", purpose: "compaction"}
    store.compact(s, store.CompactionRecord(summary: "CRASH WINDOW SUMMARY", summarized: 4, model: "local-model", provider: "omlx", usage: [compact_row]))
    let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
    let kinds = kinds_of(log_path.read_text()?)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted"], kinds.join(",")
    write_settings(home, 9, 131072, {auto: false})
    let xsh = root / ".work/tmp/xsh/target/debug/xsh"
    let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
    let command = f"cd '{work}' && env -i {env} '{xsh}' '{root}/src/main.xsh' -- tui --provider omlx --model local-model --effort low --resume {session_id} 2>{home}/tui.err; echo tui=$? > '{home}/status.txt'"
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let _ = unix.set_window_size(rows: 40, cols: 140, fd: pty.replica)?
    let _child = unix.spawn_with_tty(process.command_argv("/bin/sh", ["sh", "-c", command]), tty: pty.name)?
    var text = ""
    var tail = b""
    var tries = 0
    while (text.find("session resumed:") == null or text.find("in26 · ↓7") == null or text.find("CRASH WINDOW SUMMARY") == null) and tries < 600 {
      tries += 1
      let ready = unix.poll_fd(pty.master, ["readable"], timeout_ms: 100)?
      if !ready.is_empty() {
        if let Ok(chunk) = unix.read_fd(pty.master, 65536) {
          let split = input.utf8_split(bytes.concat([tail, chunk]))
          text += split.text
          tail = split.rest
        }
      }
    }
    assert text.find("session resumed:") != null, f"no resume notice; text={text[-300..]}; err={(home / "tui.err").read_text() ?? "none"}"
    # FX's statusline leaves the compaction request's tokens out of the session totals.
    assert text.find("in26 · ↓7") != null, f"statusline totals missing; err={(home / "tui.err").read_text() ?? "none"}"
    assert text.find("CRASH WINDOW SUMMARY") != null, "restored summary context missing"
    let _ = unix.write_fd(pty.master, bytes.from_text("\u{3}\u{3}"))?
    let _ = read_pipe_until(pty.master, text, "\u{1b}[<u", 300)?
    wait until (home / "status.txt").exists() ?? false within 20s every 10ms
    assert (home / "status.txt").read_text()? == "tui=0\n"
    assert kinds_of(log_path.read_text()?)? == kinds
    let listener = net.listen("127.0.0.1", 0)?
    write_settings(home, listener.port, 131072, {auto: false})
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let peer = listener.accept(timeout: 120s)?
        let body = read_request(peer)?
        let messages = messages_of(body)?
        assert messages.len() == 2
        let context = content_at(messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and "CRASH WINDOW SUMMARY" in context
        assert role_at(messages, 1)? == "user" and content_at(messages, 1)? == "acp after crash"
        assert !(SEED_PROMPT_ONE in body) and !(SEED_REPLY_TWO in body)
        answer(peer, text_sse("acp resumed", 5, 1)?)
        "served"
      } else {
        json.encode(drive_acp(root, modules, home, work, session_id, "acp after crash")?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let result: Map[Any] = json.decode(jobs[1])?.require()?
    assert result.get("stopReason")? == "end_turn"
    let usage = result.get("usage")?.require(Map[Any])?
    assert usage.get("inputTokens")? == 5 and usage.get("outputTokens")? == 1
    let final_kinds = kinds_of(log_path.read_text()?)?
    assert final_kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], final_kinds.join(",")
  }
}
