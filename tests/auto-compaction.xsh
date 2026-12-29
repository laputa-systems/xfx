##! Automatic threshold compaction across headless, ACP and TUI surfaces.

use bytes
use config.identity
use fs
use json
use net
use process
use session.compact
use session.observe
use session.store
use time

const SUMMARY_TEXT = "AUTO-SUMMARY compacted decisions and open tasks"
const SEED_PROMPT_ONE = "seed prompt one alpha alpha alpha alpha alpha alpha alpha alpha"
const SEED_REPLY_ONE = "seed reply one beta beta beta beta beta beta beta beta"
const SEED_PROMPT_TWO = "seed prompt two gamma gamma gamma gamma gamma gamma gamma gamma"
const SEED_REPLY_TWO = "seed reply two delta delta delta delta delta delta delta delta"

type RunResult = {exit: Int, stdout: Str, stderr: Str}

proc root_of() -> Result[Path, Error] {
  let root = fs.cwd()?.resolve()?
  Ok(root)
}

proc modules_path(root: Path) -> Str {
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  f"{root}/src:{modules}"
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

proc message_of(body: Str) -> Result[Map[Any], Error] {
  let doc: Map[Any] = json.decode(body)?.require()?
  Ok(doc)
}

proc messages_of(body: Str) -> Result[List[Any], Error] {
  let doc = message_of(body)?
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

proc summarizer_prompt(body: Str) -> Result[Str, Error] {
  let doc = message_of(body)?
  let messages = messages_of(body)?
  assert messages.len() == 1
  assert role_at(messages, 0)? == "user"
  let prompt = content_at(messages, 0)?
  assert "Summarize the conversation so far for continuing the work" in prompt
  assert "Respond with plain text only." in prompt
  assert doc.get("tools")?.require(List[Any])?.is_empty() == true
  Ok(prompt)
}

proc meta_settings(port: Int, window: Int, compaction: Any) -> Map[Any] {
  let metadata = {context_window: window, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  let settings: Map[Any] = {permission: {"*": "deny", read: "allow"}, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
  return settings when compaction == null
  settings.set("compaction", compaction)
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

proc kinds_of(log_text: Str) -> Result[List[Str], Error] {
  let records = [json.decode(line)?.require(Map[Any])? for line in log_text.trim().lines()]
  Ok([record.get("kind")?.require(Str)? for record in records])
}

proc records_of(log_text: Str) -> Result[List[Map[Any]], Error] {
  Ok([json.decode(line)?.require(Map[Any])? for line in log_text.trim().lines()])
}

test auto_compaction_settings_block_validates_and_rejects_malformed_input {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    (home / ".fx").mkdir()
    let cases: List[Any] = [
      {block: {auto: true, unknown: 1}, needle: "unknown compaction setting"},
      {block: {auto: "yes"}, needle: "invalid compaction auto"},
      {block: {threshold_tokens: 0}, needle: "invalid compaction threshold_tokens"},
      {block: {threshold_tokens: 10000001}, needle: "invalid compaction threshold_tokens"},
      {block: {threshold_bytes: 524289}, needle: "invalid compaction threshold_bytes"},
      {block: {threshold_bytes: "big"}, needle: "invalid compaction threshold_bytes"},
      {block: [1, 2], needle: "invalid compaction settings"},
    ]
    for item in cases {
      let spec = item.require(Map[Any])?
      (home / ".fx/settings.json").write(json.encode(meta_settings(9, 131072, spec.get("block") ?? null))?)
      let result = run_xfx(root, modules, home, work, ["ask", "--no-save", "--json", "--", "hi"])?
      assert result.exit == 2, f"expected exit 2 for {json.encode(spec)?}, got {result.exit}: {result.stderr}"
      let needle = spec.get("needle")?.require(Str)?
      assert needle in result.stderr, f"missing {needle}: {result.stderr}"
    }
    (home / ".fx/settings.json").write(json.encode(meta_settings(9, 131072, {auto: false, threshold_tokens: 500, threshold_bytes: 4096}))?)
    let ok = run_xfx(root, modules, home, work, ["ask", "--no-save", "--json", "--", "hi"])?
    assert ok.exit != 2, f"valid compaction block refused: {ok.stderr}"
  }
}

test auto_compaction_is_on_by_default_from_model_context_window {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "11111111111111111111111111111111"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    assert history.len() == 4
    let tokens = compact.estimate_tokens(history, "", "next step")
    let window = tokens
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, window, null))?)
    let summary = SUMMARY_TEXT
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first = listener.accept(timeout: 90s)?
        let prompt = read_request(first)? |> summarizer_prompt(_)?
        assert SEED_PROMPT_ONE in prompt and SEED_REPLY_ONE in prompt
        assert SEED_PROMPT_TWO in prompt and SEED_REPLY_TWO in prompt
        answer(first, text_sse(summary, 20, 5)?)
        let second = listener.accept(timeout: 90s)?
        let body = read_request(second)?
        let messages = messages_of(body)?
        assert messages.len() == 2
        assert role_at(messages, 0)? == "user"
        let context = content_at(messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and summary in context
        assert role_at(messages, 1)? == "user" and content_at(messages, 1)? == "next step"
        assert !(SEED_PROMPT_ONE in body) and !(SEED_REPLY_ONE in body)
        assert !(SEED_PROMPT_TWO in body) and !(SEED_REPLY_TWO in body)
        answer(second, text_sse("auto reply", 9, 2)?)
        json.encode({summarizer_bytes: prompt.byte_len()})?
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "next step"])?)?
      }
    }
    let _ = listener.close()
    let _ = json.decode(jobs[0])?.require(Map[Any])?
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("session_id")? == session_id
    assert receipt.get("output")? == "auto reply"
    let usage = receipt.get("usage")?.require(Map[Any])?
    assert usage.get("input_tokens")? == 29 and usage.get("output_tokens")? == 7
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let records = records_of(log_text)?
    let compact_record = records[5]
    assert compact_record.get("summarized")? == 4
    assert compact_record.get("through_seq")? == 5
    assert compact_record.get("summary")? == summary
    assert compact_record.get("model")? == "local-model" and compact_record.get("provider")? == "omlx"
    let compact_usage = compact_record.get("usage")?.require(List[Any])?
    assert compact_usage.len() == 1 and compact_usage[0].require(Map[Any])?.get("purpose")? == "compaction"
    assert compact_usage[0].require(Map[Any])?.get("prompt_tokens")? == 20 and compact_usage[0].require(Map[Any])?.get("output_tokens")? == 5
    assert SEED_PROMPT_ONE in log_text and SEED_REPLY_TWO in log_text
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 8
    let entry_kinds = [entry.require(Map[Any])?.get("kind")?.require(Str)? for entry in entries]
    assert entry_kinds == ["message", "message", "message", "message", "compaction", "summary", "message", "message"], entry_kinds.join(",")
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
    assert prompt_total == 12 + 14 + 20 + 9 and output_total == 3 + 4 + 5 + 2
    let committed = store.committed(store.Store(home: fx_home, id: session_id, workspace:, provider: "omlx", model: "local-model"))?
    assert committed.inputs == 55 and committed.outputs == 14
  }
}

