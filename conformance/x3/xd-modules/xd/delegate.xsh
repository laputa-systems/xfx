##! Durable delegation records over the xd runtime: worktree leases and worker supervision.
##!
##! `xd.lease` is one record per worktree. Its claim commit writes the holder, the epoch, the target, base revision,
##! writable paths, branch and the caller's scope verdict in one transaction, or refuses and writes no holder or
##! target. Later claims, releases and takeovers are signals; a stale release or takeover is ignored. A worker is a
##! child of its lease record, so one tree holds the lane and its workers, and cancelling the lease reaches them.
##!
##! `xd.worker` is one record per worker. Launch is a `Once` effect whose command line carries the effect key, so a
##! doubtful launch is reconciled by process identity and never started twice. Polling is a deadline that performs a
##! `Repeatable` observation of the recorded process; stop is the compensating effect of cancellation. One short owner
##! process per call opens the store with `kinds()` and calls `drive`, like the xfx durable driver.

use bytes
use fs
use hash
use json
use process
use time
use xd.gate
use xd.model
use xd.runtime

## Kind of a worktree lease and lane record.
export const LEASE_KIND = "xd.lease"
## Kind of a supervised worker record.
export const WORKER_KIND = "xd.worker"
## Version of both kinds.
export const VERSION = 1

const POLL_MIN_MS = 20
const POLL_MAX_MS = 60000
const POLL_DEFAULT_MS = 1000
const EXIT_SUFFIX = ".exit"
const WRAPPER = r""" "$@"
s=$?
if [ -n "${XD_WORKER_EXIT:-}" ]; then printf '%s\n' "$s" > "${XD_WORKER_EXIT}.tmp" && mv "${XD_WORKER_EXIT}.tmp" "$XD_WORKER_EXIT"; fi
exit "$s"
"""

## The kinds a store must register for these records.
export pure kinds() -> List[runtime.Kind] {
  [runtime.Kind(name: LEASE_KIND, oldest: VERSION, current: VERSION), runtime.Kind(name: WORKER_KIND, oldest: VERSION, current: VERSION)]
}

## The record name of a worktree's lease: `w_` and the first 48 hex digits of the SHA-256 of its path.
export pure lease_name(cwd: Str) -> Str {
  f"w_{hash.sha256(bytes.from_text(cwd)).hex()[..48]}"
}

## The lease record's input: one claim request with the caller's pure scope verdict.
export type LeaseInput = {
  v: Int, cwd: Str, holder: Str, target: Str, base: Str, writable: List[Str], branch: Str?, scope_ok: Bool, reason: Str?,
}

## What a `claim` signal carries.
export type Claim = {
  v: Int, holder: Str, target: Str, base: Str, writable: List[Str], branch: Str?, scope_ok: Bool, reason: Str?,
}

## What a `takeover` signal carries: the epoch the caller saw, and the new holder's claim.
export type Takeover = {
  v: Int, epoch: Int, holder: Str, target: Str, base: Str, writable: List[Str], branch: Str?, scope_ok: Bool, reason: Str?,
}

## What a `release` signal carries.
export type Release = {v: Int, epoch: Int, holder: Str}

## What a `worker` signal carries: one worker to add to the held lane.
export type WorkerRequest = {v: Int, name: Str, argv: List[Str], cwd: Str, log: Str, poll_ms: Int?}

## One command to a lease record: `claim`, `release`, `takeover` or `worker`, with its body.
export type LeaseCommand = {v: Int, kind: Str, body: Any}

## The lease record's checkpoint: free, or held by one holder at an epoch with its lane. `awaiting` numbers the one
## command key (`cmd-<awaiting>`) the record waits on; each key carries one command, so a key is never reused.
export type LeaseState = {
  v: Int, state: Str, epoch: Int, awaiting: Int, holder: Str?, target: Str?, base: Str?, writable: List[Str], branch: Str?,
  claimed_at: Int?, refused: Str?,
}

