##! Optional durable driver that runs one XFX turn as one xd task.
##!
##! The driver maps the XFX reducer actions to xd moves, executes effects through
##! `turn.exec`, and keeps the conversation, turn request, effect results and outcome
##! in the compact XFX checkpoint store. An xd checkpoint holds only a small reference
##! (session, home, effect metadata and, while waiting, the permission request key);
##! effects and finish settle xd with compact receipts that point at XFX records.

use bytes
use fs
use hash
use json
use mcp.children
use permission.rules as permission
use random
use session.checkpoint
use time
use turn.exec
use turn.step
use xd.gate
use xd.model
use xd.runtime

## Task kind registered by an owner that runs XFX turns.
export const KIND = "xfx.turn"
## Task kind version understood by this driver.
export const VERSION = 1

const ATTEMPTS = 3
const RETRY_DELAY_MS = 100
const PERMISSION_DEADLINE_MS = 300000
const SUBMIT_OPERATION = "provider.submit"
const STORE_READ_BYTES = 4194304

## Boundary where the fixture can crash the owner before continuing.
export enum CrashPoint: Str {
  PerformCommit = "perform_commit",
  AwaitCommit = "await_commit",
  BeforeCall = "before_call",
  PerformCall = "perform_call",
  Settle = "settle",
  Reconcile = "reconcile",
  FinishCommit = "finish_commit",
}

## What one `drive` call ended with.
export enum ReportStatus: Str { Done = "done", Crashed = "crashed", Idle = "idle" }

## Root task input: a small reference to one turn stored in an XFX home.
export type TurnInput = {v: Int, session: Str, home: Str}

type TurnRequest = {v: Int, session: Str, prompt: Str, config: step.Config, turn: Str}
type Receipt = {v: Int, kind: Str, effect_id: Str, key: Str, digest: Str}

type ResultRecord = {v: Int, session: Str, turn: Str, effect_id: Str, key: Str, kind: Str, value: Any}
type StoredResult = {record: ResultRecord, digest: Str}

## Knobs for `drive`; `options()` returns the defaults, and visitors are controlled through `xd.gate`.
export type Options = {
  crash_at: CrashPoint?,
  crash_operation: Str?,
  stop_on_idle: Bool,
  store_path: Path?,
  permission_timeout_ms: Int?,
}

## Driver-owned failure: the owner was killed on purpose at `point`.
export error DriverError = Crashed(point: CrashPoint)

## What one `drive` call ended with: a finished task, a crash injection, or a sleeping task.
export type Report = {
  status: ReportStatus,
  point: CrashPoint?,
  outcome: Any,
  verdict: model.Verdict?,
  due: Int?,
}

## Default settings: no crash injection, real gate and permission deadline.
export pure options() -> Options {
  Options(crash_at: null, crash_operation: null, stop_on_idle: false, store_path: null, permission_timeout_ms: null)
}

## Task kinds this driver runs.
export pure kinds() -> List[runtime.Kind] {
  [runtime.Kind(name: KIND, oldest: VERSION, current: VERSION)]
}

pure valid_session(session: Str) -> Bool {
  rx"^[A-Za-z0-9_-]{1,128}$".matches(session)
}

pure valid_turn(turn: Str) -> Bool {
  rx"^[0-9a-f]{32}$".matches(turn)
}

proc request_rel(session: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fp"sessions/v2/{session}/request.json".require()?
}

proc outcome_rel(session: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fp"sessions/v2/{session}/outcome.json".require()?
}

proc result_rel(session: Str, turn: Str, key: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fail "invalid turn id" unless valid_turn(turn)
  fail "invalid effect key" unless rx"^[0-9a-f]{64}$".matches(key)
  fp"sessions/v2/{session}/effect-{turn}-{key}.json".require()?
}

proc checkpoint_exists(home: Path, session: Str) -> Bool {
  valid_session(session) and ((home / f"sessions/v2/{session}/checkpoint.json").exists() ?? false)
}

proc write_result(home: Path, session: Str, turn: Str, effect_id: Str, effect_key: Str, kind: Str, value: Any) -> Result[Receipt, Error] {
  fail "unsupported result kind" unless kind == "reply" or kind == "tool"
  let root = fs.open_root(home)?
  let record = ResultRecord(v: 1, session:, turn:, effect_id:, key: effect_key, kind:, value:)
  let text = json.encode(record)?
  root.write_atomic(result_rel(session, turn, effect_key)?, text, mode: 0o600, replace: "regular_or_absent")
  Ok(Receipt(v: 1, kind:, effect_id:, key: effect_key, digest: hash.sha256(bytes.from_text(text)).hex()))
}

proc load_result(home: Path, session: Str, turn: Str, key: Str, expected: Str?) -> Result[StoredResult?, Error] {
  let root = fs.open_root(home)?
  let rel = result_rel(session, turn, key)?
  if !(root.exists(rel) ?? false) { return Ok(null) }
  let snapshot = root.read_regular(rel, max_bytes: STORE_READ_BYTES)?
  let text = snapshot.data as Str
  let digest = hash.sha256(bytes.from_text(text)).hex()
  if expected != null {
    let wanted = expected ?? ""
    fail "result record digest mismatch" unless wanted == digest
  }
  let fields = json.decode(text)?.require(Map[Any])?
  fail "unsupported result record" unless (fields.get("v") ?? 0) == 1
  fail "result record session mismatch" unless fields.get("session")?.require(Str)? == session
  fail "result record turn mismatch" unless fields.get("turn")?.require(Str)? == turn
  fail "result record key mismatch" unless fields.get("key")?.require(Str)? == key
  let effect_id = fields.get("effect_id")?.require(Str)?
  let kind = fields.get("kind")?.require(Str)?
  let value = fields.get("value") ?? null
  let record = ResultRecord(v: 1, session:, turn:, effect_id:, key:, kind:, value:)
  Ok(StoredResult(record:, digest:))
}

