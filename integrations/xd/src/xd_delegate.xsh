##! XD-backed delegation for XFX children: xd.lease worktree claims, xd.worker supervision,
##! release, takeover, cancellation and status/recovery against one xd store.
##!
##! Opt-in integration: the xd store file is an explicit `store` argument or `XFX_XD_STORE`.
##! Every call opens the store with `delegate.kinds()`, drives records with
##! `delegate.drive(..., Options(stop_on_idle: true, store_path: null))` (no gate socket) and
##! closes the owner: one short owner process per call, no daemon. The adapter owns the
##! mapping between an XFX child record and its `xd.lease`/`xd.worker` records; XFX keeps the
##! child state machine, prompts, steering, questions, routes and the session journal.

use json
use time
use xd.delegate
use xd.model
use xd.runtime as xdrt
use session.admission
use session.child
use session.child_process as runner

## One worker's last observed state, from its WorkerState checkpoint or its final outcome.
export type WorkerView = {
  phase: Str,
  pid: Int?,
  start: Int?,
  exit_code: Int?,
  log_bytes: Int,
  rss_bytes: Int?,
  alive: Bool,
  note: Str?,
}

## A worker launch as the adapter records it on the child: worker reference, lease and process identity.
export type Spawned = {
  worker: Str,
  lease: Str,
  name: Str,
  epoch: Int,
  holder: Str,
  pid: Int,
  start: Int,
  phase: Str,
}

## Lease and worker view of one child as the xd store reports it after one poll observation.
export type Snapshot = {
  lease: Str,
  state: Str,
  epoch: Int,
  holder: Str?,
  refused: Str?,
  target: Str?,
  base: Str?,
  branch: Str?,
  worker: Str?,
  phase: Str,
  pid: Int?,
  start: Int?,
  exit_code: Int?,
  log: Str,
  log_bytes: Int,
  rss_bytes: Int?,
  alive: Bool,
  note: Str?,
  child_state: child.ChildState,
  child_error: Str?,
}

## Final outcome of one cancelled xd task (a worker or a lease record).
export type CancelReport = {
  target: Str,
  verdict: Str,
  phase: Str,
  epoch: Int?,
  holder: Str?,
  pid: Int?,
  start: Int?,
  exit_code: Int?,
  stopped: Bool?,
  gone: Bool?,
  reused: Bool?,
  note: Str?,
}

pure verdict_name(verdict: model.Verdict?) -> Str {
  if let found = verdict {
    if found == .Completed { return "completed" }
    if found == .Failed { return "failed" }
    if found == .Cancelled { return "cancelled" }
    if found == .Faulted { return "faulted" }
  }
  ""
}

pure delivery_name(delivery: xdrt.Delivery) -> Str {
  if delivery == .Delivered { return "delivered" }
  if delivery == .Repeated { return "duplicate" }
  if delivery == .Differs { return "conflict" }
  if delivery == .Shut { return "closed" }
  if delivery == .Missing { return "not-found" }
  "full"
}

pure admission_name(admission: xdrt.Admission) -> Str {
  if admission == .Admitted { return "admitted" }
  if admission == .Duplicate { return "duplicate" }
  if admission == .Conflict { return "conflict" }
  "full"
}

pure text_of(fields: Map[Any], key: Str) -> Str? {
  if let Ok(value) = (fields.get(key) ?? null).require(Str) { return value }
  null
}

pure int_of(fields: Map[Any], key: Str) -> Int? {
  if let Ok(value) = (fields.get(key) ?? null).require(Int) { return value }
  null
}

pure bool_of(fields: Map[Any], key: Str) -> Bool? {
  if let Ok(value) = (fields.get(key) ?? null).require(Bool) { return value }
  null
}

pure pick_text(first: Str?, fallback: Str?) -> Str? {
  if let found = first { return found }
  fallback
}

pure pick_int(first: Int?, fallback: Int?) -> Int? {
  if let found = first { return found }
  fallback
}

pure pick_bool(first: Bool?, fallback: Bool?) -> Bool? {
  if let found = first { return found }
  fallback
}

## The xd store file from an explicit path or the `XFX_XD_STORE` environment variable.
export proc store_of(store: Path? = null) -> Result[Path, Error] {
  if let given = store { return Ok(given) }
  let value = (e"XFX_XD_STORE" ?? "").trim()
  fail "the xd store path is not set (pass a store path or set XFX_XD_STORE)" if value.is_empty()
  Ok(fp"{value}")
}