## A worker's input: the lease it belongs to, its holder and claim epoch, its command, cwd, log file and poll interval.
export type WorkerInput = {v: Int, lease: Str, holder: Str, epoch: Int, argv: List[Str], cwd: Str, log: Str, poll_ms: Int?}

## A worker's checkpoint: where it is, the launch identity, the log size and the last resource sample.
export type WorkerState = {
  v: Int, phase: Str, pid: Int?, start: Int?, log: Str, exit: Str, poll_ms: Int, since: Int, log_bytes: Int,
  rss_bytes: Int?, cpu_ms: Int?, note: Str?,
}

## Payload of the `worker.launch` effect.
export type LaunchPayload = {v: Int, argv: List[Str], cwd: Str, log: Str, exit: Str}
## Result of a launch: the process identity, or the exit code when it ended before the identity was read.
export type LaunchApplied = {v: Int, pid: Int, start: Int?, exit: Int?}
## Payload of the `worker.poll` effect.
export type PollPayload = {v: Int, pid: Int, start: Int?, log: Str, exit: Str}
## Observation of a poll: whether the recorded process still runs, its log size and last resource sample.
export type PollApplied = {v: Int, alive: Bool, exit: Int?, log_bytes: Int, rss_bytes: Int?, cpu_ms: Int?}
## Payload of the `worker.stop` effect.
export type StopPayload = {v: Int, pid: Int, start: Int?}
## Result of a stop: whether the recorded process was signalled, was already gone, or the pid now names another process.
export type StopApplied = {v: Int, stopped: Bool, gone: Bool, reused: Bool}

# One row of the process table as process.list() reports it.
type ProcRow = {pid: Int, status: Str, start_time_ms: Int, rss_bytes: Int?, argv: Str}

## What one `drive` call ended with: the watched task finished, or the store has nothing runnable right now.
export enum ReportStatus: Str { Done = "done", Idle = "idle" }

## Settings of one `drive` call.
export type Options = {stop_on_idle: Bool, store_path: Path?}

## What one `drive` call reports.
export type Report = {status: ReportStatus, kind: Str, verdict: model.Verdict?, outcome: Any, due: Int?}

## Default settings: wait on the store's gate for work and visitors.
export pure options() -> Options { Options(stop_on_idle: false, store_path: null) }

pure finished(verdict: model.Verdict, value: Any) -> model.Step {
  model.Step(children: [], move: .Finish(model.Outcome(verdict:, value:)))
}

pure command_key(awaiting: Int) -> Str { f"cmd-{awaiting}" }

pure park_lease(state: LeaseState) -> model.Step {
  model.Step(children: [], move: .Await(state, [command_key(state.awaiting)], null))
}

pure free_lease(epoch: Int, awaiting: Int, refused: Str?) -> LeaseState {
  LeaseState(v: 1, state: "free", epoch:, awaiting:, holder: null, target: null, base: null, writable: [], branch: null,
    claimed_at: null, refused:)
}

pure held_lease(holder: Str, target: Str, base: Str, writable: List[Str], branch: Str?, epoch: Int, awaiting: Int, now: Int) -> LeaseState {
  LeaseState(v: 1, state: "held", epoch:, awaiting:, holder:, target:, base:, writable:, branch:, claimed_at: now, refused: null)
}

pure refused_by(state: LeaseState, why: Str) -> LeaseState { {...state, refused: why} }

# A malformed command is refused: the record stays as it was, records why and waits for the next command.
pure refused_command(state: LeaseState, awaiting: Int, why: Str) -> model.Step {
  park_lease({...refused_by(state, why), awaiting: awaiting})
}

pure poll_ms_of(given: Int?) -> Int {
  let wanted = given ?? POLL_DEFAULT_MS
  if wanted < POLL_MIN_MS { POLL_MIN_MS } else if wanted > POLL_MAX_MS { POLL_MAX_MS } else { wanted }
}

