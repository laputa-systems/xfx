##! XD-backed delegation adapter evidence: xd.lease claims, xd.worker supervision, release,
##! refusal, cancellation, takeover and crash recovery over real XFX child runners.
##!
##! Run with the xd-pinned XSH (xsh, not xsht) and the xd checkout on the module path:
##!   XSH_MODULE_PATH="$MOD:$PWD/src:$PWD/integrations/xd/src:$XD" XSH_PREPARED_CACHE=off \
##!     xsh integrations/xd/tests/delegate.xsh
##! Prints one `XD <scenario> ok` line per scenario and exits non-zero on failure.

use bytes
use composition.child as child_actions
use composition.subagent as child_tool
use config.identity
use fs
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use session.admission
use session.child
use session.store
use time
use xd.delegate
use xd.model
use xd.runtime as xdrt
use xd_delegate

const SCENARIOS = [
  "claim",
  "worker_turn",
  "release_late",
  "scope_refusal",
  "second_child_refused",
  "cancel_xd",
  "cancel_action",
  "takeover",
  "crash_recovery",
]

const PARENT_ONE = "11111111111111111111111111111111"
const PARENT_TWO = "22222222222222222222222222222222"

type Side = {job: Str, bodies: List[Str]}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc text_sse(text: Str, model: Str) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: 9, completion_tokens: 3, total_tokens: 12}},
  ])
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc next_conn(listener: TcpListener, deadline: Int) -> Result[TcpConnection, Error] {
  loop {
    let now = time.monotonic() ?? 0
    fail "provider timed out" if now >= deadline
    match listener.accept(timeout: 100ms) {
      Ok(conn) => return Ok(conn)
      Err(problem) => {
        continue when problem is Timeout
        return Err(problem)
      }
    }
  }
}

proc parsed(body: Str) -> Result[Map[Any], Error] {
  json.decode(body)?.require()?
}

proc model_of(body: Str) -> Result[Str, Error] {
  parsed(body)?.get("model")?.require()?
}

proc messages(body: Str) -> Result[List[Any], Error] {
  parsed(body)?.get("messages")?.require()?
}

proc texts(body: Str) -> Result[List[Str], Error] {
  let rows = messages(body)?
  collect {
    for row in rows {
      let fields = row.require(Map[Any])?
      if let Ok(value) = (fields.get("content") ?? null).require(Str) { yield value }
    }
  }
}

proc last_text(body: Str) -> Result[Str, Error] {
  let rows = texts(body)?
  fail "the provider request has no text message" if rows.is_empty()
  Ok(rows[-1])
}

proc system_text(body: Str) -> Result[Str, Error] {
  let rows = messages(body)?
  let head = rows[0].require(Map[Any])?
  assert head.get("role")? == "system", "expected a system message"
  head.get("content")?.require(Str)?
}

proc git_run(dir: Path, args: List[Str]) -> Result[Str, Error] {
  let plan = process.command_argv("/usr/bin/git", ["git", "-C", f"{dir}", "-c", "user.email=test@example.invalid", "-c", "user.name=Test", @args], stdin: p"/dev/null")
  let captured = process.capture(plan, max_output: 1048576)?
  let out = captured.stdout.decode_lossy().trim()
  if !captured.status.exited() or (captured.status.exit_code() ?? 1) != 0 {
    let label = args.join(" ")
    let detail = captured.stderr.decode_lossy()
    fail f"git {label} failed: {detail}"
  }
  Ok(out)
}

proc make_repo(dir: Path) -> Result[Str, Error] {
  dir.mkdir()
  let _ = git_run(dir, ["init", "-q", "-b", "main"])?
  (dir / "README.md").write("readme\n")
  (dir / "src").mkdir()
  (dir / "src" / "app.txt").write("app\n")
  let _ = git_run(dir, ["add", "."])?
  let _ = git_run(dir, ["commit", "-q", "-m", "init"])?
  git_run(dir, ["rev-parse", "HEAD"])
}

proc parent_cmd(fx: Path, workspace: Str, port: Int, session: Str) -> Result[identity.Ask, Error] {
  let policy: Map[Any] = {"*": "deny", read: "allow", edit: "allow", shell: "allow", subagent: "allow"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  Ok(identity.Ask(
    home: fx, provider: "omlx", route: identity.route_of_name("local")?, url: f"http://127.0.0.1:{port}/v1",
    model: "local-model", effort: identity.effort_of("low")?, prompt: "", mode: .Json, resume: session, save: true,
    steps: 20, timeout: 60s, timeout_ms: 60000, rules:, policy:, permission_mode: pmode.Ask, workspace:,
    mcp_limit: 0, system: "parent system", tools: ["read_file", "write_file", "edit_file", "shell", "subagent"], auth_path: null,
    subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 8, timeout_ms: 30000),
  ))
}

proc parse_call(args: Map[Any]) -> Result[child_tool.Call, Error] {
  match child_tool.parse(args) {
    Ok(found) => Ok(found)
    Err(outcome) => Err(error.failure(f"subagent call rejected: {outcome.text}"))
  }
}