# Open the store with the delegation kinds registered; the store file is created 0600 by xd.
proc open_store(store: Path) -> Result[xdrt.Owner, Error] {
  store.parent().mkdir()
  xdrt.open(store, delegate.kinds())
}

proc drive_once(owner: xdrt.Owner, name: Str) -> Result[delegate.Report, Error] {
  delegate.drive(owner, name, delegate.Options(stop_on_idle: true, store_path: null))
}

proc await_row(owner: xdrt.Owner, name: Str) -> Result[xdrt.Row, Error] {
  let row = xdrt.inspect(owner.db, name)?
  guard let found = row else { fail f"xd task {name} is missing" }
  Ok(found)
}

proc lease_state_of_row(row: xdrt.Row) -> Result[delegate.LeaseState, Error] {
  guard let text = row.checkpoint else { fail f"xd lease {row.id} has no committed state" }
  Ok(json.decode(text)?.require(delegate.LeaseState)?)
}

proc worker_view(row: xdrt.Row) -> Result[WorkerView, Error] {
  if row.phase == .Done {
    var view = WorkerView(phase: verdict_name(row.verdict), pid: null, start: null, exit_code: null, log_bytes: 0,
      rss_bytes: null, alive: false, note: null)
    if let text = row.value {
      if let Ok(decoded) = json.decode(text) {
        if let Ok(fields) = decoded.require(Map[Any]) {
          view = WorkerView(
            phase: pick_text(text_of(fields, "phase"), view.phase) ?? view.phase,
            pid: pick_int(int_of(fields, "pid"), view.pid),
            start: pick_int(int_of(fields, "start"), view.start),
            exit_code: pick_int(int_of(fields, "exit"), view.exit_code),
            log_bytes: int_of(fields, "log_bytes") ?? view.log_bytes,
            rss_bytes: pick_int(int_of(fields, "rss_bytes"), view.rss_bytes),
            alive: false,
            note: pick_text(text_of(fields, "note"), view.note),
          )
        }
      }
    }
    return Ok(view)
  }
  if let text = row.checkpoint {
    let state = json.decode(text)?.require(delegate.WorkerState)?
    let live = state.phase == "launching" or state.phase == "running" or state.phase == "checking" or state.phase == "stopping"
    return Ok(WorkerView(phase: state.phase, pid: state.pid, start: state.start, exit_code: null, log_bytes: state.log_bytes,
      rss_bytes: state.rss_bytes, alive: live, note: state.note))
  }
  Ok(WorkerView(phase: "starting", pid: null, start: null, exit_code: null, log_bytes: 0, rss_bytes: null, alive: true, note: null))
}

proc cancel_report(row: xdrt.Row) -> Result[CancelReport, Error] {
  var report = CancelReport(target: row.id, verdict: verdict_name(row.verdict), phase: verdict_name(row.verdict), epoch: null,
    holder: null, pid: null, start: null, exit_code: null, stopped: null, gone: null, reused: null, note: null)
  if let text = row.value {
    if let Ok(decoded) = json.decode(text) {
      if let Ok(fields) = decoded.require(Map[Any]) {
        report = CancelReport(
          target: row.id,
          verdict: report.verdict,
          phase: pick_text(text_of(fields, "phase"), report.phase) ?? report.phase,
          epoch: pick_int(int_of(fields, "epoch"), report.epoch),
          holder: pick_text(text_of(fields, "holder"), report.holder),
          pid: pick_int(int_of(fields, "pid"), report.pid),
          start: pick_int(int_of(fields, "start"), report.start),
          exit_code: pick_int(int_of(fields, "exit"), report.exit_code),
          stopped: pick_bool(bool_of(fields, "stopped"), report.stopped),
          gone: pick_bool(bool_of(fields, "gone"), report.gone),
          reused: pick_bool(bool_of(fields, "reused"), report.reused),
          note: pick_text(text_of(fields, "note"), report.note),
        )
      }
    }
  }
  Ok(report)
}

proc read_lease(store: Path, lease: Str) -> Result[delegate.LeaseState, Error] {
  let owner = open_store(store)?
  defer { let _ = xdrt.close(owner) }
  let row = await_row(owner, lease)?
  fail f"xd lease {lease} has ended ({verdict_name(row.verdict)})" if row.phase == .Done
  lease_state_of_row(row)
}