## Decide the next step of a lease record from its committed state alone.
export pure lease_step(view: runtime.View, now: Int) -> Result[model.Step, Error] {
  let input = view.input.require(LeaseInput)?
  match view.wake {
    model.Started => {
      if input.scope_ok { return Ok(park_lease(held_lease(input.holder, input.target, input.base, input.writable, input.branch, 1, 1, now))) }
      Ok(park_lease(free_lease(0, 1, input.reason ?? "scope refused")))
    }
    model.Signalled(key, value) => {
      let state = view.checkpoint.require(LeaseState)?
      return Err(model.XdError.Invalid(f"signal {key} is not the awaited key")) when key != command_key(state.awaiting)
      let next = state.awaiting + 1
      let parsed = value.require(LeaseCommand)
      if let Err(_) = parsed { return Ok(refused_command(state, next, "the lease command envelope is malformed")) }
      let command = if let Ok(found) = parsed { found } else { fail "unreachable" }
      match command.kind {
        "claim" => {
          if let Ok(claim) = command.body.require(Claim) {
            if state.state == "held" {
              return Ok(park_lease({...refused_by(state, f"the lease is held by {state.holder ?? "another holder"}"), awaiting: next}))
            }
            if !claim.scope_ok { return Ok(park_lease(free_lease(state.epoch, next, claim.reason ?? "scope refused"))) }
            return Ok(park_lease(held_lease(claim.holder, claim.target, claim.base, claim.writable, claim.branch, state.epoch + 1, next, now)))
          }
          Ok(refused_command(state, next, "a claim command is malformed"))
        }
        "release" => {
          if let Ok(said) = command.body.require(Release) {
            if state.state == "held" and said.epoch == state.epoch and said.holder == (state.holder ?? "") {
              return Ok(park_lease(free_lease(state.epoch, next, null)))
            }
            return Ok(park_lease({...state, awaiting: next}))
          }
          Ok(refused_command(state, next, "a release command is malformed"))
        }
        "takeover" => {
          if let Ok(claim) = command.body.require(Takeover) {
            if state.state != "held" or claim.epoch != state.epoch { return Ok(park_lease({...state, awaiting: next})) }
            if !claim.scope_ok { return Ok(park_lease({...refused_by(state, claim.reason ?? "scope refused"), awaiting: next})) }
            return Ok(park_lease(held_lease(claim.holder, claim.target, claim.base, claim.writable, claim.branch, state.epoch + 1, next, now)))
          }
          Ok(refused_command(state, next, "a takeover command is malformed"))
        }
        "worker" => {
          if let Ok(request) = command.body.require(WorkerRequest) {
            return Ok(park_lease({...refused_by(state, "no lane is held"), awaiting: next})) when state.state != "held"
            if !model.name_ok(request.name) { return Ok(park_lease({...refused_by(state, "the worker name is not valid"), awaiting: next})) }
            let poll_ms = poll_ms_of(request.poll_ms)
            let input_of = WorkerInput(v: 1, lease: view.id, holder: state.holder ?? "", epoch: state.epoch, argv: request.argv, cwd: request.cwd,
              log: request.log, poll_ms:)
            let child = model.Child(name: request.name, kind: WORKER_KIND, version: VERSION, input: input_of)
            return Ok(model.Step(children: [child], move: .Await({...state, awaiting: next}, [command_key(next)], null)))
          }
          Ok(refused_command(state, next, "a worker command is malformed"))
        }
        else => Ok(refused_command(state, next, f"unknown lease command {command.kind}"))
      }
    }
    else => {
      let state = view.checkpoint.require(LeaseState)?
      Ok(park_lease(state))
    }
  }
}

## The signal key a record is parked on, or null when it waits on none.
export proc awaiting_key(db: SqliteDb, task: Str) -> Result[Str?, Error] {
  let row = runtime.inspect(db, task)?
  if let found = row {
    if let text = found.parked {
      let parked = json.decode(text)?.require(model.Wait)?
      for key in parked.signals { return Ok(key) }
    }
  }
  Ok(null)
}