test auto_compaction_can_be_disabled_explicitly {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "22222222222222222222222222222222"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    let tokens = compact.estimate_tokens(history, "", "next step")
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, tokens * 2, {auto: false, threshold_tokens: tokens - 5}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let peer = listener.accept(timeout: 90s)?
        let body = read_request(peer)?
        let messages = messages_of(body)?
        assert messages.len() == 5
        assert role_at(messages, 0)? == "user" and content_at(messages, 0)? == SEED_PROMPT_ONE
        assert role_at(messages, 4)? == "user" and content_at(messages, 4)? == "next step"
        assert !("Summarize the conversation" in body)
        answer(peer, text_sse("plain reply", 9, 2)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "next step"])?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    let usage = receipt.get("usage")?.require(Map[Any])?
    assert usage.get("input_tokens")? == 9 and usage.get("output_tokens")? == 2
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_pending", "turn_committed"], kinds.join(",")
    assert !("turn_compacted" in log_text)
  }
}

test auto_compaction_fires_before_the_journal_limit_and_disabled_append_fails_closed {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let big_one = "A".repeat(120000)?
    let big_two = "B".repeat(110000)?
    let messages: List[Any] = [{role: "user", content: big_one}, {role: "assistant", content: big_two}]
    let session_id = "33333333333333333333333333333333"
    let s = store.begin(fx_home, workspace, session_id, "omlx", "local-model", false)?
    store.pending(s, [messages[0]])
    store.finish(s, messages, [{prompt_tokens: 300, output_tokens: 50, purpose: "primary"}])
    let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
    let log_before = log_path.read_text()?
    let committed = store.committed(s)?
    assert committed.bytes == log_before.byte_len()
    assert committed.bytes > 300000 and committed.bytes < store.MAX_LOG - 80000
    let projected = store.project_submit(s, [@committed.history, {role: "user", content: "after big"}])?
    assert projected > store.MAX_LOG
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, 131072, {threshold_tokens: 10000000, threshold_bytes: store.MAX_LOG}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first = listener.accept(timeout: 90s)?
        let body = read_request(first)?
        assert body.byte_len() < 120000, f"summarizer body too large: {body.byte_len()}"
        let prompt = summarizer_prompt(body)?
        assert "[... " in prompt and "transcript bytes omitted ...]" in prompt
        assert "A".repeat(200)? in prompt and "B".repeat(200)? in prompt
        assert !(big_one in body) and !(big_two in body)
        answer(first, text_sse("JOURNAL SUMMARY", 15, 4)?)
        let second = listener.accept(timeout: 90s)?
        let body_two = read_request(second)?
        let turn_messages = messages_of(body_two)?
        assert turn_messages.len() == 2
        let context = content_at(turn_messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and "JOURNAL SUMMARY" in context
        assert role_at(turn_messages, 1)? == "user" and content_at(turn_messages, 1)? == "after big"
        assert body_two.byte_len() < 20000
        assert !(big_one in body_two) and !(big_two in body_two)
        answer(second, text_sse("saved reply", 6, 1)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "after big"])?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("output")? == "saved reply"
    let usage = receipt.get("usage")?.require(Map[Any])?
    assert usage.get("input_tokens")? == 21 and usage.get("output_tokens")? == 5
    let log_after = log_path.read_text()?
    assert log_after.byte_len() <= store.MAX_LOG
    let kinds = kinds_of(log_after)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let records = records_of(log_after)?
    assert records[3].get("summarized")? == 2 and records[3].get("summary")? == "JOURNAL SUMMARY"
    assert big_one in log_after and big_two in log_after
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 6
    assert entries[2].require(Map[Any])?.get("kind")? == "compaction"
    let summary_entry = entries[3].require(Map[Any])?
    assert summary_entry.get("kind")? == "summary" and summary_entry.get("text")? == "JOURNAL SUMMARY"

    let disabled_id = "34343434343434343434343434343434"
    let ds = store.begin(fx_home, workspace, disabled_id, "omlx", "local-model", false)?
    store.pending(ds, [messages[0]])
    store.finish(ds, messages, [{prompt_tokens: 300, output_tokens: 50, purpose: "primary"}])
    let disabled_log = fx_home / f"sessions/v2/{disabled_id}/log.jsonl"
    let disabled_before = disabled_log.read_text()?
    let disabled_sealed = fx_home / f"sessions/v2/{disabled_id}/segments/000001.jsonl"
    (fx_home / "settings.json").write(json.encode(meta_settings(9, 131072, {auto: false, threshold_tokens: 10000000, threshold_bytes: store.MAX_LOG}))?)
    let refused = run_xfx(root, modules, home, work, ["ask", "--resume", disabled_id, "--json", "--", "after big"])?
    assert refused.exit == 1
    let refused_receipt: Map[Any] = json.decode(refused.stdout.trim())?.require()?
    assert refused_receipt.get("error")? == "TurnFailed"
    # Segmented journals roll a settled session near MAX_LOG instead of failing: the
    # previous log is sealed unchanged and the pending record starts a fresh segment.
    assert disabled_sealed.read_text()? == disabled_before
    assert disabled_log.read_text()? != disabled_before
    assert disabled_log.read_text()?.byte_len() <= store.MAX_LOG
    assert store.begin(fx_home, workspace, disabled_id, "omlx", "local-model", true) is Err(_)
    # A turn that cannot fit one fresh segment still fails closed before writing anything.
    let recovered = store.begin(fx_home, workspace, disabled_id, "omlx", "local-model", true, true)?
    let disabled_history = store.history(recovered)?
    assert disabled_history.len() == 2
    let huge = "Z".repeat(300000)?
    let blocked: List[Any] = [@disabled_history, {role: "user", content: huge}, {role: "assistant", content: huge}]
    let untouched = disabled_log.read_text()?
    match store.pending(recovered, blocked) {
      Ok(_) => fail "disabled automatic compaction append succeeded past the journal limit"
      Err(cause) => assert cause.message == "session log exceeds limit", cause.message
    }
    assert disabled_log.read_text()? == untouched
  }
}

