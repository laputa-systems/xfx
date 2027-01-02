##! Detached child runner launch, process identity, identity-checked stop and the opt-in XD
##! delegation seam.
##!
##! A child run is identified by its PID and the kernel process start time recorded at
##! launch, so a reused PID is never signalled or mistaken for the live runner. Process
##! queries that fail are treated as unknown: the runner counts as live and is never
##! signalled. With `XFX_XD_STORE` set, scoped children are admitted and launched through the
##! XD adapter (`integrations/xd/src/xd_delegate_cmd.xsh`, one short owner process per call)
##! instead of the native launcher; without it the native path is unchanged.

use applet
use fs
use json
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

## The absolute command line of one detached child runner, valid outside the caller's working directory.
export proc runner_argv(home: Path, child_id: Str) -> Result[List[Str], Error] {
  let exe = applet.current_exe()?
  let xsh = exe.parent() / "xsh"
  let entry = entry_script()?
  Ok([f"{xsh}", f"{entry}", "--", f"{home}", child_id])
}

## Start one detached child runner in its own session and return its recorded identity.
## Returns null identity when the process started but the host table did not name it yet.
export proc launch_child(home: Path, child_id: Str, workspace: Str) -> Result[ChildRun?, Error] {
  let argv = runner_argv(home, child_id)?
  let log = home / f"sessions/v2/{child_id}/runner.log"
  log.parent().mkdir()
  var cwd = fs.cwd()?
  if !workspace.is_empty() and (fp"{workspace}".is_dir() ?? { |_| false }) { cwd = fp"{workspace}" }
  let plan = process.command_argv(argv[0], argv, cwd:,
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

## Whether the XD delegation integration is opted in through `XFX_XD_STORE`.
export proc xd_enabled() -> Bool {
  let value = e"XFX_XD_STORE" ?? ""
  !value.trim().is_empty()
}

## The configured xd store file.
export proc xd_store() -> Result[Path, Error] {
  let value = (e"XFX_XD_STORE" ?? "").trim()
  fail "XFX_XD_STORE is not set" if value.is_empty()
  Ok(fp"{value}")
}

# The install root (a checkout or an extracted release archive) from this module's path.
proc install_root() -> Result[Path, Error> {
  guard let module_file = module.path() else { fail "xd delegation entry cannot be located" }
  Ok(module_file.parent().parent().parent())
}

# Locate the adapter entry beside the install root; both a checkout and an extracted archive ship it
# at `integrations/xd/src/xd_delegate_cmd.xsh`.
proc xd_entry(root: Path) -> Result[Path, Error> {
  let entry = root / "integrations/xd/src/xd_delegate_cmd.xsh"
  fail "xd delegation is unavailable: integrations/xd/src/xd_delegate_cmd.xsh is not present in this build" unless entry.exists() ?? { |_| false }
  Ok(entry)
}

# Resolve the adapter's modules from the install alone when the root is an extracted archive: the
# archive bundles `src/`, `modules/` (XMCP) and `xd/` (pinned XD module), so an inherited checkout
# module path must never shadow the packaged closure. A checkout keeps the inherited environment.
proc adapter_is_packaged(root: Path) -> Result[Bool, Error> {
  (root / "xd/xd/delegate.xsh").exists() ?? { |cause| return Err(error.failure(f"cannot inspect the xd module in {root} ({cause.message})")) }
}

## Run one adapter command in a short owner process and return its JSON result line.
export proc xd_call(op: Str, words: List[Str]) -> Result[Str, Error> {
  let store = xd_store()?
  let root = install_root()?
  let entry = xd_entry(root)?
  let exe = applet.current_exe()?
  let xsh = exe.parent() / "xsh"
  let argv = [f"{xsh}", f"{entry}", "--", op, f"{store}", @words]
  let plan = if adapter_is_packaged(root)? {
    let module_path = f"{root}/src:{root}/modules:{root}/xd"
    process.command_argv(f"{xsh}", argv, stdin: p"/dev/null", env: {XSH_MODULE_PATH: module_path}, timeout: 120s)?
  } else {
    process.command_argv(f"{xsh}", argv, stdin: p"/dev/null", timeout: 120s)?
  }
  let captured = process.capture(plan, max_output: 1048576) ?? { |cause| return Err(error.failure(f"xd delegation {op} could not run ({cause.message})")) }
  let out = captured.stdout.decode_lossy().trim()
  let err = captured.stderr.decode_lossy().trim()
  if !captured.status.ok {
    let detail = if !err.is_empty() { err } else if !out.is_empty() { out } else { f"exit {captured.status.exit_code() ?? 1}" }
    fail f"xd delegation {op} failed: {detail}"
  }
  fail f"xd delegation {op} returned no result" if out.is_empty()
  Ok(out)
}

## Claim the xd.lease record of a scoped child (the adapter creates the record or claims the next epoch).
export proc xd_admit(home: Path, child_id: Str) -> Result[Unit, Error] {
  let _ = xd_call("admit", [f"{home}", child_id])?
  Ok(())
}

## Launch the child attempt through an xd.worker record and return the recorded runner identity.
export proc xd_spawn(home: Path, child_id: Str) -> Result[ChildRun?, Error] {
  let text = xd_call("spawn", [f"{home}", child_id])?
  let decoded = json.decode(text) ?? { |_| fail "xd delegation spawn returned invalid JSON" }
  guard let fields = decoded.require(Map[Any]) else { fail "xd delegation spawn returned an invalid result" }
  guard let pid = (fields.get("pid") ?? null).require(Int) else { fail "xd delegation spawn returned no pid" }
  guard let start = (fields.get("start") ?? null).require(Int) else { fail "xd delegation spawn returned no start" }
  Ok(ChildRun(pid: pid, start: f"{start}", start_ms: start))
}

## Release the xd.lease record of a child when still held by it at the recorded epoch; a no-op otherwise.
export proc xd_release(home: Path, child_id: Str) -> Result[Unit, Error] {
  let _ = xd_call("release", [f"{home}", child_id])?
  Ok(())
}

## Stop the child's xd.worker by identity and reconcile its record (cancellation through XD).
export proc xd_cancel_worker(home: Path, child_id: Str, reason: Str) -> Result[Unit, Error] {
  let _ = xd_call("cancel-worker", [f"{home}", child_id, reason])?
  Ok(())
}

## Drive the child's xd.worker record one poll observation and reconcile the child from its WorkerState.
export proc xd_status(home: Path, child_id: Str) -> Result[Map[Any], Error] {
  let text = xd_call("status", [f"{home}", child_id])?
  let decoded = json.decode(text) ?? { |_| fail "xd delegation status returned invalid JSON" }
  guard let fields = decoded.require(Map[Any]) else { fail "xd delegation status returned an invalid result" }
  Ok(fields)
}
