##! Optional durable driver that runs one XFX turn as one xd task.
##!
##! The driver maps the XFX reducer actions to xd moves, executes effects through
##! `turn.exec`, and keeps the conversation in the compact XFX checkpoint store.
##! An xd checkpoint holds only a small reference (session, pending marker and,
##! while waiting, the permission request key), never messages, provider requests
##! or credentials.

use bytes
use fs
use hash
use json
use mcp.children
use permission.rules as permission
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

## Root task input: one XFX turn on a session and a home holding its checkpoint and transcript.
export type TurnInput = {session: Str, prompt: Str, home: Str, config: step.Config}

## Knobs for `drive`; production owners pass `settings()` and control visitors through `xd.gate`.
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

## Build the root task input record for one turn.
export pure turn_input(session: Str, prompt: Str, home: Path, config: step.Config) -> TurnInput {
  TurnInput(session:, prompt:, home: f"{home}", config:)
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
  pending: Str,
  phase: Str,
  count: Int,
  head: Str,
  effect_id: Str?,
  effect_key: Str?,
  permission_id: Str?,
  permission_key: Str?,
}

type EffectMeta = {
  v: Int,
  session: Str,
  home: Str,
  effect_id: Str,
  effect_key: Str,
  operation: Str,
  decision: Str?,
  from_permission: Bool,
  call_id: Str?,
  before_inputs: Int,
  before_outputs: Int,
  before_step: Int,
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
  let session = fields.get("session")?.require(Str)?
  let prompt = fields.get("prompt")?.require(Str)?
  let home = fields.get("home")?.require(Str)?
  let config = fields.get("config")?.require(step.Config)?
  fail "session mismatch" unless session == config.session
  Ok(TurnInput(session:, prompt:, home:, config:))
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

proc checkpoint_exists(home: Path, session: Str) -> Bool {
  (home / f"sessions/v2/{session}/checkpoint.json").exists() ?? false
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

proc step_finding_of(state: step.State, finding: model.Finding) -> Result[step.Finding, Error] {
  match finding {
    model.Applied(value) => {
      if state.phase == .NeedSubmit {
        let reply = value.require(step.Reply)?
        return Ok(step.Applied(reply))
      }
      let outcome = value.require(step.ToolOutcome)?
      Ok(step.Applied(outcome))
    }
    model.Rejected(note) => Ok(step.Rejected(note))
    model.NotApplied(note) => Ok(step.NotApplied(note))
    model.Doubt(note) => Ok(step.Doubt(note))
  }
}

proc xd_finding_of(finding: step.Finding) -> model.Finding {
  match finding {
    step.Applied(value) => model.Applied(value)
    step.Rejected(note) => model.Rejected(note)
    step.NotApplied(note) => model.NotApplied(note)
    step.Doubt(note) => model.Doubt(note)
  }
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

proc prepare_effect(input: TurnInput, meta: EffectMeta, home: Path, session: Str) -> Result[Prepared, Error] {
  let saved = checkpoint.load(home, session, true)?
  var base = step.begin(input.config, saved.committed, input.prompt)?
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
  if restored.inflight != null {
    if restored.inflight == meta.effect_id {
      return Ok(model.Doubt("xfx checkpoint is still at the pending effect boundary"))
    }
    return Ok(model.Doubt("xfx checkpoint is at another effect boundary"))
  }
  if meta.operation == SUBMIT_OPERATION {
    if restored.phase == .NeedSubmit and restored.step == meta.before_step {
      return Ok(model.NotApplied("xfx checkpoint is before the provider submission"))
    }
    let reply = reconstruct_reply(restored, meta)?
    return Ok(model.Applied(reply))
  }
  let call_id = meta.call_id ?? ""
  if call_id.is_empty() {
    return Ok(model.Doubt("tool effect has no call id"))
  }
  for entry in restored.calls {
    let fields = entry.require(Map[Any])?
    let found_id = fields.get("call_id")?.require(Str)?
    if found_id == call_id {
      let arguments = fields.get("arguments")?.require(Map[Any])?
      let status = fields.get("status")?.require(Str)?
      let result = fields.get("result")?.require(Map[Any])?
      let text = result.get("text")?.require(Str)?
      let outcome = step.ToolOutcome(arguments: arguments, success: status == "success", text: text)
      return Ok(model.Applied(outcome))
    }
  }
  Ok(model.NotApplied("tool effect was not recorded"))
}

proc finalize_checkpoint(home: Path, session: Str, commit_turn: Bool) -> Result[Unit, Error] {
  if !checkpoint_exists(home, session) { return Ok(()) }
  if commit_turn {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending == "none" { return Ok(()) }
    let restored = checkpoint.restore(saved)?
    let _ = checkpoint.commit(home, session, restored)?
  } else {
    let _ = checkpoint.abort(home, session)?
  }
  Ok(())
}

proc finalize_row(row: runtime.Row) -> Result[Unit, Error] {
  let input = input_of(json.decode(row.input)?)?
  let home = fp"{input.home}"
  finalize_checkpoint(home, input.session, row.verdict == model.Completed)
}

proc started_state(input: TurnInput, home: Path, session: Str) -> Result[step.State, Error] {
  if checkpoint_exists(home, session) {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending != "none" {
      let _ = checkpoint.abort(home, session)?
      let clean = checkpoint.load(home, session, false)?
      return step.begin(input.config, clean.committed, input.prompt)
    }
    return step.begin(input.config, saved.committed, input.prompt)
  }
  checkpoint.create(home, session, input.config)?
  step.begin(input.config, [], input.prompt)
}

proc settled_state(finding: model.Finding, effect_id: Str, home: Path, session: Str) -> Result[step.State, Error] {
  let saved = checkpoint.load(home, session, true)?
  fail "missing pending xfx checkpoint" when saved.checkpoint.pending == "none"
  let restored = checkpoint.restore(saved)?
  if restored.inflight == null {
    return Ok(restored)
  }
  fail "effect mismatch" unless restored.inflight == effect_id
  let folded = step_finding_of(restored, finding)?
  let state = step.settle(restored, effect_id, folded)?
  let _ = checkpoint.save(home, session, state, resting_marker(state))?
  Ok(state)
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
  let state = match view.wake {
    model.Started => started_state(input, home, session)?
    model.Settled(finding) => {
      let ref = ref_of(view.checkpoint)?
      fail "session mismatch" unless ref.session == session
      settled_state(finding, ref.effect_id ?? "", home, session)?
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
      let meta = EffectMeta(v: 1, session:, home: input.home, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, decision: null, from_permission: false,
        call_id: null, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step)
      let ref = Ref(v: 1, session:, home: input.home, pending: "turn_pending", phase: phase_text(advanced.state.phase),
        count: counts.count, head: counts.head, effect_id: effect.id, effect_key: effect.key,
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
      let meta = EffectMeta(v: 1, session:, home: input.home, effect_id: effect.id, effect_key: effect.key,
        operation: effect.operation, decision: decision, from_permission: from_permission,
        call_id: call_id, before_inputs: state.inputs, before_outputs: state.outputs, before_step: state.step)
      let ref = Ref(v: 1, session:, home: input.home, pending: "effect_pending", phase: phase_text(advanced.state.phase),
        count: counts.count, head: counts.head, effect_id: effect.id, effect_key: effect.key,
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
      let ref = Ref(v: 1, session:, home: input.home, pending: "effect_pending", phase: "tool",
        count: saved.checkpoint.count, head: saved.checkpoint.head, effect_id: null, effect_key: null,
        permission_id: request.id, permission_key: key)
      let move: model.Move = model.Await(ref, [key], due)
      let committed = commit_step(owner, view, model.Step(children: [], move: move))?
      if committed { let _ = hit(owner, settings, .AwaitCommit, null)? }
    }
    step.Finish(final) => {
      let move: model.Move = model.Finish(model.Outcome(verdict: verdict_of(final.stop), value: final))
      let committed = commit_step(owner, view, model.Step(children: [], move: move))?
      if committed {
        let _ = hit(owner, settings, .FinishCommit, null)?
        finalize_checkpoint(home, session, final.stop == .EndTurn)?
      }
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
  let prepared = prepare_effect(input, meta, home, session)?
  let marker = if meta.operation == SUBMIT_OPERATION { "turn_pending" } else { "effect_pending" }
  let _ = checkpoint.save(home, session, prepared.state1, marker)?
  let _ = hit(owner, settings, .BeforeCall, meta.operation)?
  match run_effect(prepared.effect, host) {
    Ok(finding) => {
      let state2 = step.settle(prepared.state1, prepared.effect.id, finding)?
      let _ = checkpoint.save(home, session, state2, resting_marker(state2))?
      let _ = hit(owner, settings, .PerformCall, meta.operation)?
      settle_effect(owner, effect, xd_finding_of(finding))?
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

proc cancellation_state(input: TurnInput, home: Path, session: Str) -> Result[step.State, Error] {
  if checkpoint_exists(home, session) {
    let saved = checkpoint.load(home, session, true)?
    if saved.checkpoint.pending != "none" {
      return checkpoint.restore(saved)
    }
    return step.begin(input.config, saved.committed, input.prompt)
  }
  step.begin(input.config, [], input.prompt)
}

proc handle_cancel(owner: runtime.Owner, view: runtime.View, settings: Options) -> Result[Unit, Error] {
  let input = input_of(view.input)?
  let home = fp"{input.home}"
  let session = input.session
  let state = cancellation_state(input, home, session)?
  let cancelled = step.cancel(state)
  let advanced = step.advance(cancelled)?
  let final = expect_finish(advanced.action)?
  let move: model.Move = model.Finish(model.Outcome(verdict: verdict_of(final.stop), value: final))
  let committed = commit_step(owner, view, model.Step(children: [], move: move))?
  if committed {
    let _ = hit(owner, settings, .FinishCommit, null)?
    finalize_checkpoint(home, session, final.stop == .EndTurn)?
  }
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
      return Ok(Report(status: .Done, point: null, outcome: json.decode(row.value ?? "null")?, verdict: row.verdict, due: null))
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