test auto_compaction_repeats_in_one_step_with_a_tighter_summary_bound {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "35353535353535353535353535353535"
    let filler = "w".repeat(220)?
    let s = store.begin(fx_home, workspace, session_id, "omlx", "local-model", false)?
    let first: List[Any] = [{role: "user", content: "one " + filler}, {role: "assistant", content: "two " + filler}]
    store.pending(s, [first[0]])
    store.finish(s, first, [{prompt_tokens: 12, output_tokens: 3, purpose: "primary"}])
    let second: List[Any] = [@first, {role: "user", content: "three " + filler}, {role: "assistant", content: "four " + filler}]
    store.pending(s, [@first, second[2]])
    store.finish(s, second, [{prompt_tokens: 14, output_tokens: 4, purpose: "primary"}])
    let history = store.history(s)?
    let estimated = compact.estimate_tokens(history, "", "go")
    assert estimated >= 200, f"seed estimate {estimated} is below the test threshold"
    let first_summary = "FIRST-SUMMARY-" + "s".repeat(1000)?
    let second_summary = "SECOND-SUMMARY-" + "t".repeat(400)?
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, 131072, {threshold_tokens: 200, threshold_bytes: store.MAX_LOG}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first_peer = listener.accept(timeout: 90s)?
        let prompt_one = read_request(first_peer)? |> summarizer_prompt(_)?
        assert !("Keep the summary under" in prompt_one)
        assert "one " + filler in prompt_one and "four " + filler in prompt_one
        answer(first_peer, text_sse(first_summary, 11, 2)?)
        let second_peer = listener.accept(timeout: 90s)?
        let prompt_two = read_request(second_peer)? |> summarizer_prompt(_)?
        let expected_bound = 200 * 4 - 2 - store.SUMMARY_PREFIX.byte_len() - 64
        assert f"Keep the summary under {expected_bound} bytes." in prompt_two
        assert first_summary in prompt_two
        assert !(filler in prompt_two)
        answer(second_peer, text_sse(second_summary, 13, 3)?)
        let third_peer = listener.accept(timeout: 90s)?
        let body_three = read_request(third_peer)?
        let turn_messages = messages_of(body_three)?
        assert turn_messages.len() == 2
        let context = content_at(turn_messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and second_summary in context
        assert !(first_summary in context) and !(filler in body_three)
        assert role_at(turn_messages, 1)? == "user" and content_at(turn_messages, 1)? == "go"
        answer(third_peer, text_sse("go reply", 9, 1)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "go"])?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("output")? == "go reply"
    let usage = receipt.get("usage")?.require(Map[Any])?
    assert usage.get("input_tokens")? == 33 and usage.get("output_tokens")? == 6
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let records = records_of(log_text)?
    let first_record = records[5]
    assert first_record.get("summarized")? == 4 and first_record.get("through_seq")? == 5
    assert first_record.get("summary")? == first_summary
    assert first_record.get("usage")?.require(List[Any])?[0].require(Map[Any])?.get("prompt_tokens")? == 11
    let second_record = records[6]
    assert second_record.get("summarized")? == 1 and second_record.get("through_seq")? == 6
    assert second_record.get("summary")? == second_summary
    assert second_record.get("usage")?.require(List[Any])?[0].require(Map[Any])?.get("prompt_tokens")? == 13
    assert filler in log_text
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let usage_rows = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage_rows]
    assert purposes == ["primary", "primary", "compaction", "compaction", "primary"], purposes.join(",")
  }
}