proc parse_receipt(value: Any) -> Result[Receipt?, Error] {
  if let Ok(fields) = value.require(Map[Any]) {
    if "v" in fields and "kind" in fields and "effect_id" in fields and "key" in fields and "digest" in fields {
      let receipt = value.require(Receipt)?
      fail "unsupported receipt version" unless receipt.v == 1
      return Ok(receipt)
    }
  }
  Ok(null)
}

pure receipt_of_stored(stored: StoredResult, effect_id: Str) -> Receipt {
  let record = stored.record
  Receipt(v: 1, kind: record.kind, effect_id:, key: record.key, digest: stored.digest)
}

pure record_kind_for(operation: Str) -> Str {
  if operation == SUBMIT_OPERATION { "reply" } else { "tool" }
}

## Persist the turn request in the XFX session store and return the small task input.
export proc turn_input(session: Str, prompt: Str, home: Path, config: step.Config) -> Result[TurnInput, Error] {
  fail "session mismatch" unless session == config.session
  let rel = request_rel(session)?
  if checkpoint_exists(home, session) {
    let saved = checkpoint.load(home, session, true)?
    fail "checkpoint config mismatch" unless hash.sha256(bytes.from_text(json.encode(config)?)).hex() == saved.checkpoint.config_digest
  } else {
    checkpoint.create(home, session, config)?
  }
  let turn = random.secure_bytes(16)?.hex()
  fail "invalid turn id" unless valid_turn(turn)
  let root = fs.open_root(home)?
  let request = TurnRequest(v: 1, session:, prompt:, config:, turn:)
  root.write_atomic(rel, json.encode(request)?, mode: 0o600, replace: "regular_or_absent")
  Ok(TurnInput(v: 1, session:, home: f"{home}"))
}

proc load_request(home: Path, session: Str) -> Result[TurnRequest, Error] {
  let root = fs.open_root(home)?
  let rel = request_rel(session)?
  fail "missing turn request" unless root.exists(rel) ?? false
  let snapshot = root.read_regular(rel, max_bytes: STORE_READ_BYTES)?
  let fields = json.decode(snapshot.data as Str)?.require(Map[Any])?
  fail "unsupported turn request" unless (fields.get("v") ?? 0) == 1
  let stored_session = fields.get("session")?.require(Str)?
  fail "request session mismatch" unless stored_session == session
  let prompt = fields.get("prompt")?.require(Str)?
  let config = fields.get("config")?.require(step.Config)?
  let turn = fields.get("turn")?.require(Str)?
  fail "request session mismatch" unless config.session == session
  fail "invalid turn id" unless valid_turn(turn)
  Ok(TurnRequest(v: 1, session: stored_session, prompt:, config:, turn:))
}

proc write_outcome(home: Path, session: Str, outcome: step.Outcome) -> Result[Receipt, Error] {
  let root = fs.open_root(home)?
  let text = json.encode({v: 1, session: session, outcome: outcome})?
  root.write_atomic(outcome_rel(session)?, text, mode: 0o600, replace: "regular_or_absent")
  Ok(Receipt(v: 1, kind: "outcome", effect_id: "", key: "", digest: hash.sha256(bytes.from_text(text)).hex()))
}

proc load_outcome(home: Path, session: Str) -> Result[Any, Error] {
  let root = fs.open_root(home)?
  let rel = outcome_rel(session)?
  fail "missing xfx outcome" unless root.exists(rel) ?? false
  let snapshot = root.read_regular(rel, max_bytes: STORE_READ_BYTES)?
  let fields = json.decode(snapshot.data as Str)?.require(Map[Any])?
  fail "unsupported xfx outcome" unless (fields.get("v") ?? 0) == 1
  fail "outcome session mismatch" unless fields.get("session")?.require(Str)? == session
  let stored = fields.get("outcome") ?? null
  fail "missing xfx outcome" when stored == null
  Ok(stored)
}

## Signal key for one permission request: `permit-` plus a 48-hex digest, at most 64 bytes.
export proc permission_key(session: Str, request_id: Str) -> Result[Str, Error] {
  let digest = hash.sha256(bytes.from_text(session + "\n" + request_id)).hex()
  Ok("permit-" + digest.byte_slice(0, 48))
}

type Ref = {
  v: Int,
  session: Str,
  home: Str,
  turn: Str,
  pending: Str,
  phase: Str,
  count: Int,
  head: Str,
  effect_id: Str?,
  effect_key: Str?,
  operation: Str,
  call_id: Str?,
  before_inputs: Int,
  before_outputs: Int,
  before_step: Int,
  permission_id: Str?,
  permission_key: Str?,
}

type EffectMeta = {
  v: Int,
  session: Str,
  home: Str,
  turn: Str,
  effect_id: Str,
  effect_key: Str,
  operation: Str,
  decision: Str?,
  from_permission: Bool,
  call_id: Str?,
  before_inputs: Int,
  before_outputs: Int,
  before_step: Int,
  request_id: Str? = null,
  cache_epoch: Str? = null,
}

type Prepared = {state1: step.State, effect: step.Effect}
type Counts = {count: Int, head: Str}

pure phase_text(value: step.Phase) -> Str {
  match value {
    step.NeedSubmit => "submit"
    step.NeedTool => "tool"
    step.NeedCommit => "commit"
  }
}

