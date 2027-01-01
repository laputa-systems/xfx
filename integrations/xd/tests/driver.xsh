##! D4 evidence: parity between the XFX turn loop and the xd durable driver,
##! crash injection at every boundary, pending permission signals and cancellation.
##!
##! Run with the xd-pinned XSH:
##!   xsh integrations/xd/tests/driver.xsh
##! Prints one `D4 ... ok` line per scenario and exits non-zero on failure.

use bytes
use config.identity as identity
use fs
use json
use mcp.children
use net
use permission.mode as pmode
use permission.rules as permission
use session.checkpoint
use session.store as journal
use time
use turn.exec
use turn.runtime as xfxr
use turn.step
use xd.gate
use xd.model
use xd.runtime as xdrt
use xd_driver

const SESSION = "11111111111111111111111111111111"
const PROMPT_MARKER = "PROMPT-MARKER-8f31c2"
const SYSTEM_MARKER = "SYSTEM-MARKER-5bd7e4"
const URL_MARKER = "url-marker-91ac"
const TOOL_MARKER = "TOOL-OUTPUT-MARKER-3e77a1"
const ASSISTANT_MARKER = "ASSISTANT-MARKER-c4d9b0"
const MAX_XD_VALUE = 2048
const SCENARIOS = [
  "parity",
  "parity_multi",
  "baseline",
  "crash_after_commit_provider",
  "crash_after_commit_tool",
  "crash_after_call_provider",
  "crash_after_call_read",
  "crash_after_call_tool",
  "crash_after_settle",
  "crash_reconcile",
  "crash_after_finish",
  "unknown_before_call_provider",
  "unknown_before_call_tool",
  "unknown_resolved_applied_provider",
  "unknown_resolved_applied_tool",
  "repeatable_before_call_read",
  "permission_allow_after_restart",
  "permission_deny_after_restart",
  "permission_expired",
  "permission_rejected_after_crash",
  "cancellation",
  "content_absence",
  "oversized_values",
  "max_tokens",
  "max_turn_requests",
  "repeat_call_after_commit",
  "repeat_call_after_abort",
  "parity_permission",
]

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc final_sse(text: Str, inputs: Int, outputs: Int) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: inputs, completion_tokens: outputs, total_tokens: inputs + outputs}},
  ])
}

proc limited_sse(text: Str, inputs: Int, outputs: Int) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "length"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: inputs, completion_tokens: outputs, total_tokens: inputs + outputs}},
  ])
}

proc tool_sse(calls: List[step.ToolCall]) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for i in range(calls.len()) {
      let call = calls[i]
      let entry = {index: i, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let last: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield last
  }
  sse(rows)
}

proc read_body(conn: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc answer(listener: TcpListener, response: Str) -> Result[Str, Error] {
  let conn = listener.accept(timeout: 5s)?
  let body = read_body(conn)?
  conn.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  conn.send(bytes.from_text(response))
  let _ = conn.close()
  Ok(body)
}

proc serve_script(listener: TcpListener, responses: List[Str]) -> Result[List[Str], Error] {
  let bodies = collect {
    for response in responses {
      yield answer(listener, response)?
    }
  }
  Ok(bodies)
}

proc make_ask(port: Int, workspace: Str, home: Path, policy: Map[Any], tools: List[Str], steps: Int, prompt: Str) -> Result[identity.Ask, Error] {
  let rules = permission.decode(policy.get("read") ?? "deny")
  Ok(identity.Ask(home:, provider: "omlx", route: identity.Local, url: f"http://127.0.0.1:{port}/v1",
    model: "local-model", effort: identity.Low, prompt:, mode: identity.Acp, resume: SESSION, save: false,
    steps:, timeout: 10s, timeout_ms: 10000, rules:, policy:, permission_mode: pmode.Ask, workspace:, mcp_limit: 8, system: "", tools:))
}

proc read_call() -> step.ToolCall {
  step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
}

proc shell_call() -> step.ToolCall {
  step.ToolCall(id: "call-2", name: "shell", arguments: "{\"action\":\"run\",\"command\":\"printf x >> count.txt\"}")
}

proc write_call() -> step.ToolCall {
  step.ToolCall(id: "call-3", name: "write_file", arguments: json.encode({path: "out.txt", content: "written multi"})?)
}

proc big_shell_command(letter: Str) -> Str {
  f"printf '%024000d' 0 | tr '0' '{letter}'; printf '%024000d' 0 | tr '0' '{letter}' >&2"
}

proc big_shell_call(id: Str, letter: Str) -> step.ToolCall {
  step.ToolCall(id:, name: "shell", arguments: json.encode({action: "run", command: big_shell_command(letter)})?)
}

proc responses_parity_multi() -> Result[List[Str], Error] {
  let tool = tool_sse([read_call(), write_call(), shell_call()])?
  let final = final_sse("multi done", 20, 5)?
  Ok([tool, final, tool, final, tool, final])
}

proc responses_oversized() -> Result[List[Str], Error] {
  let text = "Z".repeat(70000)?
  Ok([tool_sse([big_shell_call("call-big-1", "A"), big_shell_call("call-big-2", "B")])?, final_sse(text, 12, 3)?])
}

proc responses_read_shell() -> Result[List[Str], Error> {
  Ok([tool_sse([read_call(), shell_call()])?, final_sse("read and ran", 12, 3)?])
}

proc responses_permission(reply: Str) -> Result[List[Str], Error> {
  Ok([tool_sse([read_call()])?, final_sse(reply, 8, 2)?])
}

proc responses_parity() -> Result[List[Str], Error> {
  let tool = tool_sse([read_call()])?
  let final = final_sse("all read", 12, 3)?
  Ok([tool, final, tool, final, tool, final])
}

proc scenario_responses(name: Str) -> Result[List[Str], Error] {
  if name == "parity" { return responses_parity() }
  if name == "parity_multi" { return responses_parity_multi() }
  if name == "baseline" or name == "crash_after_commit_provider" or name == "crash_after_commit_tool"
    or name == "crash_after_call_provider" or name == "crash_after_call_read" or name == "crash_after_call_tool"
    or name == "crash_after_settle" or name == "crash_reconcile" or name == "crash_after_finish"
    or name == "unknown_before_call_provider" or name == "unknown_before_call_tool"
    or name == "unknown_resolved_applied_tool" or name == "repeatable_before_call_read" {
    return responses_read_shell()
  }
  if name == "unknown_resolved_applied_provider" { return Ok([]) }
  if name == "permission_allow_after_restart" { return responses_permission("approved reply") }
  if name == "permission_deny_after_restart" { return responses_permission("denied reply") }
  if name == "permission_expired" { return responses_permission("expired reply") }
  if name == "permission_rejected_after_crash" { return Ok([tool_sse([shell_call()])?]) }
  if name == "cancellation" { return Ok([tool_sse([read_call()])?]) }
  if name == "content_absence" { return Ok([tool_sse([read_call()])?, final_sse(ASSISTANT_MARKER, 12, 3)?]) }
  if name == "oversized_values" { return responses_oversized() }
  if name == "max_tokens" {
    let tool = tool_sse([read_call()])?
    let limited = limited_sse("partial answer", 7, 3)?
    return Ok([tool, limited, tool, limited])
  }
  if name == "max_turn_requests" {
    let tool = tool_sse([read_call()])?
    return Ok([tool, tool, tool, tool])
  }
  if name == "repeat_call_after_commit" {
    let tool = tool_sse([read_call()])?
    return Ok([tool, final_sse("first done", 12, 3)?, tool, final_sse("second done", 12, 3)?])
  }
  if name == "repeat_call_after_abort" {
    let tool = tool_sse([read_call()])?
    return Ok([tool, limited_sse("partial answer", 5, 2)?, tool, final_sse("retried done", 6, 2)?])
  }
  if name == "parity_permission" {
    let tool = tool_sse([read_call()])?
    let final = final_sse("approved reply", 8, 2)?
    return Ok([tool, final, tool, final])
  }
  fail f"unknown scenario {name}"
}

proc read_shell_input(port: Int, work: Path, home: Path) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "allow", shell: "allow", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["read_file", "shell"], 4, "read and run")?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, "read and run", home, config)?)
}