test auto_compaction_cycles_grow_compact_grow_and_resume_between_compactions {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "36363636363636363636363636363636"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    let threshold = compact.estimate_tokens(history, "", "p1") - 1
    let summary_one = "CYCLE-ONE " + "x".repeat(70)?
    let summary_two = "CYCLE-TWO"
    let reply_two = "g".repeat(400)?
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, 131072, {threshold_tokens: threshold, threshold_bytes: store.MAX_LOG}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first_peer = listener.accept(timeout: 120s)?
        let prompt_one = read_request(first_peer)? |> summarizer_prompt(_)?
        assert SEED_PROMPT_ONE in prompt_one and SEED_REPLY_TWO in prompt_one
        answer(first_peer, text_sse(summary_one, 20, 5)?)
        let turn_one = listener.accept(timeout: 120s)?
        let messages_one = read_request(turn_one)? |> messages_of(_)?
        assert messages_one.len() == 2
        let context_one = content_at(messages_one, 0)?
        assert context_one.starts_with(store.SUMMARY_PREFIX) and summary_one in context_one
        assert role_at(messages_one, 1)? == "user" and content_at(messages_one, 1)? == "p1"
        answer(turn_one, text_sse("ok", 5, 1)?)
        let turn_two = listener.accept(timeout: 120s)?
        let body_two = read_request(turn_two)?
        let messages_two = messages_of(body_two)?
        assert messages_two.len() == 4
        assert content_at(messages_two, 0)? == context_one
        assert content_at(messages_two, 1)? == "p1" and content_at(messages_two, 2)? == "ok"
        assert role_at(messages_two, 3)? == "user" and content_at(messages_two, 3)? == "p2"
        assert !(SEED_PROMPT_ONE in body_two) and !(SEED_REPLY_ONE in body_two)
        answer(turn_two, text_sse(reply_two, 7, 2)?)
        let second_peer = listener.accept(timeout: 120s)?
        let prompt_two = read_request(second_peer)? |> summarizer_prompt(_)?
        assert summary_one in prompt_two and reply_two in prompt_two
        answer(second_peer, text_sse(summary_two, 18, 4)?)
        let turn_three = listener.accept(timeout: 120s)?
        let body_three = read_request(turn_three)?
        let messages_three = messages_of(body_three)?
        assert messages_three.len() == 2
        let context_two = content_at(messages_three, 0)?
        assert context_two.starts_with(store.SUMMARY_PREFIX) and summary_two in context_two
        assert role_at(messages_three, 1)? == "user" and content_at(messages_three, 1)? == "p3"
        assert !(summary_one in body_three) and !(reply_two in body_three)
        answer(turn_three, text_sse("done", 3, 1)?)
        "served"
      } else {
        let one = run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "p1"])?
        let two = run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "p2"])?
        let three = run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "p3"])?
        json.encode({one: one, two: two, three: three})?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let runs: Map[Any] = json.decode(jobs[1])?.require()?
    let one = runs.get("one")?.require(RunResult)?
    let two = runs.get("two")?.require(RunResult)?
    let three = runs.get("three")?.require(RunResult)?
    assert one.exit == 0, one.stderr
    assert two.exit == 0, two.stderr
    assert three.exit == 0, three.stderr
    let receipt_one: Map[Any] = json.decode(one.stdout.trim())?.require()?
    let receipt_two: Map[Any] = json.decode(two.stdout.trim())?.require()?
    let receipt_three: Map[Any] = json.decode(three.stdout.trim())?.require()?
    assert receipt_one.get("usage")?.require(Map[Any])?.get("input_tokens")? == 25
    assert receipt_one.get("usage")?.require(Map[Any])?.get("output_tokens")? == 6
    assert receipt_two.get("usage")?.require(Map[Any])?.get("input_tokens")? == 7
    assert receipt_two.get("usage")?.require(Map[Any])?.get("output_tokens")? == 2
    assert receipt_three.get("usage")?.require(Map[Any])?.get("input_tokens")? == 21
    assert receipt_three.get("usage")?.require(Map[Any])?.get("output_tokens")? == 5
    let log_text = (fx_home / f"sessions/v2/{session_id}/log.jsonl").read_text()?
    let kinds = kinds_of(log_text)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let records = records_of(log_text)?
    let compact_records = [record for record in records if record.get("kind")? == "turn_compacted"]
    assert compact_records.len() == 2
    assert compact_records[0].get("summarized")? == 4 and compact_records[0].get("summary")? == summary_one
    assert compact_records[1].get("summarized")? == 5 and compact_records[1].get("summary")? == summary_two
    let s = store.Store(home: fx_home, id: session_id, workspace:, provider: "omlx", model: "local-model")
    let effective = store.history(s)?
    assert effective.len() == 3
    assert content_at(effective, 0)?.starts_with(store.SUMMARY_PREFIX) == true
    assert content_at(effective, 1)? == "p3" and content_at(effective, 2)? == "done"
    assert json.encode(effective)?.byte_len() < 600
    let totals = store.committed(s)?
    assert totals.inputs == 79 and totals.outputs == 20
    let observed = observe.observe_session(fx_home, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let usage_rows = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage_rows]
    assert purposes == ["primary", "primary", "compaction", "primary", "primary", "compaction", "primary"], purposes.join(",")
  }
}

