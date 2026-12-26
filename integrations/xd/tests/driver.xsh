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
const SCENARIOS = [
  "parity",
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
  "repeatable_before_call_read",
  "permission_allow_after_restart",
  "permission_deny_after_restart",
  "permission_expired",
  "cancellation",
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
    steps:, timeout: 10s, timeout_ms: 10000, rules:, policy:, workspace:, mcp_limit: 8, system: "", tools:))
}

proc read_call() -> step.ToolCall {
  step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
}

proc shell_call() -> step.ToolCall {
  step.ToolCall(id: "call-2", name: "shell", arguments: "{\"action\":\"run\",\"command\":\"printf x >> count.txt\"}")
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
  if name == "baseline" or name == "crash_after_commit_provider" or name == "crash_after_commit_tool"
    or name == "crash_after_call_provider" or name == "crash_after_call_read" or name == "crash_after_call_tool"
    or name == "crash_after_settle" or name == "crash_reconcile" or name == "crash_after_finish"
    or name == "unknown_before_call_provider" or name == "unknown_before_call_tool"
    or name == "repeatable_before_call_read" {
    return responses_read_shell()
  }
  if name == "permission_allow_after_restart" { return responses_permission("approved reply") }
  if name == "permission_deny_after_restart" { return responses_permission("denied reply") }
  if name == "permission_expired" { return responses_permission("expired reply") }
  if name == "cancellation" { return Ok([tool_sse([read_call()])?]) }
  fail f"unknown scenario {name}"
}

proc read_shell_input(port: Int, work: Path, home: Path) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "allow", shell: "allow", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["read_file", "shell"], 4, "read and run")?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host))?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, "read and run", home, config))
}

proc read_ask_input(port: Int, work: Path, home: Path, prompt: Str) -> Result[xd_driver.TurnInput, Error] {
  let policy: Map[Any] = {read: "ask", "*": "deny"}
  let ask = make_ask(port, f"{work}", home, policy, ["read_file"], 4, prompt)?
  let host = children.prepare([], 8)?
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host))?
  children.close(host)
  Ok(xd_driver.turn_input(SESSION, prompt, home, config))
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
  let config = step.config_of(ask, SESSION, f"{work}", children.schemas(host))?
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
  let input = xd_driver.turn_input(SESSION, "read note", home_x, config)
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

proc run_scenario(name: Str, port: Int, dir: Path, work: Path, expected_outcome: Str, expected_history: Str) -> Result[Str, Error] {
  if name == "parity" { return scenario_parity(port, dir, work) }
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
  if name == "repeatable_before_call_read" { return scenario_crash(port, dir, work, expected_outcome, expected_history, .BeforeCall, "tool.read_file") }
  if name == "permission_allow_after_restart" { return scenario_permission_allow(port, dir, work) }
  if name == "permission_deny_after_restart" { return scenario_permission_deny(port, dir, work) }
  if name == "permission_expired" { return scenario_permission_expired(port, dir, work) }
  if name == "cancellation" { return scenario_cancellation(port, dir, work) }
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