proc load_child(home: Path, id: Str) -> Result[child.ChildRecord, Error] {
  guard let record = child.load(home, id)? else { fail "unknown child session" }
  Ok(record)
}

proc lease_name_of(record: child.ChildRecord) -> Result[Str, Error] {
  if let worktree = record.worktree { return Ok(delegate.lease_name(worktree)) }
  if let lease = record.lease { return Ok(lease) }
  fail "child has no worktree lease"
}

proc commit_step(owner: xdrt.Owner, view: xdrt.View, step: model.Step) -> Result[Unit, Error] {
  match xdrt.commit(owner, view, step, time.now()) {
    Ok(.Committed(_)) => Ok(())
    Ok(.Broke(_, why)) => fail f"xd refused the step: {why}"
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(cause) => Err(cause)
  }
}

proc settle_step(owner: xdrt.Owner, effect: xdrt.Effect, finding: model.Finding) -> Result[Unit, Error] {
  match xdrt.settle(owner, effect, finding, time.now()) {
    Ok(_) => Ok(())
    Err(model.XdError.Stale {..}) => Ok(())
    Err(cause) => Err(cause)
  }
}

# Drive the store until the target worker record has made one fresh poll observation, finished, or its
# next wake is beyond the observation bound.
proc observe_worker(owner: xdrt.Owner, name: Str) -> Result[Unit, Error] {
  var fresh = false
  var steps = 0
  loop {
    steps += 1
    fail f"xd worker {name} did not settle within the observation bound" when steps > 512
    let row = await_row(owner, name)?
    break when row.phase == .Done
    let now = time.now()
    match xdrt.next(owner, now)? {
      xdrt.Idle(due) => {
        guard let at = due else { break }
        let gap = at - now
        if gap > 0 {
          break when gap > 6000
          time.sleep(time.millis(gap))
        }
      }
      xdrt.Advance(view) => {
        let step = if view.kind == delegate.LEASE_KIND {
          delegate.lease_step(view, now)?
        } else if view.kind == delegate.WORKER_KIND {
          delegate.worker_step(view, now)?
        } else {
          fail f"unknown delegate kind {view.kind}"
        }
        commit_step(owner, view, step)?
        break when fresh and view.id == name
      }
      xdrt.Cancel(view) => {
        let step = if view.kind == delegate.LEASE_KIND {
          delegate.lease_cancel(view)?
        } else if view.kind == delegate.WORKER_KIND {
          delegate.worker_cancel(view, now)?
        } else {
          fail f"unknown delegate kind {view.kind}"
        }
        commit_step(owner, view, step)?
      }
      xdrt.Perform(effect) => {
        let finding = delegate.perform(effect)?
        if effect.task == name and effect.operation == "worker.poll" { fresh = true }
        settle_step(owner, effect, finding)?
      }
      xdrt.Reconcile(effect) => {
        let finding = delegate.reconcile(effect)?
        if effect.task == name { fresh = true }
        settle_step(owner, effect, finding)?
      }
    }
  }
  Ok(())
}

# Cancel every live worker below a lease and drive each to done (worker.stop by identity).
proc cancel_workers(owner: xdrt.Owner, lease: Str, reason: Str) -> Result[List[Str], Error] {
  let prefix = lease + "/"
  var marked: List[Str] = []
  var passes = 0
  loop {
    passes += 1
    fail f"cancelling the workers of {lease} did not settle" when passes > 128
    let live = [found.id for found in xdrt.list(owner.db, after: lease, limit: 1000, finished: false)? if found.id.starts_with(prefix)]
    break when live.is_empty()
    for id in live {
      if !(id in marked) {
        let _ = xdrt.cancel(owner.db, id, reason)?
        marked += [id]
      }
    }
    for id in live { let _ = drive_once(owner, id)? }
  }
  Ok(marked)
}