test auto_compaction_fails_the_turn_on_bad_summarizer_replies_without_appending {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "37373737373737373737373737373737"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    let tokens = compact.estimate_tokens(history, "", "next step")
    let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
    let log_before = log_path.read_text()?
    let cases: List[Any] = [
      {kind: "empty", needle: "compaction reply was empty"},
      {kind: "large", needle: "compaction summary too large"},
      {kind: "http", needle: "automatic compaction failed"},
    ]
    for item in cases {
      let spec = item.require(Map[Any])?
      let mode = spec.get("kind")?.require(Str)?
      let needle = spec.get("needle")?.require(Str)?
      let listener = net.listen("127.0.0.1", 0)?
      (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, tokens, null))?)
      let jobs = [0, 1] |> par-map(jobs: 2) { |which|
        if which == 0 {
          let peer = listener.accept(timeout: 90s)?
          let _ = read_request(peer)? |> summarizer_prompt(_)?
          if mode == "empty" {
            answer(peer, text_sse("   ", 5, 1)?)
          } else if mode == "large" {
            answer(peer, text_sse("X".repeat(33000)?, 5, 9000)?)
          } else {
            let _ = peer.send(b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nboom")
            let _ = peer.close()
          }
          "served"
        } else {
          json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "next step"])?)?
        }
      }
      let _ = listener.close()
      assert jobs[0] == "served"
      let ask_run = json.decode(jobs[1])?.require(RunResult)?
      assert ask_run.exit == 1, f"{mode}: expected exit 1, got {ask_run.exit}"
      let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
      assert receipt.get("error")? == "TurnFailed"
      assert needle in ask_run.stderr, f"{mode}: missing {needle}: {ask_run.stderr}"
      assert log_path.read_text()? == log_before, f"{mode}: failed compaction changed the journal"
    }
  }
}