proc start_action(fx: Path, workspace: Str, port: Int, parent_id: Str, prompt: Str, attempt_limit: Int) -> Result[Map[Any], Error] {
  let cmd = parent_cmd(fx, workspace, port, parent_id)?
  let admission_value: Map[Any] = {writable_paths: ["src/"], attempt_limit: attempt_limit, acceptance_proof: "src/app.txt updated", stop_on: "scope violation"}
  let call = parse_call({action: "start", prompt: prompt, admission: admission_value})?
  let outcome = child_actions.perform(cmd, parent_id, workspace, call)?
  assert outcome.success, f"subagent start failed: {outcome.text}"
  json.decode(outcome.text)?.require(Map[Any])?
}

proc resume_action(fx: Path, workspace: Str, port: Int, parent_id: Str, session: Str, prompt: Str) -> Result[Map[Any], Error] {
  let cmd = parent_cmd(fx, workspace, port, parent_id)?
  let call = parse_call({action: "start", session: session, prompt: prompt})?
  let outcome = child_actions.perform(cmd, parent_id, workspace, call)?
  assert outcome.success, f"subagent resume failed: {outcome.text}"
  json.decode(outcome.text)?.require(Map[Any])?
}

proc cancel_action(fx: Path, workspace: Str, port: Int, parent_id: Str, session: Str) -> Result[Map[Any], Error] {
  let cmd = parent_cmd(fx, workspace, port, parent_id)?
  let call = parse_call({action: "cancel", session: session})?
  let outcome = child_actions.perform(cmd, parent_id, workspace, call)?
  assert outcome.success, f"subagent cancel failed: {outcome.text}"
  json.decode(outcome.text)?.require(Map[Any])?
}

proc status_action(fx: Path, workspace: Str, port: Int, parent_id: Str, session: Str) -> Result[Map[Any], Error] {
  let cmd = parent_cmd(fx, workspace, port, parent_id)?
  let call = parse_call({action: "status", session: session})?
  let outcome = child_actions.perform(cmd, parent_id, workspace, call)?
  assert outcome.success, f"subagent status failed: {outcome.text}"
  json.decode(outcome.text)?.require(Map[Any])?
}

proc opt_in_start(fx: Path, workspace: Str, port: Int, parent_id: Str, store: Path, prompt: Str, attempt_limit: Int) -> Result[Map[Any], Error] {
  env ({XFX_XD_STORE: f"{store}"}) { start_action(fx, workspace, port, parent_id, prompt, attempt_limit) } ?? { |cause| return Err(cause) }
}

proc opt_in_resume(fx: Path, workspace: Str, port: Int, parent_id: Str, store: Path, session: Str, prompt: Str) -> Result[Map[Any], Error] {
  env ({XFX_XD_STORE: f"{store}"}) { resume_action(fx, workspace, port, parent_id, session, prompt) } ?? { |cause| return Err(cause) }
}

proc opt_in_cancel(fx: Path, workspace: Str, port: Int, parent_id: Str, store: Path, session: Str) -> Result[Map[Any], Error] {
  env ({XFX_XD_STORE: f"{store}"}) { cancel_action(fx, workspace, port, parent_id, session) } ?? { |cause| return Err(cause) }
}

proc opt_in_status(fx: Path, workspace: Str, port: Int, parent_id: Str, store: Path, session: Str) -> Result[Map[Any], Error] {
  env ({XFX_XD_STORE: f"{store}"}) { status_action(fx, workspace, port, parent_id, session) } ?? { |cause| return Err(cause) }
}

proc queued_scoped(fx: Path, repo: Path, child_id: Str, parent: Str, input: Map[Any]) -> Result[admission.Plan, Error] {
  let parsed_input = admission.parse_input(input)?
  let planned = admission.plan(f"{repo}", child_id, parsed_input)?
  let _ = store.begin(fx, planned.worktree, child_id, "omlx", "child-model", false)?
  let spec = child.ChildAdmission(worktree: planned.worktree, branch: planned.branch, base_revision: planned.base_revision,
    writable_paths: planned.writable_paths, attempt_limit: planned.attempt_limit, acceptance_proof: planned.acceptance_proof,
    stop_on: planned.stop_on, lease: planned.lease)
  let _ = child.create_queued(fx, child_id, parent, f"{repo}", "task", "child-model", "high", spec)?
  Ok(planned)
}

proc read_record(fx: Path, id: Str) -> Result[child.ChildRecord, Error] {
  guard let record = child.load(fx, id)? else { fail "child record is missing" }
  Ok(record)
}

