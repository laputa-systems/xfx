##! Durable child-delegation records and lifecycle transitions.
##!
##! One record per child lives beside its session at `sessions/v2/<child>/child.json` and
##! is rewritten atomically under a per-child record lock. The child session itself stays a
##! normal session journal. States: queued, running, question (waiting for the parent to
##! answer), completed, failed, cancelled, refused, step_limit, token_limit. A running
##! record carries its runner's PID and kernel start time; a record whose runner is gone is
##! reported as failed (or cancelled when cancellation was requested) and can be resumed.
##! Steering notes and the pending question are transferred through the record, so a note
##! or answer is delivered exactly once.

use bytes
use config.identity
use fs
use json
use permission.mode as pmode
use permission.rules as permission
use random
use session.admission
use session.child_process as runner
use session.store
use time
use turn.step

const QUEUED_GRACE_MS = 5000
const CANCEL_GRACE_MS = 3000
const TERM_WAIT_MS = 800
const KILL_WAIT_MS = 800
const MAX_STEER_BYTES = 4096
const MAX_STEERS = 16
const MAX_QUESTION_BYTES = 2000
const MAX_ANSWER_BYTES = 8192
const RESULT_BYTES = 4096
const DELIVERED_KEEP = 64

## Child lifecycle state stored in the child record and reported at the JSON boundary.
export enum ChildState: Str {
  Queued = "queued",
  Running = "running",
  Question = "question",
  Completed = "completed",
  Failed = "failed",
  Cancelled = "cancelled",
  Refused = "refused",
  StepLimit = "step_limit",
  TokenLimit = "token_limit",
  StoppedOn = "stopped_on",
}

## Whether a child runs inside the parent's tool call or in a detached runner.
export enum ChildMode: Str { Sync = "sync", Background = "background" }

## Route state of the recorded attempt: pending before selection, selected on the first
## route, skipped when an earlier route was in cooldown, fallback after a pre-edit refusal
## switched routes, exhausted when no route could run.
export enum RouteStatus: Str { Pending = "pending", Selected = "selected", Skipped = "skipped", Fallback = "fallback", Exhausted = "exhausted" }

## One route target recorded on a child: provider, pinned model and effort.
export type RouteTarget = {provider: Str, model: Str, effort: Str}

## Projection surface recorded in a job for the child turn.
export enum Surface: Str { Text = "text", Json = "json", Events = "events", Acp = "acp", Interactive = "interactive" }

const DEFAULT_STATE: ChildState = Completed
const DEFAULT_MODE: ChildMode = Sync
const DEFAULT_ROUTE_STATUS: RouteStatus = Pending
## Shared state value: the child is queued to run.
export const STATE_QUEUED: ChildState = Queued
## Shared state value: the child is running.
export const STATE_RUNNING: ChildState = Running
## Shared state value: the child is waiting for a question answer.
export const STATE_QUESTION: ChildState = Question
## Shared state value: the child completed.
export const STATE_COMPLETED: ChildState = Completed
## Shared state value: the child failed.
export const STATE_FAILED: ChildState = Failed
## Shared state value: the child was cancelled.
export const STATE_CANCELLED: ChildState = Cancelled
## Shared state value: the child refused the turn.
export const STATE_REFUSED: ChildState = Refused
## Shared state value: the child hit its step limit.
export const STATE_STEP_LIMIT: ChildState = StepLimit
## Shared state value: the child hit its token limit.
export const STATE_TOKEN_LIMIT: ChildState = TokenLimit
## Shared state value: scope enforcement stopped the child on an out-of-scope change.
export const STATE_STOPPED_ON: ChildState = StoppedOn
## Shared mode value: a synchronous child inside the parent tool call.
export const MODE_SYNC: ChildMode = Sync
## Shared mode value: a detached background child.
export const MODE_BACKGROUND: ChildMode = Background
## Shared route state: no route selected yet.
export const ROUTE_PENDING: RouteStatus = Pending
## Shared route state: the first route was selected without a fallback.
export const ROUTE_SELECTED: RouteStatus = Selected
## Shared route state: an earlier route was skipped because it is in cooldown.
export const ROUTE_SKIPPED: RouteStatus = Skipped
## Shared route state: a pre-edit refusal switched to a later route.
export const ROUTE_FALLBACK: RouteStatus = Fallback
## Shared route state: no route could run.
export const ROUTE_EXHAUSTED: RouteStatus = Exhausted