test auto_compaction_kills_mid_summarizer_and_resumes_without_partial_records {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "38383838383838383838383838383838"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    let tokens = compact.estimate_tokens(history, "", "next step")
    let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
    let log_before = log_path.read_text()?
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, tokens, null))?)
    let seen = home / "summarizer-seen"
    let pid_file = home / "ask.pid"
    let xsh = root / ".work/tmp/xsh/target/debug/xsh"
    let script = f"cd '{work}' || exit 1; echo $$ > '{pid_file}'; exec env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' -- ask --resume {session_id} --json -- 'next step'"
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let peer = listener.accept(timeout: 90s)?
        let _ = read_request(peer)? |> summarizer_prompt(_)?
        seen.write("1")
        time.sleep(2s)
        let _ = peer.close()
        "served"
      } else {
        let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
        wait until (seen.exists() ?? false) and (pid_file.exists() ?? false) within 12s every 20ms
        assert seen.exists() ?? false, "summarizer request never arrived"
        let pid = json.decode(pid_file.read_text()?.trim())?.require(Int)?
        let _ = process.kill(pid, signal: "KILL")
        let _ = wait child?
        "killed"
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served" and jobs[1] == "killed"
    assert log_path.read_text()? == log_before
    assert !("turn_compacted" in log_before)
    let resume_listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(resume_listener.port, tokens, null))?)
    let jobs_two = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let first = resume_listener.accept(timeout: 90s)?
        let prompt = read_request(first)? |> summarizer_prompt(_)?
        assert SEED_PROMPT_ONE in prompt
        answer(first, text_sse(SUMMARY_TEXT, 20, 5)?)
        let second = resume_listener.accept(timeout: 90s)?
        let body = read_request(second)?
        let messages = messages_of(body)?
        assert messages.len() == 2
        let context = content_at(messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and SUMMARY_TEXT in context
        assert !(SEED_PROMPT_ONE in body)
        answer(second, text_sse("after kill", 9, 2)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "next step"])?)?
      }
    }
    let _ = resume_listener.close()
    assert jobs_two[0] == "served"
    let ask_run = json.decode(jobs_two[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("output")? == "after kill"
    let log_after = log_path.read_text()?
    let kinds = kinds_of(log_after)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
  }
}