proc wait_record(fx: Path, id: Str, ms: Int) -> Result[child.ChildRecord, Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    let record = read_record(fx, id)?
    return Ok(record) if child.is_terminal(record.state)
    fail f"child did not settle (state {record.state})" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc wait_file(path: Path, ms: Int) -> Result[Unit, Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    return Ok(()) when path.exists() ?? false
    fail f"{path} did not appear" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc read_lease_state(store: Path, name: Str) -> Result[delegate.LeaseState, Error] {
  let owner = xdrt.open(store, delegate.kinds())?
  defer { let _ = xdrt.close(owner) }
  let row = xdrt.inspect(owner.db, name)?
  guard let found = row else { fail f"xd record {name} is missing" }
  guard let text = found.checkpoint else { fail f"xd record {name} has no checkpoint" }
  Ok(json.decode(text)?.require(delegate.LeaseState)?)
}

proc read_worker_row(store: Path, name: Str) -> Result[xdrt.Row, Error] {
  let owner = xdrt.open(store, delegate.kinds())?
  defer { let _ = xdrt.close(owner) }
  let row = xdrt.inspect(owner.db, name)?
  guard let found = row else { fail f"xd record {name} is missing" }
  Ok(found)
}

proc worker_input(row: xdrt.Row) -> Result[delegate.WorkerInput, Error] {
  json.decode(row.input)?.require(delegate.WorkerInput)?
}

proc worker_state(row: xdrt.Row) -> Result[delegate.WorkerState, Error] {
  guard let text = row.checkpoint else { fail f"xd worker {row.id} has no checkpoint" }
  json.decode(text)?.require(delegate.WorkerState)?
}

proc worker_outcome(row: xdrt.Row) -> Result[Map[Any], Error] {
  guard let text = row.value else { fail f"xd worker {row.id} has no outcome" }
  json.decode(text)?.require(Map[Any])?
}

proc wait_worker_running(store: Path, worker_id: Str, ms: Int) -> Result[delegate.WorkerState, Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    let row = read_worker_row(store, worker_id)?
    if row.phase != .Done {
      if let text = row.checkpoint {
        let state = json.decode(text)?.require(delegate.WorkerState)?
        if state.phase == "running" or state.phase == "checking" {
          if state.pid != null and state.start != null { return Ok(state) }
        }
      }
    }
    fail f"xd worker {worker_id} did not reach running" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc runner_gone(pid: Int, start: Int) -> Result[Bool, Error] {
  for row in process.list()? {
    if row.pid == pid {
      if row.status.starts_with("Z") or row.status.starts_with("X") { return Ok(true) }
      if row.start_time_ms != start { return Ok(true) }
      return Ok(false)
    }
  }
  Ok(true)
}

proc wait_gone(pid: Int, start: Int, ms: Int) -> Result[Unit, Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    return Ok(()) when runner_gone(pid, start)?
    fail f"process {pid} is still running" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc worker_log_of(fx: Path, child_id: Str) -> Str {
  f"{fx}/sessions/v2/{child_id}/runner.log"
}

proc assert_worker_record(fx: Path, store: Path, child_id: Str, worker_id: Str, lease: Str, worktree: Str) -> Result[delegate.WorkerState, Error] {
  let row = read_worker_row(store, worker_id)?
  assert row.kind == delegate.WORKER_KIND
  let input = worker_input(row)?
  let log = worker_log_of(fx, child_id)
  assert input.lease == lease and input.holder == child_id and input.epoch == 1
  assert input.cwd == worktree, input.cwd
  assert input.log == log, input.log
  assert input.poll_ms == 1000
  assert input.argv.len() == 5
  assert input.argv[1].ends_with("/src/entry_subagent.xsh"), input.argv[1]
  assert input.argv[2] == "--" and input.argv[3] == f"{fx}" and input.argv[4] == child_id
  let state = worker_state(row)?
  assert state.phase == "running" or state.phase == "checking", state.phase
  assert state.pid != null and state.pid > 0
  assert state.start != null and state.start > 0
  assert state.log == log and state.exit == f"{log}.exit"
  assert state.poll_ms == 1000
  assert fp"{log}".exists() ?? false
  Ok(state)
}

# ---------------------------------------------------------------------------------------------------

proc scenario_claim(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let base = make_repo(repo)?
  let fx = dir / "fx"
  fx.mkdir()
  let store_path = dir / "delegate.xd"
  let child_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  let given: Map[Any] = {writable_paths: ["src/"], branch: "child/lane", acceptance_proof: "src/app.txt updated", stop_on: "scope violation"}
  let planned = queued_scoped(fx, repo, child_id, PARENT_ONE, given)?
  let _ = admission.create(planned)?
  let lease = planned.lease
  assert lease == admission.lease_name(planned.worktree)
  assert lease == delegate.lease_name(planned.worktree)
  assert lease.starts_with("w_")
  let queued = read_record(fx, child_id)?
  assert queued.lease == lease and queued.lease_epoch == null and queued.worker == null
  let state = xd_delegate.admit(fx, child_id, queued, store: store_path)?
  let root = admission.repo_root(f"{repo}")?
  assert state.v == 1 and state.state == "held" and state.epoch == 1 and state.holder == child_id
  assert state.target == root and state.base == base and state.writable == ["src/"] and state.branch == "child/lane"
  assert state.refused == null and state.claimed_at != null
  let stored = read_lease_state(store_path, lease)?
  assert stored.state == "held" and stored.epoch == 1 and stored.holder == child_id
  assert stored.target == root and stored.base == base and stored.branch == "child/lane"
  let record = read_record(fx, child_id)?
  assert record.lease_epoch == 1 and record.lease == lease
  let again = xd_delegate.admit(fx, child_id, record, store: store_path)?
  assert again.state == "held" and again.epoch == 1 and again.holder == child_id
  let owner = xdrt.open(store_path, delegate.kinds())?
  let lease_row = xdrt.inspect(owner.db, lease)?
  xdrt.close(owner)?
  guard let found = lease_row else { fail "lease record is missing" }
  assert found.kind == delegate.LEASE_KIND and found.phase != .Done
  Ok("")
}

proc scenario_worker_turn(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let base = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      let sys = system_text(body)?
      assert sys.find("[Worktree admission]") != null and sys.find("src/app.txt updated") != null, sys
      assert last_text(body)? == "do the task", last_text(body)?
      answer(conn, text_sse("child done", "child-model")?)
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "do the task", 1)?
      let child_id = started.get("session")?.require(Str)?
      assert started.get("status")? == "running" and started.get("attempts")? == 1
      let _ = wait_record(fx, child_id, 30000)?
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let driver = if result[0].job == "drive" { result[0] } else { result[1] }
  let child_id = driver.bodies[0]
  let record = read_record(fx, child_id)?
  assert record.state == child.STATE_COMPLETED, f"child ended {record.state}: {record.error ?? ""}"
  assert record.attempts == 1 and record.lease == null and record.run == null
  assert record.lease_epoch == 1
  guard let kept = record.result else { fail "missing child result" }
  assert kept.text == "child done", kept.text
  let worktree = record.worktree ?? ""
  let short = child_id[..12]
  assert worktree.ends_with(f"/.work/wt/child-{short}"), worktree
  assert (record.branch ?? "") == f"child/{short}"
  assert (record.base_revision ?? "") == base
  let lease = admission.lease_name(worktree)
  assert record.worker == f"{lease}/w-1", record.worker ?? ""
  let inspected = store.inspect(fx, child_id)?
  assert inspected.life is .Settled and inspected.turns == 1
  let handle = store.Store(home: fx, id: child_id, workspace: worktree, provider: "omlx", model: "child-model")
  let committed = store.committed(handle)?
  assert committed.history.len() == 2
  assert committed.history[0].require(Map[Any])?.get("content")? == "do the task"
  assert committed.history[1].require(Map[Any])?.get("content")? == "child done"
  assert committed.inputs == 9 and committed.outputs == 3
  # The xd store still holds the lease at epoch 1 with the xd.worker record that ran the XFX runner.
  let lease_state = read_lease_state(store_path, lease)?
  assert lease_state.state == "held" and lease_state.epoch == 1 and lease_state.holder == child_id
  let worker = assert_worker_record(fx, store_path, child_id, f"{lease}/w-1", lease, worktree)?
  let log = worker_log_of(fx, child_id)
  let _ = wait_file(fp"{log}.exit", 5000)?
  assert fp"{log}.exit".read_text()?.trim() == "0", fp"{log}".read_text()?
  assert worker.pid != null
  Ok("")
}

proc scenario_release_late(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      answer(conn, text_sse("released soon", "child-model")?)
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "finish then release", 1)?
      let child_id = started.get("session")?.require(Str)?
      let _ = wait_record(fx, child_id, 30000)?
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let driver = if result[0].job == "drive" { result[0] } else { result[1] }
  let child_id = driver.bodies[0]
  let record = read_record(fx, child_id)?
  assert record.state == child.STATE_COMPLETED and record.lease == null
  let lease = admission.lease_name(record.worktree ?? "")
  assert read_lease_state(store_path, lease)?.state == "held"
  let released = xd_delegate.release(fx, child_id, store: store_path)?
  guard let freed = released else { fail "release returned no state" }
  assert freed.state == "free" and freed.epoch == 1 and freed.holder == null and freed.target == null and freed.base == null
  assert read_lease_state(store_path, lease)?.state == "free"
  # A late release at the same epoch and holder is ignored by the lease record.
  let owner = xdrt.open(store_path, delegate.kinds())?
  let delivered = delegate.send(owner.db, lease, delegate.LeaseCommand(v: 1, kind: "release", body: delegate.Release(v: 1, epoch: 1, holder: child_id)), time.now())?
  assert delivered == xdrt.Delivered
  let _ = delegate.drive(owner, lease, delegate.Options(stop_on_idle: true, store_path: null))?
  xdrt.close(owner)?
  let after_late = read_lease_state(store_path, lease)?
  assert after_late.state == "free" and after_late.epoch == 1 and after_late.holder == null
  let again = xd_delegate.release(fx, child_id, store: store_path)?
  guard let unchanged = again else { fail "second release returned no state" }
  assert unchanged.state == "free" and unchanged.epoch == 1
  let report = xd_delegate.drive(store_path, lease)?
  assert report.kind == delegate.LEASE_KIND
  Ok("")
}

proc scenario_scope_refusal(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  fx.mkdir()
  let store_path = dir / "delegate.xd"
  let child_id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  let given: Map[Any] = {writable_paths: ["src/"]}
  let planned = queued_scoped(fx, repo, child_id, PARENT_ONE, given)?
  let record = read_record(fx, child_id)?
  let refused = xd_delegate.admit(fx, child_id, record, store: store_path, scope_ok: false, reason: "writable paths escape the worktree")
  match refused {
    Ok(state) => {
      let _ = state
      fail "a refused scope was admitted"
    }
    Err(cause) => { assert cause.message.find("writable paths escape the worktree") != null, cause.message }
  }
  let stored = read_lease_state(store_path, planned.lease)?
  assert stored.state == "free" and stored.epoch == 0 and stored.holder == null
  assert stored.target == null and stored.base == null and stored.branch == null
  assert stored.refused == "writable paths escape the worktree"
  let after = read_record(fx, child_id)?
  assert after.lease_epoch == null and after.worker == null
  let owner = xdrt.open(store_path, delegate.kinds())?
  let worker_row = xdrt.inspect(owner.db, f"{planned.lease}/w-1")?
  xdrt.close(owner)?
  assert worker_row == null, "a refused scope created a worker"
  let spawn_failed = xd_delegate.spawn_child(fx, child_id, store: store_path)
  match spawn_failed {
    Ok(_) => fail "a free refused lease spawned a worker"
    Err(_) => ()
  }
  # The same record can still be claimed once the scope is valid: no lane was created by the refusal.
  let claimed = xd_delegate.admit(fx, child_id, after, store: store_path)?
  assert claimed.state == "held" and claimed.epoch == 1 and claimed.holder == child_id and claimed.refused == null
  assert read_record(fx, child_id)?.lease_epoch == 1
  Ok("")
}

proc scenario_second_child_refused(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  fx.mkdir()
  let store_path = dir / "delegate.xd"
  let child_a = "cccccccccccccccccccccccccccccccc"
  let child_b = "dddddddddddddddddddddddddddddddd"
  let given: Map[Any] = {writable_paths: ["src/"], worktree: f"{repo}/.work/wt/shared"}
  let planned = queued_scoped(fx, repo, child_a, PARENT_ONE, given)?
  let _ = admission.create(planned)?
  let record_a = read_record(fx, child_a)?
  let held = xd_delegate.admit(fx, child_a, record_a, store: store_path)?
  assert held.state == "held" and held.epoch == 1 and held.holder == child_a
  # A second child record on the same worktree: its own record, the same worktree and lease name.
  let spec_b = child.ChildAdmission(worktree: planned.worktree, branch: planned.branch, base_revision: planned.base_revision,
    writable_paths: planned.writable_paths, attempt_limit: planned.attempt_limit, acceptance_proof: planned.acceptance_proof,
    stop_on: planned.stop_on, lease: planned.lease)
  let _ = store.begin(fx, planned.worktree, child_b, "omlx", "child-model", false)?
  let record_b = child.create_queued(fx, child_b, PARENT_ONE, f"{repo}", "second", "child-model", "high", spec_b)?
  let refused = xd_delegate.admit(fx, child_b, record_b, store: store_path)
  match refused {
    Ok(_) => fail "a second child was admitted while the lease was held"
    Err(cause) => {
      assert cause.message.find("held") != null, cause.message
      assert cause.message.find(child_a) != null, cause.message
    }
  }
  let still = read_lease_state(store_path, planned.lease)?
  assert still.state == "held" and still.epoch == 1 and still.holder == child_a
  assert read_record(fx, child_b)?.lease_epoch == null
  # xd itself refuses a claim command on a held lease and names the holder.
  let owner = xdrt.open(store_path, delegate.kinds())?
  let claim = delegate.Claim(v: 1, holder: child_b, target: admission.repo_root(f"{repo}")?, base: planned.base_revision, writable: ["src/"],
    branch: planned.branch, scope_ok: true, reason: null)
  let delivered = delegate.send(owner.db, planned.lease, delegate.LeaseCommand(v: 1, kind: "claim", body: claim), time.now())?
  assert delivered == xdrt.Delivered
  let _ = delegate.drive(owner, planned.lease, delegate.Options(stop_on_idle: true, store_path: null))?
  xdrt.close(owner)?
  let after = read_lease_state(store_path, planned.lease)?
  assert after.state == "held" and after.epoch == 1 and after.holder == child_a
  assert after.refused == f"the lease is held by {child_a}", after.refused ?? ""
  Ok("")
}

proc scenario_cancel_xd(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let seen = dir / "c1_seen"
  let done = dir / "drive_done"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      let _ = seen.write_atomic("1")
      loop {
        break when done.exists() ?? false
        fail "cancel fixture timed out" if (time.monotonic() ?? 0) >= deadline
        time.sleep(25ms)
      }
      let _ = conn.close()
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "hold at the provider", 1)?
      let child_id = started.get("session")?.require(Str)?
      let _ = wait_file(seen, 20000)?
      let record = read_record(fx, child_id)?
      assert child.is_active(record.state) and record.run != null
      let lease = record.lease ?? ""
      let worker_id = record.worker ?? ""
      assert lease == admission.lease_name(record.worktree ?? "") and worker_id == f"{lease}/w-1"
      let worker = wait_worker_running(store_path, worker_id, 10000)?
      let worker_pid = worker.pid ?? 0
      let worker_start = worker.start ?? 0
      assert worker_pid > 0 and worker_start > 0
      # runtime.cancel on the xd.worker record: its stop effect signals the recorded process group by identity.
      let report = xd_delegate.cancel(store_path, worker_id, "fixture stops the worker by identity")?
      assert report.target == worker_id and report.verdict == "cancelled" and report.phase == "stopped"
      assert report.pid == worker_pid and report.start == worker_start
      assert report.stopped == true and report.reused == false, f"stop {report.stopped ?? false}/{report.gone ?? false}/{report.reused ?? false}"
      let _ = wait_gone(worker_pid, worker_start, 5000)?
      # The killed runner is reconciled as a dead runner; the journal stays readable and the lease was released.
      let dead = child.status(fx, child_id, PARENT_ONE, f"{repo}")?
      assert dead.state == child.STATE_FAILED and dead.run == null and dead.last_run != null
      let message = dead.error ?? ""
      assert message.find("runner process is gone") != null, message
      let during = store.inspect(fx, child_id)?
      assert during.life is store.Awaiting
      let released = read_lease_state(store_path, lease)?
      assert released.state == "free" and released.epoch == 1
      let _ = done.write_atomic("1")
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let driver = if result[0].job == "drive" { result[0] } else { result[1] }
  let child_id = driver.bodies[0]
  let record = read_record(fx, child_id)?
  assert record.state == child.STATE_FAILED
  Ok("")
}

proc scenario_cancel_action(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let seen = dir / "c1_seen"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      let _ = seen.write_atomic("1")
      # Hold the first request until the child is cancelled, then answer the resumed attempt.
      let conn2 = next_conn(listener, deadline)?
      let body2 = read_request(conn2)?
      assert model_of(body2)? == "child-model"
      assert last_text(body2)? == "after cancel", last_text(body2)?
      answer(conn2, text_sse("after cancel done", "child-model")?)
      let _ = conn.close()
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "cancel me", 2)?
      let child_id = started.get("session")?.require(Str)?
      let _ = wait_file(seen, 20000)?
      let record = read_record(fx, child_id)?
      let lease = record.lease ?? ""
      let worker_id = record.worker ?? ""
      assert worker_id == f"{lease}/w-1"
      let worker = wait_worker_running(store_path, worker_id, 10000)?
      let worker_pid = worker.pid ?? 0
      assert worker_pid > 0
      # The subagent cancel action stops the child through the xd worker (session.child.cancel xd branch).
      let cancelled = opt_in_cancel(fx, f"{repo}", listener.port, PARENT_ONE, store_path, child_id)?
      assert cancelled.get("status")? == "cancelled" and cancelled.get("cancelled")? == true, json.encode(cancelled)?
      assert cancelled.get("run")? == null and cancelled.get("lease")? == null
      let after = read_record(fx, child_id)?
      assert after.state == child.STATE_CANCELLED and after.cancel_requested and after.run == null and after.lease == null
      # One xd poll observation settles the worker record (stopped by the stop effect, or exited on a graceful cancel).
      let snapshot = xd_delegate.status(fx, child_id, store: store_path)?
      assert snapshot.alive == false and snapshot.pid == worker_pid
      let worker_row = read_worker_row(store_path, worker_id)?
      assert worker_row.phase == model.Done
      let outcome = worker_outcome(worker_row)?
      assert outcome.get("phase")? == "stopped" or outcome.get("phase")? == "exited", json.encode(outcome)?
      assert outcome.get("pid")? == worker_pid
      if worker_row.verdict == model.Cancelled {
        assert outcome.get("stopped")? == true or outcome.get("gone")? == true, json.encode(outcome)?
      } else {
        assert worker_row.verdict == model.Completed and outcome.get("phase")? == "exited", json.encode(outcome)?
      }
      let lease_after = read_lease_state(store_path, lease)?
      assert lease_after.state == "free" and lease_after.epoch == 1
      let inspected = store.inspect(fx, child_id)?
      let consistent = inspected.life is store.Settled or inspected.life is store.Awaiting or inspected.life is store.Empty
      assert consistent, "child journal is not readable after cancellation"
      # Resume through XD after the release: a new claim at epoch 2 and a fresh worker complete the turn.
      let resumed = opt_in_resume(fx, f"{repo}", listener.port, PARENT_ONE, store_path, child_id, "after cancel")?
      assert resumed.get("status")? == "running" and resumed.get("attempts")? == 2, json.encode(resumed)?
      let final = wait_record(fx, child_id, 30000)?
      assert final.state == child.STATE_COMPLETED, f"resumed child ended {final.state}: {final.error ?? ""}"
      guard let kept = final.result else { fail "missing resumed result" }
      assert kept.text == "after cancel done", kept.text
      assert final.attempts == 2 and final.lease == null and final.lease_epoch == 2
      guard let worktree = final.worktree else { fail "missing worktree" }
      assert final.worker == f"{lease}/w-2"
      let claimed = read_lease_state(store_path, lease)?
      assert claimed.state == "held" and claimed.epoch == 2 and claimed.holder == child_id
      let handle = store.Store(home: fx, id: child_id, workspace: worktree, provider: "omlx", model: "child-model")
      let committed = store.committed(handle)?
      assert committed.history.len() == 2
      assert committed.history[0].require(Map[Any])?.get("content")? == "after cancel"
      assert committed.history[1].require(Map[Any])?.get("content")? == "after cancel done"
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let _ = result
  Ok("")
}