proc read_ask_input(port: Int, work: Path, home: Path, prompt: Str) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "ask", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["read_file"], 4, prompt)?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, prompt, home, config)?)
}

proc shell_ask_input(port: Int, work: Path, home: Path, prompt: Str) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {shell: "ask", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["shell"], 4, prompt)?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, prompt, home, config)?)
}

proc marked_input(port: Int, work: Path, home: Path) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "allow", "*": "deny"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  let url = f"http://127.0.0.1:{port}/v1/{URL_MARKER}"
  let ask = identity.Ask(home:, provider: "omlx", route: identity.Local, url:, model: "local-model", effort: identity.Low,
    prompt: PROMPT_MARKER, mode: identity.Acp, resume: SESSION, save: false, steps: 4, timeout: 10s, timeout_ms: 10000,
    rules:, policy:, permission_mode: pmode.Ask, workspace: f"{work}", mcp_limit: 8, system: SYSTEM_MARKER, tools: ["read_file"])
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), SYSTEM_MARKER)?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, PROMPT_MARKER, home, config)?)
}

proc multi_input(port: Int, work: Path, home: Path) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "allow", edit: "allow", shell: "deny", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["read_file", "write_file", "shell"], 4, "multi turn")?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, "multi turn", home, config)?)
}

proc xd_texts(owner: xdrt.Owner, name: Str) -> Result[List[Str], Error] {
  let row = task_row(owner, name)?
  var texts: List[Str] = [row.input]
  if let checkpoint_text = row.checkpoint { texts = [@texts, checkpoint_text] }
  if let value = row.value { texts = [@texts, value] }
  for effect in xdrt.effects(owner.db, name) {
    texts = [@texts, effect.operation, effect.payload]
    if let result = effect.result { texts = [@texts, result] }
    if let note = effect.note { texts = [@texts, note] }
  }
  texts
}

proc max_bytes_of(values: List[Str]) -> Int {
  var largest = 0
  for value in values {
    let size = bytes.from_text(value).len()
    if size > largest { largest = size }
  }
  largest
}

proc assert_absent(values: List[Str], markers: List[Str], label: Str) {
  for value in values {
    for marker in markers {
      assert !(marker in value), f"{label} leaked {marker}"
    }
  }
}

proc crash_options(point: xd_driver.CrashPoint, operation: Str?) -> xd_driver.Options {
  {...xd_driver.options(), crash_at: point, crash_operation: operation}
}

proc fresh_owner(store_path: Path, input: xd_driver.TurnInput) -> Result[xdrt.Owner, Error] {
  let owner = xdrt.open(store_path, xd_driver.kinds())?
  let child = model.Child(name: "turn", kind: xd_driver.KIND, version: xd_driver.VERSION, input: input)
  let admitted = xdrt.submit(owner.db, child, time.now())?
  assert admitted == xdrt.Admitted
  Ok(owner)
}

proc reopen_owner(store_path: Path) -> Result[xdrt.Owner, Error] {
  xdrt.open(store_path, xd_driver.kinds())
}

proc task_row(owner: xdrt.Owner, name: Str) -> Result[xdrt.Row, Error] {
  let row = xdrt.inspect(owner.db, name)?
  if row == null { fail f"task {name} is missing" }
  row
}

proc check_ref_field(owner: xdrt.Owner, name: Str, key: Str) -> Result[Str, Error] {
  let raw = task_row(owner, name)?.checkpoint ?? ""
  fail "missing xd checkpoint" when raw.is_empty()
  let fields = json.decode(raw)?.require(Map[Any])?
  fields.get(key)?.require(Str)?
}