pure resting_marker(state: step.State) -> Str {
  match state.phase {
    step.NeedTool => "effect_pending"
    else => "turn_pending"
  }
}

pure policy_of(value: step.Replay) -> model.Policy {
  match value {
    step.Once => model.Once
    step.Keyed => model.Keyed
    step.Repeatable => model.Repeatable
  }
}

pure verdict_of(value: step.Stop) -> model.Verdict {
  match value {
    step.EndTurn => model.Completed
    step.Cancelled => model.Cancelled
    else => model.Failed
  }
}

pure decision_of_text(text: Str) -> permission.Decision {
  match text {
    "allow" => permission.Allow
    "stop" => permission.Stop
    "cancel" => permission.Cancel
    else => permission.Deny
  }
}

proc decision_of_signal(value: Any) -> permission.Decision {
  if let Ok(text) = value.require(Str) {
    return decision_of_text(text)
  }
  permission.Deny
}

proc input_of(raw: Any) -> Result[TurnInput, Error] {
  let fields = raw.require(Map[Any])?
  let v = fields.get("v")?.require(Int)?
  fail "unsupported task input" unless v == 1
  let session = fields.get("session")?.require(Str)?
  let home = fields.get("home")?.require(Str)?
  Ok(TurnInput(v: 1, session:, home:))
}

proc ref_of(raw: Any) -> Result[Ref, Error] {
  if raw == null { fail "missing xd checkpoint reference" }
  Ok(raw.require(Ref)?)
}

proc meta_of(raw: Any) -> Result[EffectMeta, Error] {
  Ok(raw.require(EffectMeta)?)
}

proc crash_owner(owner: runtime.Owner) {
  owner.db.close()
  let lock = owner.lock
  if lock != null { fs.unlock(lock) }
}

proc hit(owner: runtime.Owner, settings: Options, point: CrashPoint, operation: Str?) -> Result[Unit, Error] {
  guard let wanted = settings.crash_at else { return Ok(()) }
  if wanted != point { return Ok(()) }
  if settings.crash_operation != null {
    let expected = settings.crash_operation ?? ""
    if operation == null { return Ok(()) }
    let actual = operation ?? ""
    if actual != expected { return Ok(()) }
  }
  crash_owner(owner)
  Err(DriverError.Crashed(point: point))
}

proc commit_step(owner: runtime.Owner, view: runtime.View, step: model.Step) -> Result[Bool, Error] {
  match runtime.commit(owner, view, step, time.now()) {
    Ok(runtime.Committed(_)) => Ok(true)
    Ok(runtime.Broke(_, why)) => Err(error.failure(f"xd refused step: {why}"))
    Err(model.XdError.Stale {..}) => Ok(false)
    Ok(_) => Err(error.failure("unexpected xd receipt"))
    Err(cause) => Err(cause)
  }
}

proc settle_effect(owner: runtime.Owner, effect: runtime.Effect, finding: model.Finding) -> Result[Unit, Error] {
  match runtime.settle(owner, effect, finding, time.now()) {
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(cause) => Err(cause)
  }
}

proc task_input(owner: runtime.Owner, task: Str) -> Result[TurnInput, Error] {
  let row = runtime.inspect(owner.db, task)?
  if row == null { fail f"task {task} is missing" }
  input_of(json.decode(row.input)?)
}

proc current_counts(home: Path, session: Str) -> Result[Counts, Error] {
  let saved = checkpoint.load(home, session, true)?
  Ok(Counts(count: saved.checkpoint.count, head: saved.checkpoint.head))
}

proc expect_effect(action: step.Action, effect_id: Str) -> Result[step.Effect, Error] {
  match action {
    step.Submit(effect) => {
      fail "effect mismatch" unless effect.id == effect_id
      Ok(effect)
    }
    step.Tool(effect) => {
      fail "effect mismatch" unless effect.id == effect_id
      Ok(effect)
    }
    step.Permission(_) => Err(error.failure("expected effect action"))
    step.Finish(_) => Err(error.failure("expected effect action"))
  }
}

proc expect_finish(action: step.Action) -> Result[step.Outcome, Error] {
  match action {
    step.Finish(outcome) => Ok(outcome)
    step.Submit(_) => Err(error.failure("expected finish action"))
    step.Tool(_) => Err(error.failure("expected finish action"))
    step.Permission(_) => Err(error.failure("expected finish action"))
  }
}

proc verify_effect(effect: step.Effect, meta: EffectMeta) -> Result[Unit, Error] {
  fail "effect id mismatch" unless effect.id == meta.effect_id
  fail "effect key mismatch" unless effect.key == meta.effect_key
  fail "effect operation mismatch" unless effect.operation == meta.operation
  Ok(())
}

proc reverse_advance(state: step.State, meta: EffectMeta) -> Result[step.State, Error] {
  if state.phase == .NeedSubmit {
    return Ok({...state, inflight: null})
  }
  if state.phase == .NeedTool {
    let call_id = meta.call_id ?? ""
    fail "missing call id" when call_id.is_empty()
    var seen = state.seen
    if !seen.is_empty() and seen[seen.len() - 1] == call_id {
      seen = seen[0..seen.len() - 1]
    }
    var state0: step.State = {...state, inflight: null, seen: seen, permission_id: null, permission_decision: null}
    if meta.from_permission {
      let decision = meta.decision ?? ""
      fail "missing permission decision" when decision.is_empty()
      let request_id = f"permission:{state.step}:{call_id}"
      state0 = {...state0, permission_id: request_id, permission_decision: decision}
    }
    return Ok(state0)
  }
  Err(error.failure(f"unsupported inflight phase {phase_text(state.phase)}"))
}