proc cancel_target(owner: xdrt.Owner, target: Str, reason: Str) -> Result[CancelReport, Error] {
  let row = await_row(owner, target)?
  if row.phase == .Done {
    # A finished worker releases its lease when still held at its own epoch and holder.
    let _ = drive_once(owner, target)?
    return cancel_report(await_row(owner, target)?)
  }
  let marked = xdrt.cancel(owner.db, target, reason)?
  if marked == .Nowhere { fail f"xd task {target} is missing" }
  let prefix = target + "/"
  var passes = 0
  var last = ""
  loop {
    passes += 1
    fail f"xd cancel of {target} did not settle" when passes > 256
    let live = [found.id for found in xdrt.list(owner.db, after: "", limit: 1000, finished: false)? if found.id == target or found.id.starts_with(prefix)]
    break when live.is_empty()
    var signature = ""
    for id in live {
      let found = await_row(owner, id)?
      signature += f"{id}:{found.revision}:{found.phase};"
    }
    fail f"xd cancel of {target} stalled" if signature == last
    last = signature
    for id in live { let _ = drive_once(owner, id)? }
  }
  cancel_report(await_row(owner, target)?)
}

## Claim the xd.lease record of one scoped child: create the record with the claim input on first
## admission, or send a claim command for the next epoch when the record is free. A held record is
## returned as it is when the child already holds it at the recorded epoch (resume after takeover);
## a refusal (`scope_ok` false or a held record) fails with the recorded reason and records no lane.
export proc admit(home: Path, child_id: Str, record: child.ChildRecord, store: Path? = null, scope_ok: Bool = true, reason: Str? = null) -> Result[delegate.LeaseState, Error] {
  fail "invalid child session id" unless child.valid_id(child_id)
  guard let worktree = record.worktree else { fail "child has no admitted worktree to lease" }
  let base = record.base_revision ?? ""
  fail "child has no admitted base revision" if base.is_empty()
  let lease = delegate.lease_name(worktree)
  if let expected = record.lease { fail f"lease name mismatch: record {expected} is not xd lease {lease}" unless expected == lease }
  let planned = admission.lease_name(worktree)
  fail f"lease name mismatch: xfx {planned} is not xd lease {lease}" unless planned == lease
  let root = admission.repo_root(record.workspace)?
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  let now = time.now()
  let row = xdrt.inspect(owner.db, lease)?
  if let found = row {
    fail f"xd lease {lease} has ended ({verdict_name(found.verdict)}); a finished lease record cannot be reclaimed" if found.phase == .Done
    let state = lease_state_of_row(found)?
    if state.state == "held" {
      let mine = state.holder == child_id
      var same_epoch = false
      if let recorded = record.lease_epoch { if recorded == state.epoch { same_epoch = true } }
      if mine or same_epoch {
        let _ = child.record_lease_epoch(home, child_id, state.epoch)?
        return Ok(state)
      }
      fail f"worktree {worktree} is held in the xd store by {state.holder ?? "another holder"} (lease {lease}, epoch {state.epoch})"
    }
    let claim = delegate.Claim(v: 1, holder: child_id, target: root, base: base, writable: record.writable_paths,
      branch: record.branch, scope_ok: scope_ok, reason: reason)
    let delivered = delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "claim", body: claim), now)?
    fail f"xd lease {lease} did not accept a claim command ({delivery_name(delivered)})" unless delivered == .Delivered
    let _ = drive_once(owner, lease)?
    let after_row = await_row(owner, lease)?
    fail f"xd lease {lease} ended during the claim ({verdict_name(after_row.verdict)})" if after_row.phase == .Done
    let after = lease_state_of_row(after_row)?
    if after.state != "held" { fail f"xd lease claim for {lease} refused: {after.refused ?? "scope refused"}" }
    fail f"xd lease {lease} was claimed by {after.holder ?? "another holder"}" unless after.holder == child_id
    let _ = child.record_lease_epoch(home, child_id, after.epoch)?
    return Ok(after)
  }
  let input = delegate.LeaseInput(v: 1, cwd: worktree, holder: child_id, target: root, base: base, writable: record.writable_paths,
    branch: record.branch, scope_ok: scope_ok, reason: reason)
  let admitted = xdrt.submit(owner.db, model.Child(name: lease, kind: delegate.LEASE_KIND, version: delegate.VERSION, input: input), now)?
  fail f"xd lease {lease} could not be created ({admission_name(admitted)})" unless admitted == .Admitted
  let _ = drive_once(owner, lease)?
  let after_row = await_row(owner, lease)?
  fail f"xd lease {lease} ended during the claim ({verdict_name(after_row.verdict)})" if after_row.phase == .Done
  let after = lease_state_of_row(after_row)?
  if after.state != "held" { fail f"xd lease claim for {lease} refused: {after.refused ?? "scope refused"}" }
  fail f"xd lease {lease} was claimed by {after.holder ?? "another holder"}" unless after.holder == child_id
  let _ = child.record_lease_epoch(home, child_id, after.epoch)?
  Ok(after)
}