## Deliver one command to a parked lease record under the key it waits on. Missing when the record is not parked.
export proc send(db: SqliteDb, task: Str, command: LeaseCommand, now: Int) -> Result[runtime.Delivery, Error] {
  if let key = awaiting_key(db, task)? {
    Ok(runtime.signal(db, task, key, command, now)?)
  } else {
    Ok(.Missing)
  }
}

## Decide the compensating step of a cancelled lease: it ends cancelled and its workers are revoked by the runtime.
export pure lease_cancel(view: runtime.View) -> Result[model.Step, Error] {
  var value: Any = {v: 1, phase: "cancelled", epoch: 0, holder: null, target: null, base: null, branch: null}
  if view.checkpoint != null {
    let state = view.checkpoint.require(LeaseState)?
    value = {v: 1, phase: "cancelled", epoch: state.epoch, holder: state.holder, target: state.target, base: state.base, branch: state.branch}
  }
  Ok(finished(.Cancelled, value))
}

pure launch_payload(input: WorkerInput) -> LaunchPayload {
  LaunchPayload(v: 1, argv: input.argv, cwd: input.cwd, log: input.log, exit: f"{input.log}{EXIT_SUFFIX}")
}

pure launch_request(input: WorkerInput) -> model.Request {
  model.Request(operation: "worker.launch", payload: launch_payload(input), policy: .Once, attempts: 1, delay: 0)
}

pure poll_payload(state: WorkerState) -> PollPayload {
  PollPayload(v: 1, pid: state.pid ?? 0, start: state.start, log: state.log, exit: state.exit)
}

pure stop_payload(state: WorkerState) -> StopPayload { StopPayload(v: 1, pid: state.pid ?? 0, start: state.start) }

proc log_bytes_of(log: Str) -> Result[Int, Error] {
  if let Ok(stat) = fs.stat(fp"{log}") { Ok(stat.size) } else { Ok(0) }
}

proc exit_of(path: Str) -> Result[Int?, Error] {
  if let Ok(text) = fp"{path}".read_text() {
    let trimmed = text.trim()
    return Ok(null) when trimmed == ""
    if let Ok(code) = trimmed.parse_int() { Ok(code) } else { Ok(null) }
  } else {
    Ok(null)
  }
}

## Decide the next step of a worker record from its committed state alone.
export proc worker_step(view: runtime.View, now: Int) -> Result[model.Step, Error] {
  let input = view.input.require(WorkerInput)?
  match view.wake {
    model.Started => {
      let state = WorkerState(v: 1, phase: "launching", pid: null, start: null, log: input.log, exit: f"{input.log}{EXIT_SUFFIX}",
        poll_ms: poll_ms_of(input.poll_ms), since: now, log_bytes: 0, rss_bytes: null, cpu_ms: null, note: null)
      Ok(model.Step(children: [], move: .Perform(state, launch_request(input))))
    }
    model.Elapsed => {
      let state = view.checkpoint.require(WorkerState)?
      let request = model.Request(operation: "worker.poll", payload: poll_payload(state), policy: .Repeatable, attempts: 1, delay: 0)
      Ok(model.Step(children: [], move: .Perform({...state, phase: "checking"}, request)))
    }
    model.Settled(finding) => {
      let state = view.checkpoint.require(WorkerState)?
      if state.phase == "launching" {
        if let .Applied(value) = finding {
          let started = value.require(LaunchApplied)?
          if started.start == null {
            return Ok(finished(.Completed, {v: 1, phase: "exited", pid: started.pid, start: null, exit: started.exit, log_bytes: log_bytes_of(state.log)?}))
          }
          return Ok(model.Step(children: [], move: .SleepUntil({...state, phase: "running", pid: started.pid, start: started.start}, now + state.poll_ms)))
        }
        let note = match finding {
          model.Rejected(text) => text
          model.NotApplied(text) => text
          model.Doubt(text) => text
          else => "the launch did not settle"
        }
        return Ok(finished(.Failed, {v: 1, phase: "failed", note: note}))
      }
      if state.phase == "checking" {
        if let .Applied(value) = finding {
          let seen = value.require(PollApplied)?
          if seen.alive {
            let next = {...state, phase: "running", log_bytes: seen.log_bytes, rss_bytes: seen.rss_bytes, cpu_ms: seen.cpu_ms}
            return Ok(model.Step(children: [], move: .SleepUntil(next, now + state.poll_ms)))
          }
          return Ok(finished(.Completed, {v: 1, phase: "exited", pid: state.pid, start: state.start, exit: seen.exit, log_bytes: seen.log_bytes,
            rss_bytes: state.rss_bytes, cpu_ms: state.cpu_ms}))
        }
        let note = match finding {
          model.Rejected(text) => text
          model.NotApplied(text) => text
          model.Doubt(text) => text
          else => "the poll did not settle"
        }
        return Ok(finished(.Failed, {v: 1, phase: "failed", note: note}))
      }
      Err(model.XdError.Invalid(f"a worker in phase {state.phase} has no effect to settle"))
    }
    else => Err(model.XdError.Invalid("a worker record woke without work"))
  }
}