test auto_compaction_resumes_from_a_compaction_record_without_a_turn_append {
  let root = root_of()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let workspace = f"{work.resolve()?}"
    let session_id = "39393939393939393939393939393939"
    let history = seed_two_turns(fx_home, workspace, session_id)?
    assert history.len() == 4
    let s = store.Store(home: fx_home, id: session_id, workspace:, provider: "omlx", model: "local-model")
    let compaction_row: Map[Any] = {prompt_tokens: 21, output_tokens: 6, input_tokens: 21, model: "local-model", purpose: "compaction"}
    store.compact(s, store.CompactionRecord(summary: "CRASH-WINDOW-SUMMARY", summarized: 4, model: "local-model", provider: "omlx", usage: [compaction_row]))
    let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
    let crash_log = log_path.read_text()?
    let crash_kinds = kinds_of(crash_log)?
    assert crash_kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted"], crash_kinds.join(",")
    let listener = net.listen("127.0.0.1", 0)?
    (fx_home / "settings.json").write(json.encode(meta_settings(listener.port, 131072, {auto: false}))?)
    let jobs = [0, 1] |> par-map(jobs: 2) { |which|
      if which == 0 {
        let peer = listener.accept(timeout: 90s)?
        let body = read_request(peer)?
        let messages = messages_of(body)?
        assert messages.len() == 2
        let context = content_at(messages, 0)?
        assert context.starts_with(store.SUMMARY_PREFIX) and "CRASH-WINDOW-SUMMARY" in context
        assert role_at(messages, 1)? == "user" and content_at(messages, 1)? == "after crash"
        assert !(SEED_PROMPT_ONE in body) and !(SEED_REPLY_TWO in body)
        answer(peer, text_sse("resumed reply", 8, 2)?)
        "served"
      } else {
        json.encode(run_xfx(root, modules, home, work, ["ask", "--resume", session_id, "--json", "--", "after crash"])?)?
      }
    }
    let _ = listener.close()
    assert jobs[0] == "served"
    let ask_run = json.decode(jobs[1])?.require(RunResult)?
    assert ask_run.exit == 0, ask_run.stderr
    let receipt: Map[Any] = json.decode(ask_run.stdout.trim())?.require()?
    assert receipt.get("output")? == "resumed reply"
    let kinds = kinds_of(log_path.read_text()?)?
    assert kinds == ["session_created", "turn_pending", "turn_committed", "turn_pending", "turn_committed", "turn_compacted", "turn_pending", "turn_committed"], kinds.join(",")
    let reopened = store.begin(fx_home, workspace, session_id, "omlx", "local-model", true)?
    let committed = store.committed(reopened)?
    assert committed.history.len() == 3
    assert committed.inputs == 26 + 21 + 8 and committed.outputs == 7 + 6 + 2
  }
}