proc scenario_takeover(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let base = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let seen = dir / "c1_seen"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      let _ = seen.write_atomic("1")
      let conn2 = next_conn(listener, deadline)?
      let body2 = read_request(conn2)?
      assert model_of(body2)? == "child-model"
      assert last_text(body2)? == "continue after takeover", last_text(body2)?
      answer(conn2, text_sse("taken over done", "child-model")?)
      let _ = conn.close()
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "take me over", 2)?
      let child_id = started.get("session")?.require(Str)?
      let _ = wait_file(seen, 20000)?
      let before = read_record(fx, child_id)?
      let lease = before.lease ?? ""
      let old_worker = before.worker ?? ""
      assert old_worker == f"{lease}/w-1"
      assert read_lease_state(store_path, lease)?.state == "held"
      let old_state = wait_worker_running(store_path, old_worker, 10000)?
      let old_pid = old_state.pid ?? 0
      assert old_pid > 0
      # Takeover by the new parent session: the old worker is stopped by identity, the lease advances to epoch 2.
      let taken = xd_delegate.takeover(fx, child_id, PARENT_TWO, store: store_path)?
      assert taken.state == "held" and taken.epoch == 2 and taken.holder == PARENT_TWO
      assert taken.target == admission.repo_root(f"{repo}")? and taken.base == base and taken.branch == before.branch
      let old_row = read_worker_row(store_path, old_worker)?
      assert old_row.phase == model.Done and old_row.verdict == model.Cancelled
      let outcome = worker_outcome(old_row)?
      assert outcome.get("phase")? == "stopped" or outcome.get("phase")? == "exited", json.encode(outcome)?
      assert outcome.get("pid")? == old_pid and outcome.get("gone")? == true
      let stopped = read_record(fx, child_id)?
      assert stopped.state == child.STATE_FAILED and stopped.run == null and stopped.lease == null
      let message = stopped.error ?? ""
      assert message.find("runner process is gone") != null, message
      assert stopped.lease_epoch == 2 and stopped.worker == null
      # A stale takeover for the old epoch is refused and changes nothing.
      let stale = xd_delegate.takeover(fx, child_id, "late-holder", store: store_path, expected: 1)
      match stale {
        Ok(state) => {
          let _ = state
          fail "a stale takeover was honoured"
        }
        Err(cause) => { assert cause.message.find("stale") != null, cause.message }
      }
      let still = read_lease_state(store_path, lease)?
      assert still.state == "held" and still.epoch == 2 and still.holder == PARENT_TWO
      # The new parent resumes the child: the new worker is admitted at epoch 2 under the new holder.
      let resumed = opt_in_resume(fx, f"{repo}", listener.port, PARENT_TWO, store_path, child_id, "continue after takeover")?
      assert resumed.get("status")? == "running" and resumed.get("attempts")? == 2, json.encode(resumed)?
      let final = wait_record(fx, child_id, 30000)?
      assert final.state == child.STATE_COMPLETED, f"resumed child ended {final.state}: {final.error ?? ""}"
      guard let kept = final.result else { fail "missing resumed result" }
      assert kept.text == "taken over done", kept.text
      assert final.parent == PARENT_ONE and final.owner == PARENT_TWO
      assert final.owner_history.len() == 1 and final.owner_history[0].session == PARENT_ONE
      assert final.attempts == 2 and final.lease == null and final.lease_epoch == 2
      assert final.worker == f"{lease}/w-2"
      let new_row = read_worker_row(store_path, f"{lease}/w-2")?
      let new_input = worker_input(new_row)?
      assert new_input.holder == PARENT_TWO and new_input.epoch == 2
      let held = read_lease_state(store_path, lease)?
      assert held.state == "held" and held.epoch == 2 and held.holder == PARENT_TWO
      # The adapter's status drives the worker record, observes the finished worker and releases the lease.
      let snapshot = xd_delegate.status(fx, child_id, store: store_path)?
      assert snapshot.state == "free" and snapshot.epoch == 2 and snapshot.holder == null
      assert snapshot.worker == f"{lease}/w-2" and snapshot.alive == false and snapshot.phase == "exited"
      assert snapshot.child_state == child.STATE_COMPLETED and snapshot.child_error == null
      let status_map = opt_in_status(fx, f"{repo}", listener.port, PARENT_TWO, store_path, child_id)?
      assert status_map.get("status")? == "completed" and status_map.get("worker")? == f"{lease}/w-2", json.encode(status_map)?
      let handle = store.Store(home: fx, id: child_id, workspace: final.worktree ?? "", provider: "omlx", model: "child-model")
      let committed = store.committed(handle)?
      assert committed.history.len() == 2
      assert committed.history[0].require(Map[Any])?.get("content")? == "continue after takeover"
      assert committed.history[1].require(Map[Any])?.get("content")? == "taken over done"
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let _ = result
  Ok("")
}