## Decide the compensating step of a cancelled worker: stop its process group, then end cancelled.
export proc worker_cancel(view: runtime.View, now: Int) -> Result[model.Step, Error] {
  let _ = view.input.require(WorkerInput)?
  if view.checkpoint == null {
    return Ok(finished(.Cancelled, {v: 1, phase: "cancelled", note: "nothing was launched"}))
  }
  let state = view.checkpoint.require(WorkerState)?
  if let .Settled(finding) = view.wake {
    if state.phase == "stopping" {
      if let .Applied(value) = finding {
        let stopped = value.require(StopApplied)?
        return Ok(finished(.Cancelled, {v: 1, phase: "stopped", pid: state.pid, start: state.start, stopped: stopped.stopped, gone: stopped.gone,
          reused: stopped.reused, log_bytes: log_bytes_of(state.log)?}))
      }
      let note = match finding {
        model.Rejected(text) => text
        model.NotApplied(text) => text
        model.Doubt(text) => text
        else => "the stop did not settle"
      }
      return Ok(finished(.Cancelled, {v: 1, phase: "stopped", pid: state.pid, start: state.start, stopped: false, gone: false, reused: false,
        log_bytes: log_bytes_of(state.log)?, note: note}))
    }
    if state.phase == "checking" {
      if let .Applied(value) = finding {
        let seen = value.require(PollApplied)?
        if !seen.alive {
          return Ok(finished(.Cancelled, {v: 1, phase: "exited", pid: state.pid, start: state.start, exit: seen.exit, log_bytes: seen.log_bytes}))
        }
      }
    }
    if state.phase == "launching" {
      # A cancelled worker whose doubtful launch settled applied did start a process; stop it.
      if let .Applied(value) = finding {
        let started = value.require(LaunchApplied)?
        if started.pid > 0 and started.start != null {
          let stopping = {...state, phase: "stopping", pid: started.pid, start: started.start}
          let request = model.Request(operation: "worker.stop", payload: stop_payload(stopping), policy: .Once, attempts: 1, delay: 0)
          return Ok(model.Step(children: [], move: .Perform(stopping, request)))
        }
      }
    }
  }
  let _ = now
  if (state.phase == "running" or state.phase == "checking") and state.pid != null {
    let request = model.Request(operation: "worker.stop", payload: stop_payload(state), policy: .Once, attempts: 1, delay: 0)
    return Ok(model.Step(children: [], move: .Perform({...state, phase: "stopping"}, request)))
  }
  if state.phase == "launching" {
    let note = match view.wake {
      model.Settled(.Applied(_)) => "the launched process had already ended before its identity was read"
      model.Settled(.Rejected(text)) => text
      model.Settled(.Doubt(text)) => text
      model.Settled(.NotApplied(text)) => text
      model.Dropped => "the launch did not apply; nothing was started"
      else => "the launch did not settle"
    }
    return Ok(finished(.Cancelled, {v: 1, phase: "cancelled", note: note}))
  }
  Ok(finished(.Cancelled, {v: 1, phase: "cancelled", note: "nothing was running"}))
}