test auto_compaction_usage_totals_and_multiple_compaction_records_project_in_order {
  tempdir dir {
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let session_id = "3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a"
    let history = seed_two_turns(dir, workspace, session_id)?
    assert history.len() == 4
    let s = store.Store(home: dir, id: session_id, workspace:, provider: "omlx", model: "local-model")
    store.compact(s, store.CompactionRecord(summary: "FIRST PROJECTED SUMMARY", summarized: 4, model: "local-model", provider: "omlx", usage: [{prompt_tokens: 20, output_tokens: 5, purpose: "compaction"}]))
    let after_first = store.history(s)?
    assert after_first.len() == 1
    let next: List[Any] = [@after_first, {role: "user", content: "third prompt"}, {role: "assistant", content: "third reply"}]
    store.pending(s, [@after_first, next[1]])
    store.finish(s, next, [{prompt_tokens: 8, output_tokens: 2, purpose: "primary"}])
    store.compact(s, store.CompactionRecord(summary: "SECOND PROJECTED SUMMARY", summarized: 3, model: "local-model", provider: "omlx", usage: [{prompt_tokens: 10, output_tokens: 3, purpose: "compaction"}]))
    let effective = store.history(s)?
    assert effective.len() == 1
    assert content_at(effective, 0)? == store.SUMMARY_PREFIX + "SECOND PROJECTED SUMMARY"
    let totals = store.committed(s)?
    assert totals.inputs == 12 + 14 + 20 + 8 + 10 and totals.outputs == 3 + 4 + 5 + 2 + 3
    let observed = observe.observe_session(dir, session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    let kinds = [entry.require(Map[Any])?.get("kind")?.require(Str)? for entry in entries]
    assert kinds == ["message", "message", "message", "message", "compaction", "summary", "message", "message", "compaction", "summary"], kinds.join(",")
    assert entries[5].require(Map[Any])?.get("text")? == "FIRST PROJECTED SUMMARY"
    assert entries[9].require(Map[Any])?.get("text")? == "SECOND PROJECTED SUMMARY"
    let usage_rows = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage_rows]
    assert purposes == ["primary", "primary", "compaction", "primary", "compaction"], purposes.join(",")
    var prompt_total = 0
    var output_total = 0
    for row in usage_rows {
      let fields = row.require(Map[Any])?
      prompt_total += fields.get("prompt_tokens")?.require(Int)?
      output_total += fields.get("output_tokens")?.require(Int)?
    }
    assert prompt_total == totals.inputs and output_total == totals.outputs
  }
}