proc prepare_effect(request: TurnRequest, meta: EffectMeta, home: Path, session: Str) -> Result[Prepared, Error] {
  let saved = checkpoint.load(home, session, true)?
  var base = step.begin(request.config, saved.committed, request.prompt)?
  if saved.checkpoint.pending != "none" {
    let restored = checkpoint.restore(saved)?
    if restored.inflight != null {
      fail "effect mismatch" unless restored.inflight == meta.effect_id
      let state0 = reverse_advance(restored, meta)?
      let advanced = step.advance(state0)?
      let effect = expect_effect(advanced.action, meta.effect_id)?
      verify_effect(effect, meta)?
      return Ok(Prepared(state1: advanced.state, effect: effect))
    }
    base = restored
  }
  var ready = base
  if ready.permission_id != null {
    guard meta.from_permission else { fail "unexpected permission wait" }
    let decision = meta.decision ?? ""
    fail "missing permission decision" when decision.is_empty()
    ready = step.resolve_permission(ready, ready.permission_id ?? "", decision_of_text(decision))?
  } else if meta.from_permission {
    fail "missing permission wait"
  }
  let advanced = step.advance(ready)?
  let effect = expect_effect(advanced.action, meta.effect_id)?
  verify_effect(effect, meta)?
  Ok(Prepared(state1: advanced.state, effect: effect))
}

proc reconstruct_reply(state: step.State, meta: EffectMeta) -> Result[step.Reply, Error] {
  let inputs = state.inputs - meta.before_inputs
  let outputs = state.outputs - meta.before_outputs
  if state.phase == .NeedTool {
    let calls: List[step.ReplyCall] = collect {
      for call in state.pending {
        yield step.ReplyCall(id: call.id, name: call.name, arguments: call.arguments)
      }
    }
    var text = ""
    if !state.messages.is_empty() {
      let last = state.messages[state.messages.len() - 1].require(Map[Any])?
      if let Ok(content) = last.get("content")?.require(Str) { text = content }
    }
    return Ok(step.Reply(text:, calls:, inputs:, outputs:, accounted: true, limited: false))
  }
  var accounted = true
  var limited = false
  if let stop = state.stop {
    if stop == .Refused { accounted = false }
    if stop == .MaxTokens { limited = true }
  }
  Ok(step.Reply(text: state.text, calls: [], inputs:, outputs:, accounted:, limited:))
}

proc calls_record(state: step.State, call_id: Str) -> Bool {
  for entry in state.calls {
    if let Ok(fields) = entry.require(Map[Any]) {
      if let Ok(found) = (fields.get("call_id") ?? null).require(Str) {
        if found == call_id { return true }
      }
    }
  }
  false
}

proc state_reflects_settled(state: step.State, operation: Str, call_id: Str?, before_step: Int) -> Bool {
  if operation == SUBMIT_OPERATION {
    return !(state.phase == .NeedSubmit and state.step == before_step)
  }
  guard let id = call_id else { return false }
  !id.is_empty() and calls_record(state, id)
}

proc tool_outcome_of(state: step.State, call_id: Str) -> Result[step.ToolOutcome?, Error] {
  for entry in state.calls {
    let fields = entry.require(Map[Any])?
    let found_id = fields.get("call_id")?.require(Str)?
    if found_id == call_id {
      let arguments = fields.get("arguments")?.require(Map[Any])?
      let status = fields.get("status")?.require(Str)?
      let result = fields.get("result")?.require(Map[Any])?
      let text = result.get("text")?.require(Str)?
      return Ok(step.ToolOutcome(arguments:, success: status == "success", text:))
    }
  }
  Ok(null)
}

proc pending_matches(state: step.State, calls: List[step.ReplyCall]) -> Bool {
  if state.pending.len() != calls.len() { return false }
  var index = 0
  for call in state.pending {
    let wanted = calls[index]
    if call.id != wanted.id or call.name != wanted.name or call.arguments != wanted.arguments { return false }
    index += 1
  }
  true
}

proc reply_folded(state: step.State, before_inputs: Int, before_outputs: Int, before_step: Int, reply: step.Reply) -> Bool {
  if state.step != before_step { return false }
  if state.inputs != before_inputs + reply.inputs { return false }
  if state.outputs != before_outputs + reply.outputs { return false }
  if state.phase == .NeedTool {
    if state.stop != null or state.text != "" { return false }
    return !reply.calls.is_empty() and pending_matches(state, reply.calls)
  }
  guard state.phase == .NeedCommit else { return false }
  if !reply.calls.is_empty() {
    return state.stop == .MaxTurnRequests and state.text == ""
  }
  if reply.limited {
    return state.stop == .MaxTokens and state.text == reply.text
  }
  if !reply.accounted or reply.text.trim().is_empty() {
    return state.stop == .Refused and state.text == ""
  }
  state.stop == .EndTurn and state.text == reply.text
}

proc tool_folded(state: step.State, before_inputs: Int, before_outputs: Int, before_step: Int, call_id: Str, outcome: step.ToolOutcome) -> Bool {
  if state.inputs != before_inputs or state.outputs != before_outputs { return false }
  var maybe_found: step.ToolOutcome? = null
  match tool_outcome_of(state, call_id) {
    Ok(value) => { maybe_found = value }
    Err(_) => { maybe_found = null }
  }
  guard let found = maybe_found else { return false }
  if found.arguments != outcome.arguments or found.success != outcome.success or found.text != outcome.text { return false }
  if state.phase == .NeedSubmit {
    return state.step == before_step + 1 and state.pending.is_empty()
  }
  state.phase == .NeedTool and state.step == before_step
}