proc verify_turn(report: xd_driver.Report, home: Path, expected_outcome: Str, expected_history: Str) -> Result[Unit, Error] {
  assert report.status == xd_driver.Done, f"expected done, got {report.status}"
  assert report.verdict == model.Completed
  let outcome_text = json.encode(report.outcome)?
  assert outcome_text == expected_outcome, f"outcome mismatch:\n{outcome_text}\n!=\n{expected_outcome}"
  let saved = checkpoint.load(home, SESSION, false)?
  assert json.encode(saved.committed)? == expected_history
  assert saved.checkpoint.pending == "none"
  assert saved.checkpoint.committed_count == saved.checkpoint.count
  assert json.encode(saved.checkpoint)?.byte_len() <= checkpoint.MAX_CHECKPOINT
  Ok(())
}

proc stop_label(value: xfxr.Stop) -> Str {
  match value {
    xfxr.EndTurn => "end_turn"
    xfxr.Cancelled => "cancelled"
    xfxr.Refused => "refused"
    xfxr.MaxTurnRequests => "max_turn_requests"
    xfxr.MaxTokens => "max_tokens"
  }
}

proc drive_compact(home: Path, config: step.Config, prompt: Str) -> Result[step.Outcome, Error] {
  checkpoint.create(home, SESSION, config)?
  let host = children.prepare([], 8)?
  defer { children.close(host) }
  let opened = checkpoint.load(home, SESSION, false)?
  var state = step.begin(config, opened.committed, prompt)?
  loop {
    state = step.decode(step.encode(state)?)?
    let advanced = step.advance(state)?
    state = advanced.state
    match advanced.action {
      step.Permission(request) => {
        state = step.resolve_permission(state, request.id, permission.Deny)?
      }
      step.Submit(effect) => {
        let _ = checkpoint.save(home, SESSION, state, "turn_pending")?
        let finding = exec.run_submit(effect, null, null, null)?
        state = step.settle(state, effect.id, finding)?
      }
      step.Tool(effect) => {
        let _ = checkpoint.save(home, SESSION, state, "effect_pending")?
        let outcome = exec.run_tool(effect, host)?
        state = step.settle(state, effect.id, step.Applied(outcome))?
      }
      step.Finish(final) => {
        if final.stop == .EndTurn {
          let _ = checkpoint.commit(home, SESSION, state)?
        } else {
          let _ = checkpoint.abort(home, SESSION)?
        }
        return Ok(final)
      }
    }
  }
}

proc outcome_map(outcome: xfxr.Outcome) -> Map[Any] {
  {stop: stop_label(outcome.stop), text: outcome.text, inputs: outcome.inputs, outputs: outcome.outputs,
   calls: outcome.calls, steps: outcome.steps, session: outcome.session}
}

proc transcript_names(home: Path) -> Result[List[Str], Error> {
  let entries = fs.children(home / f"sessions/v2/{SESSION}/transcript")?
  Ok([entry.name for entry in entries] |> sort())
}

pure has_secret(text: Str) -> Bool {
  let lowered = text.lower()
  "authorization" in lowered or "api_key" in lowered or "bearer " in lowered or "password" in lowered or "secret" in lowered
}

proc scenario_parity(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let policy: Map[Any] = {read: "allow", "*": "deny"}
  let home_j = dir / "journal"
  home_j.mkdir()
  let ask = make_ask(port, f"{work}", home_j, policy, ["read_file"], 4, "read note")?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  let control = dir / "control"
  control.mkdir()
  let store_j = journal.begin(home_j, f"{work}", SESSION, ask.provider, ask.model, false)?
  let outcome_j = xfxr.session_turn(ask, xfxr.cli_hooks(), [], control, null)?
  let history_j = journal.history(store_j)?

  let home_c = dir / "compact"
  home_c.mkdir()
  let outcome_c = drive_compact(home_c, config, "read note")?
  let committed_c = checkpoint.load(home_c, SESSION, false)?
  let compact_outcome = json.decode(json.encode(outcome_c)?)?

  let home_x = dir / "xd"
  home_x.mkdir()
  let owner = xdrt.open(dir / "parity.xd", xd_driver.kinds())?
  let input = xd_driver.turn_input(SESSION, "read note", home_x, config)?
  let child = model.Child(name: "turn", kind: xd_driver.KIND, version: xd_driver.VERSION, input: input)
  assert xdrt.submit(owner.db, child, time.now())? == xdrt.Admitted
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  let row = task_row(owner, "turn")?
  let config_text = json.encode(config)?
  assert "127.0.0.1" in config_text and !has_secret(config_text)
  assert !has_secret(row.input)
  assert !has_secret(row.checkpoint ?? "")
  for effect in xdrt.effects(owner.db, "turn") {
    assert !has_secret(effect.payload)
  }
  xdrt.close(owner)?
  let committed_x = checkpoint.load(home_x, SESSION, false)?

  assert report.status == xd_driver.Done and report.verdict == model.Completed
  assert row.verdict == model.Completed
  let map_j = json.encode(outcome_map(outcome_j))?
  let map_c = json.encode(compact_outcome)?
  let map_x = json.encode(report.outcome)?
  assert map_j == map_c, f"runtime and compact outcomes differ:\n{map_j}\n!=\n{map_c}"
  assert map_j == map_x, f"runtime and xd outcomes differ:\n{map_j}\n!=\n{map_x}"
  assert outcome_j.stop == xfxr.EndTurn and outcome_j.text == "all read"
  assert outcome_j.inputs == 12 and outcome_j.outputs == 3 and outcome_j.steps == 1 and outcome_j.session == SESSION
  assert json.encode(history_j)? == json.encode(committed_c.committed)?
  assert json.encode(history_j)? == json.encode(committed_x.committed)?
  assert history_j.len() == 4
  let cp_c = (home_c / f"sessions/v2/{SESSION}/checkpoint.json").read_text()?
  let cp_x = (home_x / f"sessions/v2/{SESSION}/checkpoint.json").read_text()?
  assert cp_c == cp_x
  assert transcript_names(home_c)? == transcript_names(home_x)?
  assert committed_x.checkpoint.pending == "none"
  assert json.encode(committed_x.checkpoint)?.byte_len() <= checkpoint.MAX_CHECKPOINT
  Ok("")
}

proc scenario_baseline(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let owner = fresh_owner(dir / "turn.xd", input)?
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "end_turn" and outcome.get("text")? == "read and ran"
  assert outcome.get("inputs")? == 12 and outcome.get("outputs")? == 3 and outcome.get("steps")? == 1
  assert outcome.get("session")? == SESSION
  assert (work / "count.txt").read_text()? == "x"
  let submitted = [e for e in xdrt.effects(owner.db, "turn") if e.operation == "provider.submit"]
  assert submitted.len() == 2
  let first = json.decode(submitted[0].payload)?.require(Map[Any])?
  let second = json.decode(submitted[1].payload)?.require(Map[Any])?
  assert first.get("request_id")? == null
  let epoch = first.get("cache_epoch")?.require(Str)?
  assert epoch.starts_with("e1-") and epoch.byte_len() == 15
  assert second.get("request_id")? == "chat-tool" and second.get("cache_epoch")? == epoch
  for effect in xdrt.effects(owner.db, "turn") {
    if effect.operation != "provider.submit" {
      let meta = json.decode(effect.payload)?.require(Map[Any])?
      assert meta.get("request_id")? == null and meta.get("cache_epoch")? == null
    }
  }
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.len() == 5
  xdrt.close(owner)?
  Ok(json.encode({outcome: report.outcome, history: saved.committed})?)
}

proc scenario_crash(port: Int, dir: Path, work: Path, expected_outcome: Str, expected_history: Str, point: xd_driver.CrashPoint, operation: Str?) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(point, operation))?
  assert crashed.status == xd_driver.Crashed and crashed.point == point
  let reopened = reopen_owner(store_path)?
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  verify_turn(report, home, expected_outcome, expected_history)?
  assert (work / "count.txt").read_text()? == "x"
  xdrt.close(reopened)?
  Ok("")
}