## One attempt's process identity, recorded beside the runner launch.
export type ChildRun = {pid: Int, start: Str, start_ms: Int}
## Owner handoff entry when a different parent session in the same workspace takes over.
export type ChildOwnerChange = {session: Str, at: Int}
## The child's pending or last answered question.
export type ChildQuestion = {id: Str, text: Str, asked_at: Int, answered_at: Int? = null}
## An answer written by the parent and not yet consumed by the child.
export type ChildAnswer = {id: Str, text: Str, at: Int}
## Bounded result excerpt with step and token usage.
export type ChildResult = {text: Str, truncated: Bool, steps: Int, inputs: Int, outputs: Int}
## One steering note queued for the child's next submission boundary.
export type ChildSteer = {id: Str, text: Str, at: Int}
## Worktree admission of one scoped child: the linked worktree, branch, base revision, scope and lease.
export type ChildAdmission = {
  worktree: Str,
  branch: Str,
  base_revision: Str,
  writable_paths: List[Str],
  attempt_limit: Int,
  acceptance_proof: Str,
  stop_on: Str,
  lease: Str,
}

## Durable child delegation record (`v: 1`); legacy sidecars decode with defaults.
export type ChildRecord = {
  v: Int = 1,
  parent: Str,
  owner: Str = "",
  workspace: Str = "",
  prompt: Str = "",
  created_at: Int = 0,
  updated_at: Int = 0,
  model: Str = "",
  effort: Str = "",
  state: ChildState = DEFAULT_STATE,
  mode: ChildMode = DEFAULT_MODE,
  attempts: Int = 1,
  run: ChildRun? = null,
  last_run: ChildRun? = null,
  result: ChildResult? = null,
  error: Str? = null,
  question: ChildQuestion? = null,
  answer: ChildAnswer? = null,
  steers: List[ChildSteer] = [],
  delivered: List[Str] = [],
  steer_count: Int = 0,
  cancel_requested: Bool = false,
  owner_history: List[ChildOwnerChange] = [],
  worktree: Str? = null,
  branch: Str? = null,
  base_revision: Str? = null,
  writable_paths: List[Str] = [],
  attempt_limit: Int = 0,
  acceptance_proof: Str = "",
  stop_on: Str = "",
  lease: Str? = null,
  lease_epoch: Int? = null,
  worker: Str? = null,
  route: RouteTarget? = null,
  route_status: RouteStatus = DEFAULT_ROUTE_STATUS,
  routes_tried: List[Str] = [],
  fallback_detail: Str? = null,
}

## One child listed for a workspace, with the id taken from its session directory.
export type ChildEntry = {id: Str, record: ChildRecord}

## The serialized child configuration one detached runner reads at startup.
export type ChildJob = {
  v: Int,
  child: Str,
  parent: Str,
  owner: Str,
  workspace: Str,
  prompt: Str,
  attempt: Int,
  surface: Surface,
  provider: Str,
  route: Str,
  url: Str,
  model: Str,
  effort: Str,
  steps: Int,
  timeout_ms: Int,
  policy: Map[Any],
  permission_mode: pmode.Mode,
  rules: permission.Scope,
  system: Str,
  tools: List[Str],
  auth_path: Str? = null,
  compaction: identity.Compaction,
  routes: List[identity.SubagentRoute] = [],
  base_revision: Str = "",
  writable_paths: List[Str] = [],
}

## Render one route status for serialization.
export pure route_status_name(status: RouteStatus) -> Str {
  match status {
    Pending => "pending"
    Selected => "selected"
    Skipped => "skipped"
    Fallback => "fallback"
    Exhausted => "exhausted"
  }
}

## Whether a state is one of the active runner states.
export pure is_active(state: ChildState) -> Bool {
  state == .Queued or state == .Running or state == .Question
}

## Whether a state is a terminal child outcome.
export pure is_terminal(state: ChildState) -> Bool {
  state == .Completed or state == .Failed or state == .Cancelled or state == .Refused or state == .StepLimit or state == .TokenLimit or state == .StoppedOn
}

## Validate a child session id before using it in a path.
export pure valid_id(id: Str) -> Bool {
  rx"^[0-9a-f]{32}$".matches(id)
}

## The session directory of one child.
export pure dir_of(home: Path, id: Str) -> Path {
  home / f"sessions/v2/{id}"
}

## The record path of one child.
export pure record_path(home: Path, id: Str) -> Path {
  dir_of(home, id) / "child.json"
}

## The runner control directory of one child.
export pure control_dir(home: Path, id: Str) -> Path {
  dir_of(home, id) / "control"
}

## The cancel marker the child runner watches.
export pure cancel_path(home: Path, id: Str) -> Path {
  control_dir(home, id) / f"cancel-{id}"
}

## The serialized job path one background attempt reads.
export pure job_path(home: Path, id: Str) -> Path {
  dir_of(home, id) / "job.json"
}

proc lock_path(home: Path, id: Str) -> Path {
  dir_of(home, id) / "child.json.lock"
}

proc normalize(record: ChildRecord) -> ChildRecord {
  let owner = if record.owner.is_empty() { record.parent } else { record.owner }
  {...record, owner: owner}
}

## Whether a caller session may observe or control this child; the workspace is the boundary.
export pure accessible(record: ChildRecord, caller: Str, workspace: Str) -> Bool {
  guard record.workspace.is_empty() else { return record.workspace == workspace and !workspace.is_empty() }
  record.parent == caller or record.owner == caller
}