proc record_folded(state: step.State, operation: Str, before_inputs: Int, before_outputs: Int, before_step: Int, call_id: Str?, record: ResultRecord) -> Bool {
  if record.kind != record_kind_for(operation) { return false }
  if operation == SUBMIT_OPERATION {
    if let Ok(reply) = record.value.require(step.Reply) {
      return reply_folded(state, before_inputs, before_outputs, before_step, reply)
    }
    return false
  }
  let id = call_id ?? ""
  if id.is_empty() { return false }
  if let Ok(outcome) = record.value.require(step.ToolOutcome) {
    return tool_folded(state, before_inputs, before_outputs, before_step, id, outcome)
  }
  false
}

proc reconcile_finding(meta: EffectMeta) -> Result[model.Finding, Error] {
  let home = fp"{meta.home}"
  let session = meta.session
  if !checkpoint_exists(home, session) {
    return Ok(model.NotApplied("no xfx checkpoint"))
  }
  let saved = checkpoint.load(home, session, true)?
  if saved.checkpoint.pending == "none" {
    return Ok(model.NotApplied("no pending xfx turn"))
  }
  let restored = checkpoint.restore(saved)?
  let kind = record_kind_for(meta.operation)
  if restored.inflight != null {
    if restored.inflight != meta.effect_id {
      return Ok(model.Doubt("xfx checkpoint is at another effect boundary"))
    }
    let stored = load_result(home, session, meta.turn, meta.effect_key, null)?
    if let found = stored {
      fail "result record mismatch" unless found.record.effect_id == meta.effect_id and found.record.kind == kind
      return Ok(model.Applied(receipt_of_stored(found, meta.effect_id)))
    }
    return Ok(model.Doubt("xfx checkpoint is still at the pending effect boundary"))
  }
  if meta.operation == SUBMIT_OPERATION {
    if restored.phase == .NeedSubmit and restored.step == meta.before_step {
      return Ok(model.NotApplied("xfx checkpoint is before the provider submission"))
    }
    let stored = load_result(home, session, meta.turn, meta.effect_key, null)?
    if let found = stored {
      fail "result record mismatch" unless found.record.effect_id == meta.effect_id and found.record.kind == kind
      if state_reflects_settled(restored, meta.operation, meta.call_id, meta.before_step) and record_folded(restored, meta.operation, meta.before_inputs, meta.before_outputs, meta.before_step, meta.call_id, found.record) {
        return Ok(model.Applied(receipt_of_stored(found, meta.effect_id)))
      }
    }
    let reply = reconstruct_reply(restored, meta)?
    let receipt = write_result(home, session, meta.turn, meta.effect_id, meta.effect_key, "reply", reply)?
    return Ok(model.Applied(receipt))
  }
  let call_id = meta.call_id ?? ""
  if call_id.is_empty() {
    return Ok(model.Doubt("tool effect has no call id"))
  }
  let reflected = state_reflects_settled(restored, meta.operation, call_id, meta.before_step)
  let stored = load_result(home, session, meta.turn, meta.effect_key, null)?
  if let found = stored {
    fail "result record mismatch" unless found.record.effect_id == meta.effect_id and found.record.kind == kind
    if reflected and record_folded(restored, meta.operation, meta.before_inputs, meta.before_outputs, meta.before_step, call_id, found.record) {
      return Ok(model.Applied(receipt_of_stored(found, meta.effect_id)))
    }
  }
  if !reflected {
    return Ok(model.NotApplied("tool effect was not recorded"))
  }
  let outcome = tool_outcome_of(restored, call_id)?
  guard let found_outcome = outcome else {
    return Ok(model.NotApplied("tool effect was not recorded"))
  }
  let receipt = write_result(home, session, meta.turn, meta.effect_id, meta.effect_key, "tool", found_outcome)?
  Ok(model.Applied(receipt))
}

proc fail_closed(home: Path, session: Str, restored: step.State) -> Result[step.State, Error] {
  let stop = restored.stop ?? .Refused
  let cleared: step.State = {...restored, inflight: null, permission_id: null, permission_decision: null}
  let failed = step.finish(cleared, stop, restored.text)
  let _ = checkpoint.save(home, session, failed, resting_marker(failed))?
  Ok(failed)
}