proc scenario_crash_recovery(dir: Path) -> Result[Str, Error] {
  let repo = dir / "work"
  let _ = make_repo(repo)?
  let fx = dir / "fx"
  let store_path = dir / "delegate.xd"
  let seen = dir / "c1_seen"
  let listener = net.listen("127.0.0.1", 0)?
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let deadline = (time.monotonic() ?? 0) + 40000000000
      let conn = next_conn(listener, deadline)?
      let body = read_request(conn)?
      assert model_of(body)? == "child-model"
      assert last_text(body)? == "kill me", last_text(body)?
      let _ = seen.write_atomic("1")
      let conn2 = next_conn(listener, deadline)?
      let body2 = read_request(conn2)?
      assert model_of(body2)? == "child-model"
      assert last_text(body2)? == "try again", last_text(body2)?
      answer(conn2, text_sse("recovered", "child-model")?)
      let _ = conn.close()
      {job: "listen", bodies: [f"{body.byte_len()}"]}
    } else {
      let started = opt_in_start(fx, f"{repo}", listener.port, PARENT_ONE, store_path, "kill me", 2)?
      let child_id = started.get("session")?.require(Str)?
      let _ = wait_file(seen, 20000)?
      let record = read_record(fx, child_id)?
      let lease = record.lease ?? ""
      let worker_id = record.worker ?? ""
      assert worker_id == f"{lease}/w-1"
      let worker = wait_worker_running(store_path, worker_id, 10000)?
      let worker_pid = worker.pid ?? 0
      let worker_start = worker.start ?? 0
      assert worker_pid > 0 and worker_start > 0
      # Kill the worker process group: the xd store observes it gone on the next poll.
      let _ = process.kill_group(worker_pid, "KILL")
      let _ = wait_gone(worker_pid, worker_start, 5000)?
      let snapshot = xd_delegate.status(fx, child_id, store: store_path)?
      assert snapshot.alive == false and snapshot.phase == "exited"
      assert snapshot.pid == worker_pid and snapshot.start == worker_start and snapshot.exit_code == null
      assert snapshot.state == "free" and snapshot.epoch == 1 and snapshot.holder == null
      assert snapshot.child_state == child.STATE_FAILED
      let message = snapshot.child_error ?? ""
      assert message.find("runner process is gone") != null, message
      let reconciled = read_record(fx, child_id)?
      assert reconciled.state == child.STATE_FAILED and reconciled.run == null and reconciled.last_run != null and reconciled.lease == null
      assert reconciled.lease_epoch == 1 and reconciled.worker == worker_id
      let worker_row = read_worker_row(store_path, worker_id)?
      assert worker_row.phase == model.Done and worker_row.verdict == model.Completed
      let outcome = worker_outcome(worker_row)?
      assert outcome.get("phase")? == "exited" and outcome.get("pid")? == worker_pid and outcome.get("exit")? == null, json.encode(outcome)?
      let during = store.inspect(fx, child_id)?
      assert during.life is store.Awaiting
      # A new parent session resumes the child: a new xd claim (epoch 2) and a fresh worker complete the turn.
      let resumed = opt_in_resume(fx, f"{repo}", listener.port, PARENT_TWO, store_path, child_id, "try again")?
      assert resumed.get("status")? == "running" and resumed.get("attempts")? == 2, json.encode(resumed)?
      let final = wait_record(fx, child_id, 30000)?
      assert final.state == child.STATE_COMPLETED, f"resumed child ended {final.state}: {final.error ?? ""}"
      guard let kept = final.result else { fail "missing resumed result" }
      assert kept.text == "recovered", kept.text
      assert final.owner == PARENT_TWO and final.attempts == 2
      assert final.lease == null and final.lease_epoch == 2 and final.worker == f"{lease}/w-2"
      let claimed = read_lease_state(store_path, lease)?
      assert claimed.state == "held" and claimed.epoch == 2 and claimed.holder == child_id
      let journal = store.journal_texts(fx, child_id)?.join("") ?? ""
      assert "\"kind\":\"turn_interrupted\"" in journal
      let handle = store.Store(home: fx, id: child_id, workspace: final.worktree ?? "", provider: "omlx", model: "child-model")
      let committed = store.committed(handle)?
      assert committed.history.len() == 2
      assert committed.history[0].require(Map[Any])?.get("content")? == "try again"
      assert committed.history[1].require(Map[Any])?.get("content")? == "recovered"
      {job: "drive", bodies: [child_id]}
    }
  } |> collect()
  let _ = result
  Ok("")
}

proc run_scenario(name: Str, dir: Path) -> Result[Str, Error] {
  dir.mkdir()
  if name == "claim" { return scenario_claim(dir) }
  if name == "worker_turn" { return scenario_worker_turn(dir) }
  if name == "release_late" { return scenario_release_late(dir) }
  if name == "scope_refusal" { return scenario_scope_refusal(dir) }
  if name == "second_child_refused" { return scenario_second_child_refused(dir) }
  if name == "cancel_xd" { return scenario_cancel_xd(dir) }
  if name == "cancel_action" { return scenario_cancel_action(dir) }
  if name == "takeover" { return scenario_takeover(dir) }
  if name == "crash_recovery" { return scenario_crash_recovery(dir) }
  fail f"unknown scenario {name}"
}

proc main() -> Result[Unit, Error] {
  tempdir root {
    for name in SCENARIOS {
      let dir = root / name
      let _ = run_scenario(name, dir)?
      let line = f"XD {name} ok"
      print $line
    }
  }
  Ok(())
}

main()