# How a recorded process identity stands now.
enum Standing: Str { Same = "same", Gone = "gone", Reused = "reused", Unknown = "unknown" }

# One process-table read. `rows` is null when this host lists no processes at all; `lists` is true when the table
# names the current process.
type Table = {rows: List[ProcRow]?, lists: Bool}

proc table() -> Result[Table, Error] {
  let me = process.current_pid()?
  if let Ok(rows) = process.list() {
    let all: List[ProcRow] = collect {
      for row in rows {
        yield ProcRow(pid: row.pid, status: row.status, start_time_ms: row.start_time_ms, rss_bytes: row.rss_bytes,
          argv: row.argv)
      }
    }
    for row in all { return Ok(Table(rows: all, lists: true)) when row.pid == me }
    Ok(Table(rows: all, lists: false))
  } else {
    Ok(Table(rows: null, lists: false))
  }
}

pure no_table() -> Table { Table(rows: null, lists: false) }

pure not_listed(status: Str) -> Bool { status.starts_with("Z") or status.starts_with("X") }

# Compare a recorded `pid` and process start time with one process-table read. `start` is never a wildcard: without
# it the identity is unknown. A zombie or dead entry is gone; a different start time means the pid was reused.
pure standing_of(tab: Table, pid: Int, start: Int?) -> Standing {
  return .Unknown when !tab.lists
  for row in tab.rows ?? [] {
    if row.pid == pid {
      return .Gone when not_listed(row.status)
      return .Unknown when start == null
      return if row.start_time_ms == start { .Same } else { .Reused }
    }
  }
  .Gone
}

# Start time of a live listed process, from the same table read; `null` when the table does not name it.
pure start_in(tab: Table, pid: Int) -> Int? {
  for row in tab.rows ?? [] {
    return row.start_time_ms when row.pid == pid and !not_listed(row.status)
  }
  null
}

# Resident set of the recorded identity, from the same table read.
pure rss_in(tab: Table, pid: Int, start: Int?) -> Int? {
  for row in tab.rows ?? [] {
    if row.pid == pid and !not_listed(row.status) {
      return null when start == null or row.start_time_ms != start
      return row.rss_bytes
    }
  }
  null
}

pure launch_marker(key: Str) -> Str { f"xd-worker:{key}" }