proc settled_state(finding: model.Finding, ref: Ref, home: Path, session: Str) -> Result[step.State, Error] {
  let saved = checkpoint.load(home, session, true)?
  fail "missing pending xfx checkpoint" when saved.checkpoint.pending == "none"
  let restored = checkpoint.restore(saved)?
  let effect_id = ref.effect_id ?? ""
  fail "missing effect id" when effect_id.is_empty()
  if restored.inflight != null {
    fail "effect mismatch" unless restored.inflight == effect_id
    var folded: step.Finding = step.Rejected("unexpected finding")
    match finding {
      model.Applied(value) => {
        let maybe_receipt = parse_receipt(value)?
        var real: Any = value
        if let wanted = maybe_receipt {
          if wanted.effect_id != effect_id or wanted.key != (ref.effect_key ?? "") or wanted.kind != record_kind_for(ref.operation) {
            return fail_closed(home, session, restored)
          }
          let stored = load_result(home, session, ref.turn, wanted.key, wanted.digest)?
          guard let found = stored else { return fail_closed(home, session, restored) }
          if found.record.effect_id != effect_id or found.record.kind != wanted.kind {
            return fail_closed(home, session, restored)
          }
          real = found.record.value
        } else {
          let key = ref.effect_key ?? ""
          fail "missing effect key" when key.is_empty()
          if restored.phase == .NeedTool {
            let outcome = value.require(step.ToolOutcome)?
            let _ = write_result(home, session, ref.turn, effect_id, key, "tool", outcome)?
          } else {
            let reply = value.require(step.Reply)?
            let _ = write_result(home, session, ref.turn, effect_id, key, "reply", reply)?
          }
        }
        if restored.phase == .NeedTool {
          folded = step.Applied(real.require(step.ToolOutcome)?)
        } else {
          folded = step.Applied(real.require(step.Reply)?)
        }
      }
      model.Rejected(note) => { folded = step.Rejected(note) }
      model.NotApplied(note) => { folded = step.NotApplied(note) }
      model.Doubt(note) => { folded = step.Doubt(note) }
    }
    let state = step.settle(restored, effect_id, folded)?
    let _ = checkpoint.save(home, session, state, resting_marker(state))?
    return Ok(state)
  }
  let checked = match finding {
    model.Applied(value) => {
      let maybe_receipt = parse_receipt(value)?
      guard let wanted = maybe_receipt else { return fail_closed(home, session, restored) }
      if wanted.effect_id != effect_id or wanted.key != (ref.effect_key ?? "") or wanted.kind != record_kind_for(ref.operation) {
        return fail_closed(home, session, restored)
      }
      let stored = load_result(home, session, ref.turn, wanted.key, wanted.digest)?
      guard let found = stored else { return fail_closed(home, session, restored) }
      if found.record.effect_id != effect_id or found.record.kind != wanted.kind {
        return fail_closed(home, session, restored)
      }
      if !state_reflects_settled(restored, ref.operation, ref.call_id, ref.before_step) { return fail_closed(home, session, restored) }
      if !record_folded(restored, ref.operation, ref.before_inputs, ref.before_outputs, ref.before_step, ref.call_id, found.record) {
        return fail_closed(home, session, restored)
      }
      Ok(restored)
    }
    else => fail_closed(home, session, restored)
  }
  checked
}

proc clear_results(home: Path, session: Str) -> Result[Unit, Error] {
  fail "invalid session id" unless valid_session(session)
  let directory = home / f"sessions/v2/{session}"
  if !(directory.exists() ?? false) { return Ok(()) }
  for entry in fs.children(directory)? {
    if entry.name.starts_with("effect-") and entry.name.ends_with(".json") {
      let _ = (directory / entry.name).remove()
    }
  }
  Ok(())
}

proc finalize_checkpoint(home: Path, session: Str, commit_turn: Bool) -> Result[Unit, Error] {
  if !checkpoint_exists(home, session) { return Ok(()) }
  if commit_turn {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending != "none" {
      let restored = checkpoint.restore(saved)?
      let _ = checkpoint.commit(home, session, restored)?
    }
  } else {
    let _ = checkpoint.abort(home, session)?
  }
  let _ = clear_results(home, session)?
  Ok(())
}

proc finalize_row(row: runtime.Row) -> Result[Unit, Error] {
  let input = input_of(json.decode(row.input)?)?
  let home = fp"{input.home}"
  finalize_checkpoint(home, input.session, row.verdict == model.Completed)
}

proc commit_finish(owner: runtime.Owner, view: runtime.View, home: Path, session: Str, final: step.Outcome, settings: Options) -> Result[Unit, Error] {
  let receipt = write_outcome(home, session, final)?
  let move: model.Move = model.Finish(model.Outcome(verdict: verdict_of(final.stop), value: receipt))
  let committed = commit_step(owner, view, model.Step(children: [], move: move))?
  if committed {
    let _ = hit(owner, settings, .FinishCommit, null)?
    finalize_checkpoint(home, session, final.stop == .EndTurn)?
  }
  Ok(())
}

proc started_state(request: TurnRequest, home: Path, session: Str) -> Result[step.State, Error] {
  if checkpoint_exists(home, session) {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending != "none" {
      let _ = checkpoint.abort(home, session)?
      let _ = clear_results(home, session)?
      let clean = checkpoint.load(home, session, false)?
      return step.begin(request.config, clean.committed, request.prompt)
    }
    return step.begin(request.config, saved.committed, request.prompt)
  }
  checkpoint.create(home, session, request.config)?
  step.begin(request.config, [], request.prompt)
}

proc signalled_state(value: Any, permission_id: Str, home: Path, session: Str) -> Result[step.State, Error] {
  let saved = checkpoint.load(home, session, true)?
  fail "missing pending xfx checkpoint" when saved.checkpoint.pending == "none"
  let restored = checkpoint.restore(saved)?
  let request_id = restored.permission_id ?? ""
  fail "permission request mismatch" unless request_id == permission_id
  step.resolve_permission(restored, permission_id, decision_of_signal(value))
}

proc expired_state(permission_id: Str, home: Path, session: Str) -> Result[step.State, Error] {
  let saved = checkpoint.load(home, session, true)?
  fail "missing pending xfx checkpoint" when saved.checkpoint.pending == "none"
  let restored = checkpoint.restore(saved)?
  let request_id = restored.permission_id ?? ""
  fail "permission request mismatch" unless request_id == permission_id
  step.resolve_permission(restored, permission_id, permission.Deny)
}