proc claim(record: ChildRecord, caller: Str, now: Int) -> ChildRecord {
  return record when record.owner == caller
  let previous = if record.owner.is_empty() { record.parent } else { record.owner }
  let change = ChildOwnerChange(previous, now)
  {...record, owner: caller, owner_history: [@record.owner_history, change]}
}

## Project the parent presentation mode onto a job surface.
export pure surface_of(mode: identity.Mode) -> Surface {
  let chosen: Surface = if mode == .Text {
    Text
  } else if mode == .Json {
    Json
  } else if mode == .Events {
    Events
  } else if mode == .Acp {
    Acp
  } else {
    Interactive
  }
  chosen
}

## Restore the parent presentation mode from a job surface.
export pure mode_of(surface: Surface) -> identity.Mode {
  let chosen: identity.Mode = if surface == Text {
    .Text
  } else if surface == Json {
    .Json
  } else if surface == Events {
    .Events
  } else if surface == Acp {
    .Acp
  } else {
    .Interactive
  }
  chosen
}

## The identity of the calling process as a child run record, or null when unknown.
export proc self_identity() -> Result[ChildRun?, Error] {
  let found = runner.self_run()?
  guard let current = found else { return Ok(null) }
  Ok(ChildRun(...current))
}

## Bound a child result for the record, keeping a truncation marker.
export pure excerpt(text: Str) -> ChildResult {
  let marker = "\n[child result truncated]"
  return ChildResult(text:, truncated: false, steps: 0, inputs: 0, outputs: 0) when bytes.from_text(text).len() <= RESULT_BYTES
  let kept = bytes.from_text(text).slice(0, RESULT_BYTES - bytes.from_text(marker).len())
  ChildResult(text: (kept.utf8() ?? "") + marker, truncated: true, steps: 0, inputs: 0, outputs: 0)
}

## Build a bounded result record.
export pure make_result(text: Str, steps: Int, inputs: Int, outputs: Int) -> ChildResult {
  let bounded = excerpt(text)
  ChildResult(text: bounded.text, truncated: bounded.truncated, steps:, inputs:, outputs:)
}

## Load one child record; null when it does not exist, failing closed on a malformed record.
export proc load(home: Path, id: Str) -> Result[ChildRecord?, Error] {
  fail "invalid child session id" unless valid_id(id)
  let path = record_path(home, id)
  return Ok(null) unless path.exists() ?? false
  let text = path.read_text()?
  let decoded = json.decode(text) ?? { return Err(error.failure(f"invalid child record ({.message})")) }
  guard let raw = decoded.require(Map[Any]) else { fail "invalid child record" }
  if !("v" in raw) and "parent" in raw {
    let parent = (raw.get("parent") ?? null).require(Str) ?? ""
    fail "invalid child record" if parent.is_empty()
    let prompt = (raw.get("prompt") ?? null).require(Str) ?? ""
    let created = (raw.get("created_at") ?? null).require(Int) ?? 0
    return Ok(ChildRecord(parent:, owner: parent, prompt:, created_at: created, updated_at: created, state: .Completed, mode: .Sync))
  }
  var fields = raw
  if !("state" in fields) { fields["state"] = "completed" }
  if !("mode" in fields) { fields["mode"] = "sync" }
  let record = fields.require(ChildRecord)?
  fail "foreign child record version" unless record.v == 1
  Ok(normalize(record))
}

## Atomically write one child record and flush its directory.
export proc save(home: Path, id: Str, record: ChildRecord) -> Result[Unit, Error] {
  fail "invalid child session id" unless valid_id(id)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _ = dir.chmod(0o700)
  let path = record_path(home, id)
  let text = json.encode(record)? + "\n"
  path.write_atomic(text)
  let _ = path.chmod(0o600)
  let _ = fs.fsync(dir)
  Ok(())
}

# Reconcile an active record against the runner identity: a dead runner becomes failed,
# or cancelled when cancellation was requested.
proc reconciled(record: ChildRecord, snap: runner.Snapshot, now: Int) -> ChildRecord {
  return record unless is_active(record.state)
  let run_value = record.run
  let live = if let current = run_value {
    runner.alive(snap, current)
  } else {
    record.mode == .Background and record.state == .Queued and now - record.updated_at < QUEUED_GRACE_MS
  }
  return record when live
  let state: ChildState = if record.cancel_requested { Cancelled } else { Failed }
  let message = if record.cancel_requested {
    null
  } else if record.run == null {
    "runner did not start"
  } else {
    "runner process is gone"
  }
  let error = if record.error != null { record.error } else { message }
  {...record, state: state, error: error, last_run: record.run, run: null, lease: null, updated_at: now}
}