proc scenario_reconcile_crash(port: Int, dir: Path, work: Path, expected_outcome: Str, expected_history: Str) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let first = xd_driver.drive(owner, "turn", crash_options(.PerformCall, "provider.submit"))?
  assert first.status == xd_driver.Crashed and first.point == xd_driver.PerformCall
  let second_owner = reopen_owner(store_path)?
  let second = xd_driver.drive(second_owner, "turn", crash_options(.Reconcile, "provider.submit"))?
  assert second.status == xd_driver.Crashed and second.point == xd_driver.Reconcile
  let third_owner = reopen_owner(store_path)?
  let report = xd_driver.drive(third_owner, "turn", xd_driver.options())?
  verify_turn(report, home, expected_outcome, expected_history)?
  assert (work / "count.txt").read_text()? == "x"
  xdrt.close(third_owner)?
  Ok("")
}

proc scenario_unknown(port: Int, dir: Path, work: Path, expected_outcome: Str, expected_history: Str, operation: Str) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.BeforeCall, operation))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.BeforeCall
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert idle.status == xd_driver.Idle
  let open = xdrt.unresolved(reopened.db)?
  assert open.len() == 1
  if operation == "tool.shell" {
    let exists = (work / "count.txt").exists() ?? false
    assert !exists
  }
  xdrt.resolve(reopened.db, "turn", open[0].number, model.NotApplied("fixture: effect never started"), time.now())?
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  verify_turn(report, home, expected_outcome, expected_history)?
  assert (work / "count.txt").read_text()? == "x"
  xdrt.close(reopened)?
  Ok("")
}

type PermissionSetup = {home: Path, owner: xdrt.Owner, key: Str}

proc permission_setup(port: Int, dir: Path, work: Path, prompt: Str) -> Result[PermissionSetup, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_ask_input(port, work, home, prompt)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.AwaitCommit, null))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.AwaitCommit
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", {...xd_driver.options(), stop_on_idle: true})?
  assert idle.status == xd_driver.Idle and idle.due != null
  let row = task_row(reopened, "turn")?
  assert row.phase == .Sleeping
  let key = check_ref_field(reopened, "turn", "permission_key")?
  Ok(PermissionSetup(home:, owner: reopened, key:))
}

proc verify_permission(report: xd_driver.Report, home: Path, expected_text: Str, allowed: Bool) -> Result[Unit, Error] {
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "end_turn" and outcome.get("text")? == expected_text
  assert outcome.get("session")? == SESSION and outcome.get("steps")? == 1
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.len() == 4
  let history = json.encode(saved.committed)?
  if allowed {
    assert "<path>note.txt</path>" in history and "<content>" in history
  } else {
    assert "tool_permission_denied" in history and !("note body" in history)
  }
  Ok(())
}

proc scenario_permission_allow(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let setup = permission_setup(port, dir, work, "approve note")?
  let visit = gate.enter(dir / "turn.xd")?
  let delivered = xdrt.signal(visit.db, "turn", setup.key, "allow", time.now())?
  gate.leave(visit)?
  assert delivered == xdrt.Delivered
  let report = xd_driver.drive(setup.owner, "turn", xd_driver.options())?
  verify_permission(report, setup.home, "approved reply", true)?
  xdrt.close(setup.owner)?
  Ok("")
}

proc scenario_permission_deny(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let setup = permission_setup(port, dir, work, "deny note")?
  let delivered = xdrt.signal(setup.owner.db, "turn", setup.key, "deny", time.now())?
  assert delivered == xdrt.Delivered
  let report = xd_driver.drive(setup.owner, "turn", xd_driver.options())?
  verify_permission(report, setup.home, "denied reply", false)?
  xdrt.close(setup.owner)?
  Ok("")
}