proc handle_advance(owner: runtime.Owner, view: runtime.View, settings: Options) -> Result[Unit, Error] {
  let input = input_of(view.input)?
  let home = fp"{input.home}"
  let session = input.session
  let turn_request = load_request(home, session)?
  let state = match view.wake {
    model.Started => started_state(turn_request, home, session)?
    model.Settled(finding) => {
      let ref = ref_of(view.checkpoint)?
      fail "session mismatch" unless ref.session == session
      settled_state(finding, ref, home, session)?
    }
    model.Signalled(key, value) => {
      let ref = ref_of(view.checkpoint)?
      fail "session mismatch" unless ref.session == session
      let permission_id = ref.permission_id ?? ""
      fail "missing permission request" when permission_id.is_empty()
      fail "signal key mismatch" unless (ref.permission_key ?? "") == key
      signalled_state(value, permission_id, home, session)?
    }
    model.Expired => {
      let ref = ref_of(view.checkpoint)?
      fail "session mismatch" unless ref.session == session
      let permission_id = ref.permission_id ?? ""
      fail "missing permission request" when permission_id.is_empty()
      expired_state(permission_id, home, session)?
    }
    else => { fail "unsupported xd wake for an xfx turn" }
  }
  let advanced = step.advance(state)?
  match advanced.action {
    step.Submit(effect) => {
      let counts = current_counts(home, session)?
      let resting = checkpoint.load(home, session, true)?.checkpoint
      let meta = EffectMeta(v: 1, session:, home: input.home, turn: turn_request.turn, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, decision: null, from_permission: false,
        call_id: null, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step,
        request_id: resting.request_id, cache_epoch: resting.cache_epoch)
      let ref = Ref(v: 1, session:, home: input.home, turn: turn_request.turn, pending: "turn_pending", phase: phase_text(advanced.state.phase),
        count: counts.count, head: counts.head, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, call_id: null, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step,
        permission_id: null, permission_key: null)
      let request = model.Request(operation: effect.operation, payload: meta, policy: policy_of(effect.replay),
        attempts: ATTEMPTS, delay: RETRY_DELAY_MS)
      let move: model.Move = model.Perform(ref, request)
      let committed = commit_step(owner, view, model.Step(children: [], move: move))?
      if committed { let _ = hit(owner, settings, .PerformCommit, effect.operation)? }
    }
    step.Tool(effect) => {
      let decision = effect.payload.get("decision")?.require(Str)?
      let call_id = effect.payload.get("call_id")?.require(Str)?
      let from_permission = state.permission_id != null
      let counts = current_counts(home, session)?
      let meta = EffectMeta(v: 1, session:, home: input.home, turn: turn_request.turn, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, decision: decision, from_permission: from_permission,
        call_id: call_id, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step)
      let ref = Ref(v: 1, session:, home: input.home, turn: turn_request.turn, pending: "effect_pending", phase: phase_text(advanced.state.phase),
        count: counts.count, head: counts.head, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, call_id: call_id, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step,
        permission_id: null, permission_key: null)
      let request = model.Request(operation: effect.operation, payload: meta, policy: policy_of(effect.replay),
        attempts: ATTEMPTS, delay: RETRY_DELAY_MS)
      let move: model.Move = model.Perform(ref, request)
      let committed = commit_step(owner, view, model.Step(children: [], move: move))?
      if committed { let _ = hit(owner, settings, .PerformCommit, effect.operation)? }
    }
    step.Permission(request) => {
      let saved = checkpoint.save(home, session, advanced.state, "effect_pending")?
      let key = permission_key(session, request.id)?
      let timeout = settings.permission_timeout_ms ?? PERMISSION_DEADLINE_MS
      let due = time.now() + timeout
      let ref = Ref(v: 1, session:, home: input.home, turn: turn_request.turn, pending: "effect_pending", phase: "tool",
        count: saved.checkpoint.count, head: saved.checkpoint.head, effect_id: null, effect_key: null,
        operation: "", call_id: null, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step,
        permission_id: request.id, permission_key: key)
      let move: model.Move = model.Await(ref, [key], due)
      let committed = commit_step(owner, view, model.Step(children: [], move: move))?
      if committed { let _ = hit(owner, settings, .AwaitCommit, null)? }
    }
    step.Finish(final) => {
      commit_finish(owner, view, home, session, final, settings)?
    }
  }
  Ok(())
}

proc run_effect(effect: step.Effect, host: children.Host) -> Result[step.Finding, Error] {
  if effect.operation == SUBMIT_OPERATION {
    return exec.run_submit(effect, null, null, null)
  }
  let outcome = exec.run_tool(effect, host)?
  Ok(step.Applied(outcome))
}

proc record_finding(home: Path, session: Str, meta: EffectMeta, finding: step.Finding) -> Result[Receipt, Error] {
  match finding {
    step.Applied(value) => {
      if meta.operation == SUBMIT_OPERATION {
        let reply = value.require(step.Reply)?
        write_result(home, session, meta.turn, meta.effect_id, meta.effect_key, "reply", reply)
      } else {
        let outcome = value.require(step.ToolOutcome)?
        write_result(home, session, meta.turn, meta.effect_id, meta.effect_key, "tool", outcome)
      }
    }
    step.Rejected(note) => Err(error.failure(f"unexpected effect finding: {note}"))
    step.NotApplied(note) => Err(error.failure(f"unexpected effect finding: {note}"))
    step.Doubt(note) => Err(error.failure(f"unexpected effect finding: {note}"))
  }
}