## Submit a `worker` command to a held lease and drive until the launch identity is recorded; writes
## the worker reference and the runner identity onto the child record (`worker` and `run`).
export proc spawn_worker(home: Path, child_id: Str, lease: Str, epoch: Int, holder: Str, argv: List[Str], cwd: Str, log: Str, store: Path? = null, poll_ms: Int = 1000) -> Result[Spawned, Error] {
  fail "invalid child session id" unless child.valid_id(child_id)
  fail "a worker needs a non-empty argv" if argv.is_empty()
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  let state = lease_state_of_row(await_row(owner, lease)?)?
  fail f"xd lease {lease} is {state.state}, not held" unless state.state == "held"
  fail f"xd lease {lease} is held by {state.holder ?? "no holder"}, not {holder}" unless state.holder == holder
  fail f"xd lease {lease} is at epoch {state.epoch}, not {epoch}" unless state.epoch == epoch
  let record = load_child(home, child_id)?
  let name = f"w-{record.attempts}"
  let worker_id = f"{lease}/{name}"
  let existing = xdrt.inspect(owner.db, worker_id)?
  if existing == null {
    let request = delegate.WorkerRequest(v: 1, name: name, argv: argv, cwd: cwd, log: log, poll_ms: poll_ms)
    let delivered = delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "worker", body: request), time.now())?
    fail f"xd lease {lease} did not accept a worker command ({delivery_name(delivered)})" unless delivered == .Delivered
  }
  let _ = drive_once(owner, lease)?
  let created = xdrt.inspect(owner.db, worker_id)?
  if created == null {
    let after = lease_state_of_row(await_row(owner, lease)?)?
    fail f"xd worker {worker_id} was not created: {after.refused ?? "the worker command was refused"}"
  }
  let _ = drive_once(owner, worker_id)?
  let row = await_row(owner, worker_id)?
  let view = worker_view(row)?
  fail f"xd worker {worker_id} ended before its process identity was read ({view.note ?? f"phase {view.phase}"})" if row.phase == .Done and view.start == null
  guard let pid = view.pid else { fail f"xd worker {worker_id} records no pid (phase {view.phase})" }
  guard let start = view.start else { fail f"xd worker {worker_id} records no process start (phase {view.phase})" }
  let run_value = child.ChildRun(pid: pid, start: f"{start}", start_ms: start)
  let _ = child.after_spawn(home, child_id, record.attempts, run_value, worker: worker_id)?
  Ok(Spawned(worker: worker_id, lease: lease, name: name, epoch: epoch, holder: holder, pid: pid, start: start, phase: view.phase))
}

## Launch one attempt of a scoped child through its lease's `worker` command: the XFX child runner
## command, the child's worktree as cwd and `<home>/sessions/v2/<child>/runner.log` as log.
export proc spawn_child(home: Path, child_id: Str, store: Path? = null, poll_ms: Int = 1000) -> Result[Spawned, Error] {
  let record = load_child(home, child_id)?
  guard let worktree = record.worktree else { fail "child has no admitted worktree" }
  let lease = delegate.lease_name(worktree)
  let path = store_of(store)?
  let state = read_lease(path, lease)?
  fail f"xd lease {lease} is {state.state}, not held" unless state.state == "held"
  if let recorded = record.lease_epoch { fail f"xd lease {lease} is at epoch {state.epoch}, not the recorded epoch {recorded}" unless recorded == state.epoch }
  guard let holder = state.holder else { fail f"xd lease {lease} has no holder" }
  let argv = runner.runner_argv(home, child_id)?
  let log = f"{home}/sessions/v2/{child_id}/runner.log"
  spawn_worker(home, child_id, lease, state.epoch, holder, argv, worktree, log, store: path, poll_ms: poll_ms)
}