# Load the latest record under its lock, reconcile liveness and persist a change.
proc load_reconciled(home: Path, id: Str) -> Result[ChildRecord, Error> {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  let now = time.now()
  let next = reconciled(found, runner.snapshot(), now)
  if json.encode(next)? != json.encode(found)? { save(home, id, next) }
  Ok(next)
}

proc require_access(home: Path, id: Str, caller: Str, workspace: Str) {
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail "unknown child session" unless accessible(found, caller, workspace)
  Ok(())
}

## Create the record of a new background child in the queued state.
export proc create_queued(home: Path, id: Str, parent: Str, workspace: Str, prompt: Str, model: Str, effort: Str, spec: ChildAdmission? = null) -> Result[ChildRecord, Error] {
  fail "invalid child session id" unless valid_id(id)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _ = dir.chmod(0o700)
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  fail "child record already exists" if record_path(home, id).exists() ?? false
  let now = time.now()
  var record = ChildRecord(parent:, owner: parent, workspace:, prompt:, created_at: now, updated_at: now, model:, effort:,
    state: Queued, mode: Background, attempts: 1)
  if let chosen = spec {
    record = {...record, worktree: chosen.worktree, branch: chosen.branch, base_revision: chosen.base_revision,
      writable_paths: chosen.writable_paths, attempt_limit: chosen.attempt_limit, acceptance_proof: chosen.acceptance_proof,
      stop_on: chosen.stop_on, lease: chosen.lease}
  }
  save(home, id, record)
  Ok(record)
}

## Create the record of a new synchronous child owned by the calling process.
export proc create_sync(home: Path, id: Str, parent: Str, workspace: Str, prompt: Str, model: Str, effort: Str, run_value: ChildRun?) -> Result[ChildRecord, Error] {
  fail "invalid child session id" unless valid_id(id)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _ = dir.chmod(0o700)
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  fail "child record already exists" if record_path(home, id).exists() ?? false
  let now = time.now()
  let record = ChildRecord(parent:, owner: parent, workspace:, prompt:, created_at: now, updated_at: now, model:, effort:,
    state: Running, mode: Sync, attempts: 1, run: run_value)
  save(home, id, record)
  Ok(record)
}

## Start the next attempt of a terminal child, synchronously or in the background. A scoped
## child refuses attempts beyond its attempt limit and re-acquires its worktree lease.
export proc begin_next(home: Path, id: Str, caller: Str, workspace: Str, prompt: Str, model: Str, effort: Str, mode: ChildMode, run_value: ChildRun?) -> Result[ChildRecord, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lease_guard = fs.lock(home / "child-leases.lock", mode: 0o600)?
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail "unknown child session" unless accessible(found, caller, workspace)
  let now = time.now()
  let current = reconciled(found, runner.snapshot(), now)
  fail f"child is still {current.state}; wait or cancel it first" if is_active(current.state)
  var lease: Str? = null
  if let tree = current.worktree {
    fail f"child attempt limit reached ({current.attempt_limit}); this admission allows {current.attempt_limit} attempts" when current.attempt_limit > 0 and current.attempts + 1 > current.attempt_limit
    let name = admission.lease_name(tree)
    if let other = lease_holder(home, name, id)? {
      fail f"worktree {tree} is held by child {other} (lease {name})"
    }
    lease = name
  }
  let claimed = claim(current, caller, now)
  let next_state: ChildState = if mode == .Sync { Running } else { Queued }
  let next_prompt = if claimed.prompt.is_empty() { prompt } else { claimed.prompt }
  let updated = {...claimed, state: next_state, mode: mode, attempts: current.attempts + 1,
    updated_at: now, run: run_value, result: null, error: null, question: null, answer: null, steers: [],
    cancel_requested: false, prompt: next_prompt, model: model, effort: effort, lease: lease, worker: null,
    route: null, route_status: DEFAULT_ROUTE_STATUS, routes_tried: [], fallback_detail: null}
  save(home, id, updated)
  if mode == .Background {
    let _ = cancel_path(home, id).remove()
  }
  Ok(updated)
}

## ChildRecord the launched runner identity after a spawn, without overwriting a newer runner update.
## The XD adapter also records its `xd.worker` record name on the attempt.
export proc after_spawn(home: Path, id: Str, attempt: Int, run_value: ChildRun?, worker: Str? = null) -> Result[Unit, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok(()) }
  return Ok(()) unless found.attempts == attempt
  var next = found
  if let name = worker { next = {...next, worker: name} }
  if next.state == .Queued {
    next = {...next, state: Running, run: if run_value != null { run_value } else { next.run }, updated_at: time.now()}
  } else if next.state == .Running and next.run == null and run_value != null {
    next = {...next, run: run_value, updated_at: time.now()}
  }
  if json.encode(next)? != json.encode(found)? { save(home, id, next) }
  Ok(())
}

## Record the XD lease epoch of the current admission on a child record.
export proc record_lease_epoch(home: Path, id: Str, epoch: Int) -> Result[ChildRecord, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  return Ok(found) if found.lease_epoch == epoch
  let next = {...found, lease_epoch: epoch, updated_at: time.now()}
  save(home, id, next)
  Ok(next)
}