proc handle_perform(owner: runtime.Owner, effect: runtime.Effect, settings: Options, host: children.Host) -> Result[Unit, Error] {
  let meta = meta_of(effect.payload)?
  let input = task_input(owner, effect.task)?
  fail "session mismatch" unless meta.session == input.session
  let home = fp"{meta.home}"
  let session = meta.session
  fail "missing xfx checkpoint" unless checkpoint_exists(home, session)
  let recorded = reconcile_finding(meta)?
  if recorded is model.Applied(_) {
    settle_effect(owner, effect, recorded)?
    let _ = hit(owner, settings, .Settle, meta.operation)?
    return Ok(())
  }
  let turn_request = load_request(home, session)?
  let prepared = prepare_effect(turn_request, meta, home, session)?
  let marker = if meta.operation == SUBMIT_OPERATION { "turn_pending" } else { "effect_pending" }
  let _ = checkpoint.save(home, session, prepared.state1, marker)?
  let _ = hit(owner, settings, .BeforeCall, meta.operation)?
  match run_effect(prepared.effect, host) {
    Ok(finding) => {
      let receipt = record_finding(home, session, meta, finding)?
      let state2 = step.settle(prepared.state1, prepared.effect.id, finding)?
      let _ = checkpoint.save(home, session, state2, resting_marker(state2))?
      let _ = hit(owner, settings, .PerformCall, meta.operation)?
      settle_effect(owner, effect, model.Applied(receipt))?
      let _ = hit(owner, settings, .Settle, meta.operation)?
    }
    Err(cause) => {
      settle_effect(owner, effect, model.Doubt(cause.message))?
      let _ = hit(owner, settings, .Settle, meta.operation)?
    }
  }
  Ok(())
}

proc handle_reconcile(owner: runtime.Owner, effect: runtime.Effect, settings: Options) -> Result[Unit, Error] {
  let meta = meta_of(effect.payload)?
  let finding = reconcile_finding(meta)?
  let _ = hit(owner, settings, .Reconcile, meta.operation)?
  settle_effect(owner, effect, finding)?
  Ok(())
}

proc cancellation_state(request: TurnRequest, home: Path, session: Str) -> Result[step.State, Error] {
  if checkpoint_exists(home, session) {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending != "none" {
      return checkpoint.restore(saved)
    }
    return step.begin(request.config, saved.committed, request.prompt)
  }
  step.begin(request.config, [], request.prompt)
}

proc handle_cancel(owner: runtime.Owner, view: runtime.View, settings: Options) -> Result[Unit, Error] {
  let input = input_of(view.input)?
  let home = fp"{input.home}"
  let session = input.session
  let turn_request = load_request(home, session)?
  let state = cancellation_state(turn_request, home, session)?
  let cancelled = step.cancel(state)
  let advanced = step.advance(cancelled)?
  let final = expect_finish(advanced.action)?
  commit_finish(owner, view, home, session, final, settings)?
  Ok(())
}

## Run one xd owner loop for task `name` until it ends, crashes on purpose or idles.
export proc drive(owner: runtime.Owner, name: Str, settings: Options) -> Result[Report, Error] {
  let input = task_input(owner, name)?
  let writer = fs.lock(fp"{input.home}" / f"writer-{input.session}.lock", nonblocking: true, mode: 0o600)?
  defer { fs.unlock(writer) }
  let host = children.prepare([], 8)?
  defer { children.close(host) }
  var door: gate.Gate? = null
  if settings.store_path != null {
    let path = settings.store_path
    door = gate.listen(path)?
  }
  defer { if let open = door { let _ = gate.shut(open) } }
  loop {
    let row = runtime.inspect(owner.db, name)?
    if row == null { fail f"task {name} is missing" }
    if row.phase == .Done {
      finalize_row(row)?
      var outcome: Any = null
      if row.verdict != model.Faulted {
        outcome = load_outcome(fp"{input.home}", input.session)?
      }
      return Ok(Report(status: .Done, point: null, outcome:, verdict: row.verdict, due: null))
    }
    let now = time.now()
    let turn = runtime.next(owner, now)?
    match turn {
      runtime.Idle(due) => {
        if settings.stop_on_idle {
          return Ok(Report(status: .Idle, point: null, outcome: null, verdict: null, due: due))
        }
        if let open = door {
          let _ = gate.park(open, due, now)?
          continue
        }
        if due != null {
          let remaining = (due ?? now) - time.now()
          if remaining > 0 { let _ = time.sleep(time.millis(remaining)) }
          continue
        }
        return Ok(Report(status: .Idle, point: null, outcome: null, verdict: null, due: null))
      }
      runtime.Advance(view) => {
        match handle_advance(owner, view, settings) {
          Ok(_) => ()
          Err(DriverError.Crashed {point}) => {
            if let open = door { let _ = gate.shut(open) }
            door = null
            return Ok(Report(status: .Crashed, point:, outcome: null, verdict: null, due: null))
          }
          Err(cause) => return Err(cause)
        }
      }
      runtime.Cancel(view) => {
        match handle_cancel(owner, view, settings) {
          Ok(_) => ()
          Err(DriverError.Crashed {point}) => {
            if let open = door { let _ = gate.shut(open) }
            door = null
            return Ok(Report(status: .Crashed, point:, outcome: null, verdict: null, due: null))
          }
          Err(cause) => return Err(cause)
        }
      }
      runtime.Perform(effect) => {
        match handle_perform(owner, effect, settings, host) {
          Ok(_) => ()
          Err(DriverError.Crashed {point}) => {
            if let open = door { let _ = gate.shut(open) }
            door = null
            return Ok(Report(status: .Crashed, point:, outcome: null, verdict: null, due: null))
          }
          Err(cause) => return Err(cause)
        }
      }
      runtime.Reconcile(effect) => {
        match handle_reconcile(owner, effect, settings) {
          Ok(_) => ()
          Err(DriverError.Crashed {point}) => {
            if let open = door { let _ = gate.shut(open) }
            door = null
            return Ok(Report(status: .Crashed, point:, outcome: null, verdict: null, due: null))
          }
          Err(cause) => return Err(cause)
        }
      }
    }
  }
  Ok(Report(status: .Done, point: null, outcome: null, verdict: null, due: null))
}