proc scenario_permission_expired(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_ask_input(port, work, home, "expire note")?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let options = {...crash_options(.AwaitCommit, null), permission_timeout_ms: 0}
  let crashed = xd_driver.drive(owner, "turn", options)?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.AwaitCommit
  let reopened = reopen_owner(store_path)?
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  verify_permission(report, home, "expired reply", false)?
  xdrt.close(reopened)?
  Ok("")
}

proc scenario_cancellation(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_ask_input(port, work, home, "cancel note")?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.AwaitCommit, null))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.AwaitCommit
  let reopened = reopen_owner(store_path)?
  let cancelled = xdrt.cancel(reopened.db, "turn", "fixture cancel")?
  assert cancelled == xdrt.Marked
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Cancelled
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "cancelled" and outcome.get("text")? == ""
  assert outcome.get("session")? == SESSION and outcome.get("steps")? == 0
  assert outcome.get("inputs")? == 0 and outcome.get("outputs")? == 0
  assert outcome.get("calls")? == []
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.committed.is_empty() and saved.checkpoint.pending == "none"
  assert saved.checkpoint.committed_count == 0 and saved.checkpoint.count == 0
  xdrt.close(reopened)?
  Ok("")
}

proc scenario_parity_multi(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home_j = dir / "journal"
  home_j.mkdir()
  let policy: Map[Any] = {read: "allow", edit: "allow", shell: "deny", "*": "deny"}
  let ask = make_ask(port, f"{work}", home_j, policy, ["read_file", "write_file", "shell"], 4, "multi turn")?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  let control = dir / "control"
  control.mkdir()
  let store_j = journal.begin(home_j, f"{work}", SESSION, ask.provider, ask.model, false)?
  let outcome_j = xfxr.session_turn(ask, xfxr.cli_hooks(), [], control, null)?
  let history_j = journal.history(store_j)?
  let home_c = dir / "compact"
  home_c.mkdir()
  let outcome_c = drive_compact(home_c, config, "multi turn")?
  let committed_c = checkpoint.load(home_c, SESSION, false)?
  let home_x = dir / "xd"
  home_x.mkdir()
  let owner = xdrt.open(dir / "multi.xd", xd_driver.kinds())?
  let input = multi_input(port, work, home_x)?
  let child = model.Child(name: "turn", kind: xd_driver.KIND, version: xd_driver.VERSION, input: input)
  assert xdrt.submit(owner.db, child, time.now())? == xdrt.Admitted
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  xdrt.close(owner)?
  let committed_x = checkpoint.load(home_x, SESSION, false)?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let map_j = json.encode(outcome_map(outcome_j))?
  let map_c = json.encode(json.decode(json.encode(outcome_c)?)?)?
  let map_x = json.encode(report.outcome)?
  assert map_j == map_c, f"multi runtime and compact outcomes differ:\n{map_j}\n!=\n{map_c}"
  assert map_j == map_x, f"multi runtime and xd outcomes differ:\n{map_j}\n!=\n{map_x}"
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("text")? == "multi done"
  let history_text = json.encode(history_j)?
  assert "tool_permission_denied" in history_text
  assert "note body" in history_text
  assert json.encode(history_j)? == json.encode(committed_c.committed)?
  assert json.encode(history_j)? == json.encode(committed_x.committed)?
  assert history_j.len() == 6
  assert (work / "out.txt").read_text()? == "written multi"
  assert json.encode(committed_c.checkpoint)? == json.encode(committed_x.checkpoint)?
  let cp_c = (home_c / f"sessions/v2/{SESSION}/checkpoint.json").read_text()?
  let cp_x = (home_x / f"sessions/v2/{SESSION}/checkpoint.json").read_text()?
  assert cp_c == cp_x
  assert transcript_names(home_c)? == transcript_names(home_x)?
  assert committed_x.checkpoint.pending == "none"
  Ok("")
}

proc scenario_content_absence(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  (work / "note.txt").write(f"{TOOL_MARKER}\n")
  let home = dir / "home"
  home.mkdir()
  let input = marked_input(port, work, home)?
  let owner = fresh_owner(dir / "turn.xd", input)?
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("text")? == ASSISTANT_MARKER
  let saved = checkpoint.load(home, SESSION, false)?
  let history = json.encode(saved.committed)?
  assert PROMPT_MARKER in history and TOOL_MARKER in history and ASSISTANT_MARKER in history
  let session_dir = home / f"sessions/v2/{SESSION}"
  let request_text = (session_dir / "request.json").read_text()?
  assert PROMPT_MARKER in request_text and SYSTEM_MARKER in request_text and URL_MARKER in request_text
  let outcome_text = (session_dir / "outcome.json").read_text()?
  assert ASSISTANT_MARKER in outcome_text
  let texts = xd_texts(owner, "turn")?
  assert_absent(texts, [PROMPT_MARKER, SYSTEM_MARKER, URL_MARKER, TOOL_MARKER, ASSISTANT_MARKER], "xd store")
  assert !has_secret(texts.join("\n"))
  let input_fields = json.decode(task_row(owner, "turn")?.input)?.require(Map[Any])?
  assert input_fields.get("v")? == 1 and input_fields.get("session")? == SESSION
  let largest = max_bytes_of(texts)
  assert largest < MAX_XD_VALUE, f"xd value {largest} bytes"
  xdrt.close(owner)?
  let doubt_home = dir / "doubt"
  doubt_home.mkdir()
  let doubt_input = marked_input(1, work, doubt_home)?
  let doubt_owner = fresh_owner(dir / "doubt.xd", doubt_input)?
  let doubt_idle = xd_driver.drive(doubt_owner, "turn", {...xd_driver.options(), stop_on_idle: true})?
  assert doubt_idle.status == xd_driver.Idle
  let doubt_effects = xdrt.effects(doubt_owner.db, "turn")?
  assert doubt_effects.len() == 1
  let note = doubt_effects[0].note ?? ""
  assert !note.is_empty() and "refused" in note.lower(), f"unexpected executor error note: {note}"
  let doubt_texts = xd_texts(doubt_owner, "turn")?
  assert_absent(doubt_texts, [PROMPT_MARKER, SYSTEM_MARKER, URL_MARKER, TOOL_MARKER, ASSISTANT_MARKER], "xd doubt store")
  assert max_bytes_of(doubt_texts) < MAX_XD_VALUE
  xdrt.close(doubt_owner)?
  Ok("")
}