## Perform one worker effect: launch the process, observe it, or stop its process group.
export proc perform(effect: runtime.Effect) -> Result[model.Finding, Error] {
  match effect.operation {
    "worker.launch" => {
      let payload = effect.payload.require(LaunchPayload)?
      return Ok(.NotApplied("this host lists no processes")) unless table()?.lists
      var argv = ["/bin/sh", "-c", WRAPPER, launch_marker(effect.key)]
      argv += payload.argv
      let plan = process.command_argv("/bin/sh", argv, cwd: fp"{payload.cwd}", env: {XD_WORKER_EXIT: payload.exit},
        stdout: fp"{payload.log}", stderr: fp"{payload.log}", detach: true, new_session: true)
      if let Ok(child) = process.spawn(plan) {
        let pid = child.pid
        let start = start_in(table() ?? no_table(), pid)
        return Ok(.Applied(LaunchApplied(v: 1, pid:, start:, exit: null))) when start != null
        let exit = exit_of(payload.exit)?
        return Ok(.Applied(LaunchApplied(v: 1, pid:, start: null, exit:))) when exit != null
        # The pid is not listed yet and no exit status is written; a reconcile looks the marker up once more.
        return Ok(.Doubt("the process identity could not be read"))
      }
      Ok(.NotApplied("the worker could not start"))
    }
    "worker.poll" => {
      let payload = effect.payload.require(PollPayload)?
      let rows = table()?
      let stand = standing_of(rows, payload.pid, payload.start)
      # The log size is read after the identity check, so a worker that just exited is reported with the log it wrote.
      let bytes = log_bytes_of(payload.log)?
      match stand {
        Same => Ok(.Applied(PollApplied(v: 1, alive: true, exit: null, log_bytes: bytes, rss_bytes: rss_in(rows, payload.pid, payload.start), cpu_ms: null)))
        Gone => Ok(.Applied(PollApplied(v: 1, alive: false, exit: exit_of(payload.exit)?, log_bytes: bytes, rss_bytes: null, cpu_ms: null)))
        Reused => Ok(.Applied(PollApplied(v: 1, alive: false, exit: null, log_bytes: bytes, rss_bytes: null, cpu_ms: null)))
        Unknown => Ok(.Rejected("the recorded process identity is unknown: no start time or no process table"))
      }
    }
    "worker.stop" => {
      let payload = effect.payload.require(StopPayload)?
      match standing_of(table()?, payload.pid, payload.start) {
        Gone => Ok(.Applied(StopApplied(v: 1, stopped: false, gone: true, reused: false)))
        Reused => Ok(.Applied(StopApplied(v: 1, stopped: false, gone: false, reused: true)))
        Unknown => Ok(.Rejected("the recorded process identity is unknown; nothing was signalled"))
        Same => {
          let group = process.kill_group(payload.pid, signal: "KILL")
          let single = process.kill(payload.pid, signal: "KILL")
          let signalled = group is Ok(_) or single is Ok(_)
          match standing_of(table()?, payload.pid, payload.start) {
            Gone => Ok(.Applied(StopApplied(v: 1, stopped: signalled, gone: true, reused: false)))
            Reused => Ok(.Applied(StopApplied(v: 1, stopped: signalled, gone: false, reused: true)))
            else => Ok(.Applied(StopApplied(v: 1, stopped: signalled, gone: false, reused: false)))
          }
        }
      }
    }
    else => Err(model.XdError.Invalid(f"unknown delegate operation {effect.operation}"))
  }
}

## Reconcile one doubtful delegate effect: a launch is found by the marker in the command line it was started with.
export proc reconcile(effect: runtime.Effect) -> Result[model.Finding, Error] {
  match effect.operation {
    "worker.launch" => {
      let payload = effect.payload.require(LaunchPayload)?
      let marker = launch_marker(effect.key)
      let tab = table()?
      return Ok(.Doubt("this host lists no processes")) when tab.rows == null
      for row in tab.rows {
        continue when not_listed(row.status)
        let text = row.argv
        if marker in text {
          return Ok(.Applied(LaunchApplied(v: 1, pid: row.pid, start: row.start_time_ms, exit: null)))
        }
      }
      let exit = exit_of(payload.exit)?
      return Ok(.Applied(LaunchApplied(v: 1, pid: 0, start: null, exit:))) when exit != null
      return Ok(.Doubt("this host lists no processes")) unless tab.lists
      Ok(.NotApplied("no process carries the launch marker"))
    }
    "worker.stop" => {
      let payload = effect.payload.require(StopPayload)?
      match standing_of(table()?, payload.pid, payload.start) {
        Gone => Ok(.Applied(StopApplied(v: 1, stopped: false, gone: true, reused: false)))
        Reused => Ok(.Applied(StopApplied(v: 1, stopped: false, gone: false, reused: true)))
        Unknown => Ok(.Doubt("the recorded process identity is unknown"))
        Same => Ok(.NotApplied("the worker is still running"))
      }
    }
    "worker.poll" => perform(effect)
    else => Err(model.XdError.Invalid(f"unknown delegate operation {effect.operation}"))
  }
}

