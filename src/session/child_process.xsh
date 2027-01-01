##! Detached child runner launch, process identity and identity-checked stop.
##!
##! A child run is identified by its PID and the kernel process start time recorded at
##! launch, so a reused PID is never signalled or mistaken for the live runner. Process
##! queries that fail are treated as unknown: the runner counts as live and is never
##! signalled. Worktree admission can replace `launch_child` and `stop_child` with the
##! xd.worker equivalents without changing the child state machine in `session.child`.

use applet
use fs
use module
use process
use time

## Recorded identity of one child runner process.
export type ChildRun = {pid: Int, start: Str, start_ms: Int}

## One process-table row narrowed to the identity fields.
export type ProcRow = {pid: Int, start: Str, start_ms: Int, status: Str}

## Point-in-time process table snapshot; unavailable means liveness is unknown.
export type Snapshot = {available: Bool, rows: List[ProcRow]}

const LOOKUP_ATTEMPTS = 20
const LOOKUP_PAUSE_MS = 20

## Read the host process table once for liveness and identity checks.
export proc snapshot() -> Snapshot {
  let listed = process.list() ?? { |_| return Snapshot(false, []) }
  let rows = collect {
    for entry in listed {
      yield ProcRow(pid: entry.pid, start: entry.start_time, start_ms: entry.start_time_ms, status: entry.status)
    }
  }
  Snapshot(available: true, rows:)
}

pure find(snap: Snapshot, pid: Int) -> ProcRow? {
  for row in snap.rows {
    return row when row.pid == pid
  }
  null
}

## Whether a recorded runner may still be alive; unknown identity or unavailable table counts as alive.
export pure alive(snap: Snapshot, run_value: ChildRun) -> Bool {
  return true unless snap.available
  return true when run_value.start_ms <= 0
  guard let row = find(snap, run_value.pid) else { return false }
  return false when row.status == "Z"
  row.start_ms == run_value.start_ms
}

## Whether the recorded runner is positively the same live process, so a signal is safe.
export pure identity_matches(snap: Snapshot, run_value: ChildRun) -> Bool {
  return false unless snap.available
  return false when run_value.start_ms <= 0
  guard let row = find(snap, run_value.pid) else { return false }
  row.status != "Z" and row.start_ms == run_value.start_ms
}

## The recorded identity of the calling process, or null when the host table cannot name it.
export proc self_run() -> Result[ChildRun?, Error] {
  let pid = process.current_pid()?
  let snap = snapshot()
  guard let row = find(snap, pid) else { return Ok(null) }
  Ok(ChildRun(pid:, start: row.start, start_ms: row.start_ms))
}

## The recorded identity of one process, or null when it is not in the host table.
export proc run_of(pid: Int) -> Result[ChildRun?, Error] {
  let snap = snapshot()
  guard let row = find(snap, pid) else { return Ok(null) }
  Ok(ChildRun(pid:, start: row.start, start_ms: row.start_ms))
}

# Locate the runner entry beside the source tree, independent of the entry script path.
proc entry_script() -> Result[Path, Error] {
  guard let module_file = module.path() else { fail "runner entry cannot be located" }
  let entry = module_file.parent().parent() / "entry_subagent.xsh"
  fail "runner entry is missing" unless entry.exists() ?? { |_| false }
  Ok(entry)
}

## Start one detached child runner in its own session and return its recorded identity.
## Returns null identity when the process started but the host table did not name it yet.
export proc launch_child(home: Path, child_id: Str, workspace: Str) -> Result[ChildRun?, Error] {
  let exe = applet.current_exe()?
  let xsh = exe.parent() / "xsh"
  let entry = entry_script()?
  let log = home / f"sessions/v2/{child_id}/runner.log"
  log.parent().mkdir()
  var cwd = fs.cwd()?
  if !workspace.is_empty() and (fp"{workspace}".is_dir() ?? { |_| false }) { cwd = fp"{workspace}" }
  let plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{entry}", "--", f"{home}", child_id], cwd:,
    stdin: p"/dev/null", stdout: log, stderr: log, stdout_append: true, stderr_append: true, new_session: true)
  let spawned = process.spawn(plan)?
  var tries = 0
  loop {
    let snap = snapshot()
    if let row = find(snap, spawned.pid) {
      return Ok(ChildRun(pid: spawned.pid, start: row.start, start_ms: row.start_ms))
    }
    tries += 1
    break when tries >= LOOKUP_ATTEMPTS
    time.sleep(time.millis(LOOKUP_PAUSE_MS))
  }
  Ok(null)
}

## Signal the recorded process group only when its identity still matches; false when refused.
export proc stop_child(run_value: ChildRun, signal: Str) -> Bool {
  let snap = snapshot()
  return false unless identity_matches(snap, run_value)
  match process.kill_group(run_value.pid, signal) {
    Ok(_) => true
    Err(_) => process.kill(run_value.pid, signal) is Ok(_)
  }
}