proc scenario_oversized(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let owner = fresh_owner(dir / "turn.xd", input)?
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  let text = outcome.get("text")?.require(Str)?
  assert text.byte_len() == 70000
  let calls = outcome.get("calls")?.require(List[Any])?
  assert calls.len() == 2
  var total = 0
  for entry in calls {
    let fields = entry.require(Map[Any])?
    let result = fields.get("result")?.require(Map[Any])?
    let result_text = result.get("text")?.require(Str)?
    total += result_text.byte_len()
  }
  assert total > 65536, f"tool output total {total}"
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.len() == 5
  let committed_text = json.encode(saved.committed)?
  assert committed_text.byte_len() > 65536
  let outcome_record = (home / f"sessions/v2/{SESSION}/outcome.json").read_text()?
  assert outcome_record.byte_len() > 65536
  let texts = xd_texts(owner, "turn")?
  let largest = max_bytes_of(texts)
  assert largest < MAX_XD_VALUE, f"xd value {largest} bytes"
  let row = task_row(owner, "turn")?
  let value_text = row.value ?? ""
  assert "\"kind\":\"outcome\"" in value_text
  for effect in xdrt.effects(owner.db, "turn") {
    assert effect.payload.byte_len() < MAX_XD_VALUE
    if let result = effect.result { assert result.byte_len() < MAX_XD_VALUE }
  }
  xdrt.close(owner)?
  Ok("")
}

proc scenario_unknown_applied_provider(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.BeforeCall, "provider.submit"))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.BeforeCall
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert idle.status == xd_driver.Idle
  let open = xdrt.unresolved(reopened.db)?
  assert open.len() == 1
  let reply = step.Reply(text: "applied reply", calls: [], inputs: 10, outputs: 4, accounted: true, limited: false)
  xdrt.resolve(reopened.db, "turn", open[0].number, model.Applied(reply), time.now())?
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "end_turn" and outcome.get("text")? == "applied reply"
  assert outcome.get("inputs")? == 10 and outcome.get("outputs")? == 4
  assert outcome.get("steps")? == 0 and outcome.get("session")? == SESSION and outcome.get("calls")? == []
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.len() == 2
  assert "applied reply" in (json.encode(saved.committed)?)
  xdrt.close(reopened)?
  Ok("")
}

proc scenario_unknown_applied_tool(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = read_shell_input(port, work, home)?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.BeforeCall, "tool.shell"))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.BeforeCall
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert idle.status == xd_driver.Idle
  let open = xdrt.unresolved(reopened.db)?
  assert open.len() == 1
  assert !((work / "count.txt").exists() ?? false)
  let arguments: Map[Any] = {action: "run", command: "printf x >> count.txt"}
  let applied = step.ToolOutcome(arguments:, success: true, text: "applied shell output")
  xdrt.resolve(reopened.db, "turn", open[0].number, model.Applied(applied), time.now())?
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "end_turn" and outcome.get("text")? == "read and ran"
  assert outcome.get("inputs")? == 12 and outcome.get("outputs")? == 3
  assert outcome.get("steps")? == 1 and outcome.get("session")? == SESSION
  assert !((work / "count.txt").exists() ?? false)
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.len() == 5
  assert "applied shell output" in (json.encode(saved.committed)?)
  xdrt.close(reopened)?
  Ok("")
}

proc scenario_rejected_waiting_permission(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input = shell_ask_input(port, work, home, "reject shell")?
  let store_path = dir / "turn.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.AwaitCommit, null))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.AwaitCommit
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", {...xd_driver.options(), stop_on_idle: true})?
  assert idle.status == xd_driver.Idle and idle.due != null
  let key = check_ref_field(reopened, "turn", "permission_key")?
  let delivered = xdrt.signal(reopened.db, "turn", key, "allow", time.now())?
  assert delivered == xdrt.Delivered
  let crashed2 = xd_driver.drive(reopened, "turn", crash_options(.PerformCommit, "tool.shell"))?
  assert crashed2.status == xd_driver.Crashed and crashed2.point == xd_driver.PerformCommit
  let starter = reopen_owner(store_path)?
  match xdrt.next(starter, time.now())? {
    xdrt.Perform(_) => ()
    else => fail "expected an xd Perform turn"
  }
  xdrt.close(starter)?
  var current = reopen_owner(store_path)?
  var probes = 0
  while probes < xdrt.PROBES {
    let crashed3 = xd_driver.drive(current, "turn", crash_options(.Reconcile, "tool.shell"))?
    assert crashed3.status == xd_driver.Crashed and crashed3.point == xd_driver.Reconcile
    probes += 1
    current = reopen_owner(store_path)?
  }
  let unknown_idle = xd_driver.drive(current, "turn", {...xd_driver.options(), stop_on_idle: true})?
  assert unknown_idle.status == xd_driver.Idle
  assert !((work / "count.txt").exists() ?? false)
  let open = xdrt.unresolved(current.db)?
  assert open.len() == 1
  xdrt.resolve(current.db, "turn", open[0].number, model.Rejected("fixture: rejected after crash"), time.now())?
  let report = xd_driver.drive(current, "turn", xd_driver.options())?
  assert report.status == xd_driver.Done and report.verdict == model.Failed
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "refused" and outcome.get("text")? == ""
  assert outcome.get("session")? == SESSION
  let final_row = task_row(current, "turn")?
  assert final_row.phase == .Done and final_row.verdict == model.Failed
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.is_empty()
  xdrt.close(current)?
  Ok("")
}

proc effect_record_names(home: Path) -> Result[List[Str], Error] {
  let entries = fs.children(home / f"sessions/v2/{SESSION}")?
  Ok([entry.name for entry in entries if entry.name.starts_with("effect-")] |> sort())
}