proc commit_step(owner: runtime.Owner, view: runtime.View, step: model.Step) -> Result[Unit, Error] {
  match runtime.commit(owner, view, step, time.now()) {
    Ok(.Committed(_)) => Ok(())
    Ok(.Broke(_, why)) => fail f"xd refused the step: {why}"
    Ok(_) => Err(model.XdError.Invalid("unexpected receipt"))
    Err(model.XdError.Stale {..}) => Ok(())
    Err(cause) => Err(cause)
  }
}

proc settle_step(owner: runtime.Owner, effect: runtime.Effect, finding: model.Finding) -> Result[Unit, Error] {
  match runtime.settle(owner, effect, finding, time.now()) {
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(cause) => Err(cause)
  }
}

## Drive the store until task `name` finishes or the store is idle. Every turn of a lease or worker record in the store
## is handled, so one call also settles a wake that belongs to another record of the same store. When the watched
## task is a worker that finished, its lease is released if the worker's holder still holds it.
export proc drive(owner: runtime.Owner, name: Str, settings: Options) -> Result[Report, Error] {
  var door: gate.Gate? = null
  if settings.store_path != null { door = gate.listen(settings.store_path ?? fp".")? }
  defer { if let open = door { let _ = gate.shut(open) } }
  loop {
    let row = runtime.inspect(owner.db, name)?
    if row == null { fail f"task {name} is missing" }
    if row.phase == .Done {
      let outcome: Any = if row.value == null { null } else { json.decode(row.value)? }
      if row.kind == WORKER_KIND {
        let input = json.decode(row.input)?.require(WorkerInput)?
        let lease = runtime.inspect(owner.db, input.lease)?
        if lease != null and lease.phase != .Done {
          if let checkpoint = lease.checkpoint {
            let state = json.decode(checkpoint)?.require(LeaseState)?
            if state.state == "held" and state.holder == input.holder and state.epoch == input.epoch {
              let command = LeaseCommand(v: 1, kind: "release", body: Release(v: 1, epoch: state.epoch, holder: input.holder))
              let sent = send(owner.db, input.lease, command, time.now())?
              if sent == .Delivered {
                let inner = Options(stop_on_idle: true, store_path: null)
                let _ = drive(owner, input.lease, inner)?
              }
            }
          }
        }
      }
      return Ok(Report(status: .Done, kind: row.kind, verdict: row.verdict, outcome:, due: null))
    }
    let now = time.now()
    match runtime.next(owner, now)? {
      runtime.Idle(due) => {
        if settings.stop_on_idle { return Ok(Report(status: .Idle, kind: row.kind, verdict: null, outcome: null, due:)) }
        if let open = door {
          let _ = gate.park(open, due, now)?
          continue
        }
        if due != null {
          let remaining = (due ?? now) - time.now()
          if remaining > 0 { let _ = time.sleep(time.millis(remaining)) }
          continue
        }
        return Ok(Report(status: .Idle, kind: row.kind, verdict: null, outcome: null, due: null))
      }
      runtime.Advance(view) => {
        let step = if view.kind == LEASE_KIND { lease_step(view, now)? } else if view.kind == WORKER_KIND { worker_step(view, now)? } else {
          fail f"unknown delegate kind {view.kind}" }
        commit_step(owner, view, step)
      }
      runtime.Cancel(view) => {
        let step = if view.kind == LEASE_KIND { lease_cancel(view)? } else if view.kind == WORKER_KIND { worker_cancel(view, now)? } else {
          fail f"unknown delegate kind {view.kind}" }
        commit_step(owner, view, step)
      }
      runtime.Perform(effect) => { settle_step(owner, effect, perform(effect)?) }
      runtime.Reconcile(effect) => { settle_step(owner, effect, reconcile(effect)?) }
    }
  }
}