## Record an XD lease takeover on a child record: the hold moves to a new holder at a new epoch and
## the previous worker reference is cleared for the next attempt.
export proc record_takeover(home: Path, id: Str, lease: Str, epoch: Int) -> Result[ChildRecord, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  let next = {...found, lease: lease, lease_epoch: epoch, worker: null, updated_at: time.now()}
  save(home, id, next)
  Ok(next)
}

## Record a cancellation request without signalling the runner; the XD adapter stops the
## worker by identity. A terminal child is returned unchanged.
export proc mark_cancel(home: Path, id: Str) -> Result[ChildRecord, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  return Ok(found) if is_terminal(found.state)
  let control = control_dir(home, id)
  control.mkdir()
  let _ = control.chmod(0o700)
  cancel_path(home, id).write_atomic("1")
  let next = {...found, cancel_requested: true, updated_at: time.now()}
  save(home, id, next)
  Ok(next)
}

## Persist the terminal state of an active child whose XD worker ended: failed, or cancelled when
## cancellation was requested. A terminal or still-live record is returned as it is.
export proc worker_ended(home: Path, id: Str, note: Str?) -> Result[ChildRecord, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  return Ok(found) unless is_active(found.state)
  let state: ChildState = if found.cancel_requested { Cancelled } else { Failed }
  var message = found.error
  if let text = note { if !text.is_empty() and message == null { message = text } }
  if message == null {
    message = if found.run == null { "runner did not start" } else { "runner process is gone" }
  }
  let next = {...found, state: state, error: message, last_run: found.run, run: null, lease: null, updated_at: time.now()}
  save(home, id, next)
  Ok(next)
}

## Mark an attempt failed when its runner could not be launched.
export proc spawn_failed(home: Path, id: Str, attempt: Int, message: Str) -> Result[Unit, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok(()) }
  return Ok(()) unless found.attempts == attempt and found.state == .Queued
  save(home, id, {...found, state: Failed, error: message, lease: null, updated_at: time.now()})
  Ok(())
}

## Runner startup: claim the attempt as running with the runner's own process identity.
export proc mark_running(home: Path, id: Str, attempt: Int, run_value: ChildRun) -> Result[Bool, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok(false) }
  return Ok(false) unless found.attempts == attempt
  return Ok(false) if found.cancel_requested
  return Ok(false) unless found.state == .Queued or found.state == .Running
  save(home, id, {...found, state: Running, run: run_value, updated_at: time.now()})
  Ok(true)
}

## ChildRecord the terminal state of one attempt.
export proc finish(home: Path, id: Str, attempt: Int, state: ChildState, result: ChildResult?, error: Str?) -> Result[Unit, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok(()) }
  return Ok(()) unless found.attempts == attempt
  let next = {...found, state: state, result: result, error: error, answer: null, last_run: found.run, run: null, lease: null, updated_at: time.now()}
  save(home, id, next)
  Ok(())
}

## Queue one steering note for a running child; refused while a question awaits an answer.
export proc request_steer(home: Path, id: Str, caller: Str, workspace: Str, text: Str) -> Result[ChildRecord, Error] {
  let clean = text.trim()
  fail "steer needs text" if clean.is_empty()
  fail "steer text exceeds 4096 bytes" if bytes.from_text(clean).len() > MAX_STEER_BYTES
  require_access(home, id, caller, workspace)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail "unknown child session" unless accessible(found, caller, workspace)
  let now = time.now()
  let current = reconciled(found, runner.snapshot(), now)
  fail "child is waiting on a question; answer it first" when current.state == .Question
  fail f"child is not running (status {current.state})" unless current.state == .Running or current.state == .Queued
  fail "too many pending steering notes" when current.steers.len() >= MAX_STEERS
  let note_id = random.secure_bytes(8)?.hex()
  fail "cannot allocate a steering note" if note_id.is_empty()
  let note = ChildSteer(id: note_id, text: clean, at: now)
  let claimed = claim(current, caller, now)
  let updated = {...claimed, steers: [@claimed.steers, note], steer_count: claimed.steer_count + 1, updated_at: now}
  save(home, id, updated)
  Ok(updated)
}

## Take every pending steering note exactly once, marking each delivered in the record.
export proc drain_steer(home: Path, id: Str) -> Result[List[ChildSteer], Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok([]) }
  return Ok([]) when found.steers.is_empty()
  let notes = found.steers
  var delivered = found.delivered
  for note in notes { delivered += [note.id] }
  if delivered.len() > DELIVERED_KEEP { delivered = delivered[delivered.len() - DELIVERED_KEEP..] }
  save(home, id, {...found, steers: [], delivered: delivered, updated_at: time.now()})
  Ok(notes)
}