## Release the child's xd.lease record when it is still held by the expected holder at the expected
## epoch; returns the final state. A free or already released record is a no-op; a record absent from
## the store is null.
export proc release(home: Path, child_id: Str, store: Path? = null, holder: Str? = null, epoch: Int? = null) -> Result[delegate.LeaseState?, Error] {
  let record = load_child(home, child_id)?
  let lease = lease_name_of(record)?
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  let row = xdrt.inspect(owner.db, lease)?
  guard let found = row else { return Ok(null) }
  if found.phase == .Done { return Ok(null) }
  let state = lease_state_of_row(found)?
  return Ok(state) unless state.state == "held"
  let expected_holder = holder ?? child_id
  return Ok(state) unless state.holder == expected_holder
  let wanted = pick_int(epoch, pick_int(record.lease_epoch, state.epoch)) ?? state.epoch
  return Ok(state) unless wanted == state.epoch
  let command = delegate.LeaseCommand(v: 1, kind: "release", body: delegate.Release(v: 1, epoch: state.epoch, holder: expected_holder))
  let delivered = delegate.send(owner.db, lease, command, time.now())?
  return Ok(state) unless delivered == .Delivered
  let _ = drive_once(owner, lease)?
  let after = xdrt.inspect(owner.db, lease)?
  guard let written = after else { return Ok(null) }
  if written.phase == .Done { return Ok(null) }
  lease_state_of_row(written)
}

## Hand the child's held lane to a new holder at the next epoch (BR-06): live workers of the previous
## holder are stopped by identity first, then the takeover command commits the new holder and epoch.
## The child record records the new lease epoch and drops its worker reference for the next attempt.
export proc takeover(home: Path, child_id: Str, new_holder: Str, store: Path? = null, expected: Int? = null) -> Result[delegate.LeaseState, Error] {
  fail "a takeover needs a new holder" if new_holder.is_empty()
  let record = load_child(home, child_id)?
  guard let worktree = record.worktree else { fail "child has no admitted worktree" }
  let lease = delegate.lease_name(worktree)
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  let before = lease_state_of_row(await_row(owner, lease)?)?
  fail f"xd lease {lease} is {before.state}, not held" unless before.state == "held"
  let seen = expected ?? record.lease_epoch ?? before.epoch
  fail f"stale xd takeover: lease {lease} is at epoch {before.epoch}, not {seen}" unless seen == before.epoch
  # Stop workers of the previous holder first. A worker ending at its own holder and epoch
  # auto-releases the lease, so the new holder then claims the next epoch instead of taking
  # over a held record; both paths move the lane to new_holder at before.epoch + 1.
  let stopped = cancel_workers(owner, lease, f"lease taken over by {new_holder}")?
  let after_stop = lease_state_of_row(await_row(owner, lease)?)?
  fail f"xd lease takeover of {lease} failed: the lease is {after_stop.state}" unless after_stop.state == "held" or after_stop.state == "free"
  let target = if let given = before.target { given } else { admission.repo_root(record.workspace)? }
  let base = pick_text(before.base, record.base_revision) ?? ""
  let writable = if before.writable.is_empty() { record.writable_paths } else { before.writable }
  let branch = pick_text(before.branch, record.branch)
  let command = if after_stop.state == "held" {
    delegate.LeaseCommand(v: 1, kind: "takeover", body: delegate.Takeover(v: 1, epoch: after_stop.epoch, holder: new_holder, target: target, base: base,
      writable: writable, branch: branch, scope_ok: true, reason: null))
  } else {
    delegate.LeaseCommand(v: 1, kind: "claim", body: delegate.Claim(v: 1, holder: new_holder, target: target, base: base, writable: writable,
      branch: branch, scope_ok: true, reason: null))
  }
  let delivered = delegate.send(owner.db, lease, command, time.now())?
  fail f"xd lease {lease} did not accept a takeover command ({delivery_name(delivered)})" unless delivered == .Delivered
  let _ = drive_once(owner, lease)?
  let after = lease_state_of_row(await_row(owner, lease)?)?
  fail f"xd lease takeover of {lease} was refused: {after.refused ?? f"state {after.state}"}" unless after.state == "held" and after.holder == new_holder and after.epoch == before.epoch + 1
  let _ = child.record_takeover(home, child_id, lease, after.epoch)?
  if !stopped.is_empty() { let _ = child.worker_ended(home, child_id, "runner process is gone")? }
  Ok(after)
}