proc allow_emit(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] -> Result[Unit, Error] {
  let _ = control
  let _ = session
  let _ = mode
  let _ = event
  Ok(())
}

proc allow_decide(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error] {
  let _ = control
  let _ = session
  let _ = policy
  let _ = interactive
  let _ = deadline
  let _ = key
  let _ = path
  let _ = raw_input
  let _ = tool_name
  let _ = tool_kind
  Ok(permission.Allow)
}

proc allow_cancelled(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool {
  let _ = control
  let _ = session
  false
}

proc scenario_limit(port: Int, dir: Path, work: Path, steps: Int, expected_stop: Str, expected_text: Str, expected_inputs: Int, expected_outputs: Int) -> Result[Str, Error] {
  let policy: Map[Any] = {read: "allow", "*": "deny"}
  let prompt = "read note"
  let home_j = dir / "journal"
  home_j.mkdir()
  let ask = make_ask(port, f"{work}", home_j, policy, ["read_file"], steps, prompt)?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  let control = dir / "control"
  control.mkdir()
  let _ = journal.begin(home_j, f"{work}", SESSION, ask.provider, ask.model, false)?
  let outcome_j = xfxr.session_turn(ask, xfxr.cli_hooks(), [], control, null)?
  let home_x = dir / "xd"
  home_x.mkdir()
  let input = xd_driver.turn_input(SESSION, prompt, home_x, config)?
  let owner = fresh_owner(dir / "limit.xd", input)?
  let report = xd_driver.drive(owner, "turn", xd_driver.options())?
  xdrt.close(owner)?
  assert report.status == xd_driver.Done and report.verdict == model.Failed
  let map_j = json.encode(outcome_map(outcome_j))?
  let map_x = json.encode(report.outcome)?
  assert map_j == map_x, f"limit runtime and xd outcomes differ:\n{map_j}\n!=\n{map_x}"
  let outcome = report.outcome.require(Map[Any])?
  let stop = outcome.get("stop")?.require(Str)?
  assert stop == expected_stop, f"unexpected stop: {stop}"
  assert outcome.get("text")? == expected_text
  assert outcome.get("inputs")? == expected_inputs and outcome.get("outputs")? == expected_outputs
  assert outcome.get("steps")? == 1
  let saved = checkpoint.load(home_x, SESSION, false)?
  assert saved.checkpoint.pending == "none" and saved.committed.is_empty()
  assert effect_record_names(home_x)?.is_empty()
  Ok("")
}

proc scenario_max_tokens(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  scenario_limit(port, dir, work, 4, "max_tokens", "partial answer", 7, 3)
}

proc scenario_max_turn_requests(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  scenario_limit(port, dir, work, 2, "max_turn_requests", "", 0, 0)
}

proc scenario_repeat_call_commit(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input1 = read_shell_input(port, work, home)?
  let owner1 = fresh_owner(dir / "turn1.xd", input1)?
  let first = xd_driver.drive(owner1, "turn", xd_driver.options())?
  assert first.status == xd_driver.Done and first.verdict == model.Completed
  let outcome1 = first.outcome.require(Map[Any])?
  assert outcome1.get("text")? == "first done"
  xdrt.close(owner1)?
  assert effect_record_names(home)?.is_empty()
  (work / "note.txt").write("second note body")
  let input2 = read_shell_input(port, work, home)?
  let owner2 = fresh_owner(dir / "turn2.xd", input2)?
  let second = xd_driver.drive(owner2, "turn", xd_driver.options())?
  assert second.status == xd_driver.Done and second.verdict == model.Completed
  let outcome2 = second.outcome.require(Map[Any])?
  assert outcome2.get("text")? == "second done"
  xdrt.close(owner2)?
  let saved = checkpoint.load(home, SESSION, false)?
  assert saved.committed.len() == 8 and saved.checkpoint.pending == "none"
  let history = json.encode(saved.committed)?
  assert "second note body" in history
  assert effect_record_names(home)?.is_empty()
  Ok("")
}

proc scenario_repeat_call_abort(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let home = dir / "home"
  home.mkdir()
  let input1 = read_shell_input(port, work, home)?
  let owner1 = fresh_owner(dir / "turn1.xd", input1)?
  let first = xd_driver.drive(owner1, "turn", xd_driver.options())?
  assert first.status == xd_driver.Done and first.verdict == model.Failed
  let outcome1 = first.outcome.require(Map[Any])?
  assert outcome1.get("stop")? == "max_tokens" and outcome1.get("text")? == "partial answer"
  xdrt.close(owner1)?
  let saved1 = checkpoint.load(home, SESSION, false)?
  assert saved1.committed.is_empty() and saved1.checkpoint.pending == "none"
  assert effect_record_names(home)?.is_empty()
  (work / "note.txt").write("after abort body")
  let input2 = read_shell_input(port, work, home)?
  let owner2 = fresh_owner(dir / "turn2.xd", input2)?
  let second = xd_driver.drive(owner2, "turn", xd_driver.options())?
  assert second.status == xd_driver.Done and second.verdict == model.Completed
  let outcome2 = second.outcome.require(Map[Any])?
  assert outcome2.get("text")? == "retried done"
  xdrt.close(owner2)?
  let saved2 = checkpoint.load(home, SESSION, false)?
  assert saved2.committed.len() == 4 and saved2.checkpoint.pending == "none"
  assert "after abort body" in (json.encode(saved2.committed)?)
  assert effect_record_names(home)?.is_empty()
  Ok("")
}

proc scenario_parity_permission(port: Int, dir: Path, work: Path) -> Result[Str, Error] {
  let policy: Map[Any] = {read: "ask", "*": "deny"}
  let prompt = "approve note"
  let home_j = dir / "journal"
  home_j.mkdir()
  let ask = make_ask(port, f"{work}", home_j, policy, ["read_file"], 4, prompt)?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host), "")?
  children.close(host)
  let control = dir / "control"
  control.mkdir()
  let store_j = journal.begin(home_j, f"{work}", SESSION, ask.provider, ask.model, false)?
  let hooks = xfxr.Hooks(emit: allow_emit, decide: allow_decide, cancelled: allow_cancelled)
  let outcome_j = xfxr.session_turn(ask, hooks, [], control, null)?
  let history_j = journal.history(store_j)?
  let home_x = dir / "xd"
  home_x.mkdir()
  let input = xd_driver.turn_input(SESSION, prompt, home_x, config)?
  let store_path = dir / "perm.xd"
  let owner = fresh_owner(store_path, input)?
  let crashed = xd_driver.drive(owner, "turn", crash_options(.AwaitCommit, null))?
  assert crashed.status == xd_driver.Crashed and crashed.point == xd_driver.AwaitCommit
  let reopened = reopen_owner(store_path)?
  let idle = xd_driver.drive(reopened, "turn", {...xd_driver.options(), stop_on_idle: true})?
  assert idle.status == xd_driver.Idle and idle.due != null
  let key = check_ref_field(reopened, "turn", "permission_key")?
  let delivered = xdrt.signal(reopened.db, "turn", key, "allow", time.now())?
  assert delivered == xdrt.Delivered
  let report = xd_driver.drive(reopened, "turn", xd_driver.options())?
  xdrt.close(reopened)?
  assert report.status == xd_driver.Done and report.verdict == model.Completed
  let map_j = json.encode(outcome_map(outcome_j))?
  let map_x = json.encode(report.outcome)?
  assert map_j == map_x, f"permission runtime and xd outcomes differ:\n{map_j}\n!=\n{map_x}"
  let outcome = report.outcome.require(Map[Any])?
  assert outcome.get("stop")? == "end_turn" and outcome.get("text")? == "approved reply"
  let committed_x = checkpoint.load(home_x, SESSION, false)?
  assert json.encode(history_j)? == json.encode(committed_x.committed)?
  Ok("")
}