## ChildRecord that the child is blocked on a parent question and return it.
export proc ask_question(home: Path, id: Str, text: Str) -> Result[ChildQuestion, Error> {
  let clean = text.trim()
  fail "question needs text" if clean.is_empty()
  fail "question text exceeds 2000 bytes" if bytes.from_text(clean).len() > MAX_QUESTION_BYTES
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail f"child is not running (status {found.state})" unless found.state == .Running
  let qid = random.secure_bytes(4)?.hex()
  fail "cannot allocate a question id" if qid.is_empty()
  let now = time.now()
  let question = ChildQuestion(id: qid, text: clean, asked_at: now)
  save(home, id, {...found, state: Question, question: question, answer: null, updated_at: now})
  Ok(question)
}

## Consume the parent's answer for one question, resuming the child's running state.
export proc take_answer(home: Path, id: Str, question_id: Str) -> Result[ChildAnswer?, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { return Ok(null) }
  let answer_value = found.answer
  guard let pending = answer_value else { return Ok(null) }
  return Ok(null) unless pending.id == question_id
  let cleared = {...found, answer: null, updated_at: time.now()}
  let next = if cleared.state == .Question { {...cleared, state: Running} } else { cleared }
  save(home, id, next)
  Ok(pending)
}

## ChildAnswer the child's pending question; records the owner handoff when a different parent answers.
export proc answer_question(home: Path, id: Str, caller: Str, workspace: Str, question_id: Str, text: Str) -> Result[ChildRecord, Error] {
  let clean = text.trim()
  fail "answer needs text" if clean.is_empty()
  fail "answer text exceeds 8192 bytes" if bytes.from_text(clean).len() > MAX_ANSWER_BYTES
  require_access(home, id, caller, workspace)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail "unknown child session" unless accessible(found, caller, workspace)
  let now = time.now()
  let current = reconciled(found, runner.snapshot(), now)
  fail f"child is not waiting on a question (status {current.state})" unless current.state == .Question
  let question_value = current.question
  guard let pending = question_value else { fail "child has no pending question" }
  fail "question id does not match the pending question" unless pending.id == question_id
  fail "question is already answered" when pending.answered_at != null or current.answer != null
  let question = ChildQuestion(id: pending.id, text: pending.text, asked_at: pending.asked_at, answered_at: now)
  let answer = ChildAnswer(id: pending.id, text: clean, at: now)
  let claimed = claim(current, caller, now)
  let updated = {...claimed, state: Running, question: question, answer: answer, updated_at: now}
  save(home, id, updated)
  Ok(updated)
}

proc set_cancel(home: Path, id: Str, caller: Str, workspace: Str) -> Result[ChildRecord, Error] {
  require_access(home, id, caller, workspace)
  let dir = dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
  guard let found = load(home, id)? else { fail "unknown child session" }
  fail "unknown child session" unless accessible(found, caller, workspace)
  let now = time.now()
  let current = reconciled(found, runner.snapshot(), now)
  if is_terminal(current.state) {
    if json.encode(current)? != json.encode(found)? { save(home, id, current) }
    return Ok(current)
  }
  fail "cannot cancel a synchronous child; cancel the parent turn" when current.mode == .Sync
  let claimed = claim(current, caller, now)
  let updated = {...claimed, cancel_requested: true, updated_at: now}
  save(home, id, updated)
  Ok(updated)
}

# Poll until the child leaves the active states, reconciling a dead runner each time.
proc await_stop(home: Path, id: Str, wait_ms: Int) -> Result[ChildRecord, Error] {
  let deadline = (time.monotonic() ?? 0) + wait_ms * 1000000
  loop {
    let rec = load_reconciled(home, id)?
    return Ok(rec) if is_terminal(rec.state)
    let now = time.monotonic() ?? 0
    return Ok(rec) when now >= deadline
    time.sleep(25ms)
  }
}

## Request cancellation, then stop the recorded runner after a grace period only when its
## identity still matches; returns the final record. A finished child is a no-op.
export proc cancel(home: Path, id: Str, caller: Str, workspace: Str) -> Result[ChildRecord, Error] {
  let first = set_cancel(home, id, caller, workspace)?
  return Ok(first) if is_terminal(first.state)
  let dir = control_dir(home, id)
  dir.mkdir()
  let _ = dir.chmod(0o700)
  cancel_path(home, id).write_atomic("1")
  let graceful = await_stop(home, id, CANCEL_GRACE_MS)?
  if is_terminal(graceful.state) {
    if runner.xd_enabled() and graceful.worker != null and graceful.worktree != null { let _ = runner.xd_release(home, id) }
    return Ok(graceful)
  }
  # Grace elapsed: stop the recorded runner, never a reused PID. With an XD worker the
  # worker's stop effect signals the process group by identity; a failed XD call falls back
  # to the native identity-checked stop below.
  var current = graceful
  if runner.xd_enabled() and current.worker != null and current.worktree != null {
    match runner.xd_cancel_worker(home, id, "child cancelled") {
      Ok(_) => {
        let after = load_reconciled(home, id)?
        return Ok(after) if is_terminal(after.state)
        current = after
      }
      Err(_) => ()
    }
  }
  if let running = current.run {
    if runner.stop_child(running, "TERM") {
      let after_term = await_stop(home, id, TERM_WAIT_MS)?
      current = after_term
      return Ok(current) if is_terminal(current.state)
    }
  }
  let latest = load_reconciled(home, id)?
  if let running = latest.run {
    if runner.stop_child(running, "KILL") {
      let after_kill = await_stop(home, id, KILL_WAIT_MS)?
      current = after_kill
      return Ok(current) if is_terminal(current.state)
    }
  }
  let final = load_reconciled(home, id)?
  return Ok(final) if is_terminal(final.state)
  fail "child did not stop after cancellation"
}

## Refresh one child record (reconciling a dead runner) for an authorized caller.
export proc status(home: Path, id: Str, caller: Str, workspace: Str) -> Result[ChildRecord, Error] {
  require_access(home, id, caller, workspace)
  load_reconciled(home, id)
}

## Wait until the child finishes, waits on a question, or the timeout expires.
export proc wait_for(home: Path, id: Str, caller: Str, workspace: Str, timeout_ms: Int) -> Result[ChildRecord, Error] {
  require_access(home, id, caller, workspace)
  let deadline = (time.monotonic() ?? 0) + timeout_ms * 1000000
  loop {
    let rec = load_reconciled(home, id)?
    return Ok(rec) when is_terminal(rec.state) or rec.state == .Question
    let now = time.monotonic() ?? 0
    return Ok(rec) when now >= deadline
    time.sleep(40ms)
  }
}

## List the child records visible in one workspace, reconciling dead runners once.
export proc list_workspace(home: Path, workspace: Str, caller: Str) -> Result[List[ChildEntry], Error] {
  let base = home / "sessions/v2"
  return Ok([]) unless base.is_dir() ?? false
  let children = fs.children(base, ordered: true) ?? { |cause| return Err(cause) }
  let snap = runner.snapshot()
  let now = time.now()
  let rows: List[ChildEntry] = collect {
    for item in children {
      guard item.kind == "dir" else { continue }
      let id = item.name
      continue unless valid_id(id) or rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
      guard let found = load(home, id)? else { continue }
      continue unless accessible(found, caller, workspace)
      let next = reconciled(found, snap, now)
      if json.encode(next)? != json.encode(found)? { save(home, id, next) }
      yield ChildEntry(id:, record: next)
    }
  }
  Ok(rows)
}

## The children a fork of `parent_id` at the fork point `cut_ts` takes (FX's `forkChildren`):
## every child record whose `parent` is `parent_id` and that existed at or before the fork
## point's line timestamp, in id order.
export proc children_at(home: Path, parent_id: Str, cut_ts: Int) -> Result[List[ChildEntry], Error] {
  let base = home / "sessions/v2"
  return Ok([]) unless base.is_dir() ?? false
  let children = fs.children(base, ordered: true) ?? { |cause| return Err(cause) }
  let rows: List[ChildEntry] = collect {
    for item in children {
      guard item.kind == "dir" else { continue }
      continue unless valid_id(item.name) or rx"^[A-Za-z0-9_-]{1,128}$".matches(item.name)
      guard let found = load(home, item.name)? else { continue }
      continue unless found.parent == parent_id
      continue when found.created_at > cut_ts
      yield ChildEntry(item.name, found)
    }
  }
  Ok(rows)
}

## Copy a fork's share of a source session's subagents into `fork_id` (FX's
## `openForkWithChildren` copies each child the source had at the fork point): each child in
## `children_at(home, source_id, cut_ts)` gets a new child session whose journal holds the
## source child's records written at or before `cut_ts` — a turn still open there ends
## `cancelled` — and a child record under `fork_id` with the source's workspace, prompt, model,
## effort, mode, scope metadata and outcome. Work still open at the fork is `cancelled`, has
## no pending question, steering or lease, and owes its new parent no report. The source's
## children and their journals are untouched. A child with no session journal to copy is
## skipped, as FX's `copyableAtFork` leaves out a child whose log was lost.
export proc fork_children(home: Path, source_id: Str, fork_id: Str, cut_ts: Int) -> Result[List[ChildEntry], Error] {
  fail "invalid fork session id" unless valid_id(fork_id) or rx"^[A-Za-z0-9_-]{1,128}$".matches(fork_id)
  let children = children_at(home, source_id, cut_ts)?
  let copies: List[ChildEntry] = collect {
    for entry in children {
      let record = entry.record
      let copy_id = random.secure_bytes(16)?.hex()
      fail "cannot allocate a child session" if copy_id.is_empty()
      guard store.fork_child_journal(home, entry.id, copy_id, cut_ts)? != null else { continue }
      let open = is_active(record.state)
      let state: ChildState = if open { Cancelled } else { record.state }
      let copied = ChildRecord(
        v: 1,
        parent: fork_id,
        owner: fork_id,
        workspace: record.workspace,
        prompt: record.prompt,
        created_at: record.created_at,
        updated_at: record.updated_at,
        model: record.model,
        effort: record.effort,
        state:,
        mode: record.mode,
        attempts: record.attempts,
        result: record.result,
        error: if open { null } else { record.error },
        worktree: record.worktree,
        branch: record.branch,
        base_revision: record.base_revision,
        writable_paths: record.writable_paths,
        attempt_limit: record.attempt_limit,
        acceptance_proof: record.acceptance_proof,
        stop_on: record.stop_on,
        route: record.route,
        route_status: record.route_status,
        routes_tried: record.routes_tried,
        fallback_detail: record.fallback_detail,
      )
      save(home, copy_id, copied)
      yield ChildEntry(copy_id, copied)
    }
  }
  Ok(copies)
}

## The active child holding one worktree lease in this home, or null when the lease is free.
## Dead runners are reconciled first so their lease is released.
export proc lease_holder(home: Path, lease: Str, except_id: Str) -> Result[Str?, Error] {
  let base = home / "sessions/v2"
  return Ok(null) unless base.is_dir() ?? false
  let items = fs.children(base, ordered: true) ?? { |cause| return Err(cause) }
  let snap = runner.snapshot()
  let now = time.now()
  for item in items {
    guard item.kind == "dir" else { continue }
    let id = item.name
    continue unless valid_id(id) or rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
    continue if id == except_id
    let dir = dir_of(home, id)
    dir.mkdir()
    let _lock = fs.lock(lock_path(home, id), mode: 0o600)?
    guard let found = load(home, id)? else { continue }
    let next = reconciled(found, snap, now)
    if json.encode(next)? != json.encode(found)? { save(home, id, next) }
    if is_active(next.state) {
      if let held = next.lease {
        return Ok(id) when held == lease
      }
    }
  }
  Ok(null)
}

## Write the job file one background runner reads.
export proc write_job(home: Path, id: Str, job: ChildJob) -> Result[Unit, Error] {
  let dir = dir_of(home, id)
  dir.mkdir()
  let _ = dir.chmod(0o700)
  let path = job_path(home, id)
  path.write_atomic(json.encode(job)? + "\n")
  let _ = path.chmod(0o600)
  Ok(())
}

## Read the job file of the current background attempt; null when absent.
export proc read_job(home: Path, id: Str) -> Result[ChildJob?, Error] {
  let path = job_path(home, id)
  return Ok(null) unless path.exists() ?? false
  let decoded = json.decode(path.read_text()?) ?? { return Err(error.failure(f"invalid child job ({.message})")) }
  let job = decoded.require(ChildJob)?
  fail "foreign child job version" unless job.v == 1
  Ok(job)
}

## Remove the job file after an attempt settles.
export proc remove_job(home: Path, id: Str) -> Result[Unit, Error] {
  let _ = job_path(home, id).remove()
  Ok(())
}

proc question_error(arguments: Map[Any], reason: Str, message: Str) -> step.ToolOutcome {
  let body: Map[Any] = {error: {type: "tool_error", reason: reason, message: message, denied: false, tool_name: "question"}}
  step.ToolOutcome(arguments, false, json.encode(body) ?? "{}")
}

## Child-only `question` tool: block until the parent answers, is cancelled, or time runs out.
export proc ask_parent(home: Path, id: Str, control: Path?, deadline: Int?, arguments: Map[Any]) -> Result[step.ToolOutcome, Error] {
  var text = ""
  if let Ok(value) = (arguments.get("text") ?? null).require(Str) {
    text = value.trim()
  } else {
    ()
  }

  if text.is_empty() {
    return Ok(question_error(arguments, "invalid_argument", "question needs non-empty text"))
  }
  let question = ask_question(home, id, text) ?? { return Ok(question_error(arguments, "question_failed", .message)) }
  loop {
    if let dir = control {
      if (dir / f"cancel-{id}").exists() ?? false {
        return Ok(question_error(arguments, "cancelled", "question was cancelled"))
      }
      if (dir / "signal").exists() ?? false {
        return Ok(question_error(arguments, "cancelled", "question was cancelled"))
      }
    }
    if deadline != null {
      if (time.monotonic() ?? 0) >= deadline {
        return Ok(question_error(arguments, "timeout", "question timed out waiting for the parent"))
      }
    }
    match take_answer(home, id, question.id) {
      Ok(value) => {
        if let found = value {
          return Ok(step.ToolOutcome(arguments, true, found.text))
        }
      }
      Err(cause) => {
        return Ok(question_error(arguments, "question_failed", cause.message))
      }
    }
    time.sleep(50ms)
  }
}