## Drive one named lease or worker record with one short owner, returning the report of
## `delegate.drive(..., Options(stop_on_idle: true, store_path: null))`.
export proc drive(store: Path, name: Str, stop_on_idle: Bool = true) -> Result[delegate.Report, Error] {
  let owner = open_store(store)?
  defer { let _ = xdrt.close(owner) }
  delegate.drive(owner, name, delegate.Options(stop_on_idle: stop_on_idle, store_path: null))
}

## Cancel one xd task (a lease record or a `<lease>/<worker>` worker) and drive its subtree to done.
## Cancelling a lease stops every worker below it by identity; a cancelled worker releases its lease
## when still held at its own holder and epoch.
export proc cancel(store: Path, target: Str, reason: Str) -> Result[CancelReport, Error] {
  let owner = open_store(store)?
  defer { let _ = xdrt.close(owner) }
  cancel_target(owner, target, reason)
}

## Cancel a child's xd.worker through the store: mark the record cancelled, stop the worker by
## identity, reconcile the child record from the ended worker and release the lease when the worker
## ended at its epoch. Fails when the child has no xd worker.
export proc cancel_child(home: Path, child_id: Str, reason: Str, store: Path? = null) -> Result[CancelReport, Error] {
  let record = load_child(home, child_id)?
  guard let worktree = record.worktree else { fail "child has no admitted worktree" }
  let lease = delegate.lease_name(worktree)
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  guard let worker = record.worker else { fail "child has no xd worker to cancel" }
  let row = xdrt.inspect(owner.db, worker)?
  guard let found = row else { fail f"xd worker {worker} is missing" }
  let _ = found
  let _ = child.mark_cancel(home, child_id)?
  let report = cancel_target(owner, worker, reason)?
  let _ = child.worker_ended(home, child_id, report.note)?
  let _ = lease
  Ok(report)
}

## Read the lease and worker state of one child from the xd store: drive the worker record one poll
## observation (a finished worker releases its lease when still held at its holder and epoch),
## reconcile an active child record from the ended WorkerState, and return the combined view.
export proc status(home: Path, child_id: Str, store: Path? = null) -> Result[Snapshot, Error] {
  let record = load_child(home, child_id)?
  guard let worktree = record.worktree else { fail "child has no admitted worktree" }
  let lease = delegate.lease_name(worktree)
  let path = store_of(store)?
  let owner = open_store(path)?
  defer { let _ = xdrt.close(owner) }
  let lease_before = await_row(owner, lease)?
  fail f"xd lease {lease} has ended ({verdict_name(lease_before.verdict)})" if lease_before.phase == .Done
  var view: WorkerView? = null
  var log = ""
  if let worker = record.worker {
    let worker_row = xdrt.inspect(owner.db, worker)?
    if let found = worker_row {
      if let Ok(input) = json.decode(found.input)?.require(delegate.WorkerInput) { log = input.log }
      if found.phase != .Done { observe_worker(owner, worker)? }
      let _ = drive_once(owner, worker)?
      view = worker_view(await_row(owner, worker)?)?
    }
  }
  var phase = ""
  var pid: Int? = null
  var start: Int? = null
  var exit_code: Int? = null
  var log_bytes = 0
  var rss_bytes: Int? = null
  var alive = false
  var note: Str? = null
  if let seen = view {
    phase = seen.phase
    pid = seen.pid
    start = seen.start
    exit_code = seen.exit_code
    log_bytes = seen.log_bytes
    rss_bytes = seen.rss_bytes
    alive = seen.alive
    note = seen.note
    if !seen.alive {
      var failure_note: Str? = null
      if seen.phase == "failed" { failure_note = seen.note }
      let _ = child.worker_ended(home, child_id, failure_note)?
    }
  }
  let lease_after = await_row(owner, lease)?
  fail f"xd lease {lease} has ended ({verdict_name(lease_after.verdict)})" if lease_after.phase == .Done
  let current = lease_state_of_row(lease_after)?
  let record_after = load_child(home, child_id)?
  Ok(Snapshot(lease: lease, state: current.state, epoch: current.epoch, holder: current.holder, refused: current.refused,
    target: current.target, base: current.base, branch: current.branch, worker: record_after.worker, phase: phase, pid: pid,
    start: start, exit_code: exit_code, log: log, log_bytes: log_bytes, rss_bytes: rss_bytes, alive: alive, note: note,
    child_state: record_after.state, child_error: record_after.error))
}