proc run_scenario(name: Str, port: Int, dir: Path, work: Path, expected_outcome: Str, expected_history: Str) -> Result[Str, Error] {
  if name == "parity" { return scenario_parity(port, dir, work) }
  if name == "parity_multi" { return scenario_parity_multi(port, dir, work) }
  if name == "baseline" { return scenario_baseline(port, dir, work) }
  if name == "crash_after_commit_provider" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .PerformCommit, "provider.submit") }
  if name == "crash_after_commit_tool" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .PerformCommit, "tool.shell") }
  if name == "crash_after_call_provider" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .PerformCall, "provider.submit") }
  if name == "crash_after_call_read" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .PerformCall, "tool.read_file") }
  if name == "crash_after_call_tool" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .PerformCall, "tool.shell") }
  if name == "crash_after_settle" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .Settle, "provider.submit") }
  if name == "crash_after_finish" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .FinishCommit, null) }
  if name == "crash_reconcile" { return scenario_reconcile_crash(port, dir, work, expected_outcome, expected_history) }
  if name == "unknown_before_call_provider" { return scenario_unknown(port, dir, work, expected_outcome, expected_history, "provider.submit") }
  if name == "unknown_before_call_tool" { return scenario_unknown(port, dir, work, expected_outcome, expected_history, "tool.shell") }
  if name == "unknown_resolved_applied_provider" { return scenario_unknown_applied_provider(port, dir, work) }
  if name == "unknown_resolved_applied_tool" { return scenario_unknown_applied_tool(port, dir, work) }
  if name == "repeatable_before_call_read" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .BeforeCall, "tool.read_file") }
  if name == "permission_allow_after_restart" { return scenario_permission_allow(port, dir, work) }
  if name == "permission_deny_after_restart" { return scenario_permission_deny(port, dir, work) }
  if name == "permission_expired" { return scenario_permission_expired(port, dir, work) }
  if name == "permission_rejected_after_crash" { return scenario_rejected_waiting_permission(port, dir, work) }
  if name == "cancellation" { return scenario_cancellation(port, dir, work) }
  if name == "content_absence" { return scenario_content_absence(port, dir, work) }
  if name == "oversized_values" { return scenario_oversized(port, dir, work) }
  if name == "max_tokens" { return scenario_max_tokens(port, dir, work) }
  if name == "max_turn_requests" { return scenario_max_turn_requests(port, dir, work) }
  if name == "repeat_call_after_commit" { return scenario_repeat_call_commit(port, dir, work) }
  if name == "repeat_call_after_abort" { return scenario_repeat_call_abort(port, dir, work) }
  if name == "parity_permission" { return scenario_parity_permission(port, dir, work) }
  fail f"unknown scenario {name}"
}

proc main() -> Result[Unit, Error] {
  tempdir root {
    var expected_outcome = ""
    var expected_history = ""
    for name in SCENARIOS {
      let dir = root / name
      dir.mkdir()
      let work = dir / "work"
      work.mkdir()
      (work / "note.txt").write("note body")
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let responses = scenario_responses(name)?
      let expected_requests = responses.len()
      let jobs = cd (work) {
        [0, 1] |> par-map(jobs: 2) { |index|
          if index == 0 {
            "SERVER:" + json.encode(serve_script(listener, responses)?)?
          } else {
            "CLIENT:" + run_scenario(name, port, dir, work, expected_outcome, expected_history)?
          }
        } |> collect()
      }?
      let server_text = jobs[0]
      let bodies = json.decode(server_text.byte_slice(7))?.require(List[Any])?
      assert bodies.len() == expected_requests, f"{name}: {bodies.len()} provider requests, expected {expected_requests}"
      let client_text = jobs[1]
      if name == "baseline" {
        let summary = json.decode(client_text.byte_slice(7))?.require(Map[Any])?
        expected_outcome = json.encode(summary.get("outcome")?)?
        expected_history = json.encode(summary.get("history")?)?
      }
      let line = f"D4 {name} ok"
      print $line
    }
  }
  Ok(())
}

main()
