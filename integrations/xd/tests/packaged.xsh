##! Packaged XD delegation witness: extract one release archive into a fresh scratch directory and drive
##! real scoped children through the packaged `xfx` launcher with `XFX_XD_STORE` set, with no repository
##! on the install's module path.
##!
##!   XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD:$PWD/src" TMPDIR="$PWD/.work/tmp" \
##!     .work/tmp/xsh/target/debug/xsh integrations/xd/tests/packaged.xsh -- out/xfx-darwin-arm64.tar.xz
##!
##! Through the packaged `xfx` (native XFX admission + xd.lease/xd.worker through the packaged adapter):
##! a scoped child completes under an xd.worker launched from the install's own `bin/xsh` and
##! `src/entry_subagent.xsh`, a second child on the same worktree is refused by the held xd.lease, a
##! status call drives the finished worker and releases the lease, a late release is a no-op, and a
##! cancel stops the child and releases the lease. Through the packaged adapter CLI
##! (`integrations/xd/src/xd_delegate_cmd.xsh`): a resumed attempt claims epoch 2, a takeover moves the
##! lease to a new holder at epoch 2, stops the old worker and refuses a stale epoch, and the new parent
##! resumes the child. Receipts come from the packaged `xd/xd.xsh` (`show`, `list --all`, `observe
##! --jsonl`, `check`). Prints one `PACKAGED <scenario> ok` line per scenario and exits non-zero on
##! failure.

use bytes
use fs
use hash
use json
use net
use process
use time

type Side = {job: Str, bodies: List[Str]}
type Ran = {ok: Bool, code: Int, out: Str, err: Str}

const TERMINAL = ["completed", "failed", "cancelled", "refused", "step_limit", "token_limit"]

# --- provider helpers -------------------------------------------------------------------------------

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

proc tool_sse(name: Str, arguments: Str, model: Str) -> Result[Str, Error] {
  let entry = {index: 0, id: "chat-tool", type: "function", function: {name: name, arguments: arguments}}
  sse([
    {id: "chat-tool", model: model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]},
    {id: "chat-tool", model: model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]},
    {id: "chat-tool", model: model, choices: [], usage: {prompt_tokens: 8, completion_tokens: 2, total_tokens: 10}},
  ])
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc parsed(body: Str) -> Result[Map[Any], Error> {
  json.decode(body)?.require()?
}

proc messages(body: Str) -> Result[List[Any], Error] {
  parsed(body)?.get("messages")?.require()?
}

proc model_of(body: Str) -> Result[Str, Error] {
  parsed(body)?.get("model")?.require()?
}

proc last_text(body: Str) -> Result[Str, Error] {
  let rows = messages(body)?
  fail "the provider request has no messages" if rows.is_empty()
  let tail = rows[-1].require(Map[Any])?
  tail.get("content")?.require()?
}

proc system_text(body: Str) -> Result[Str, Error] {
  let rows = messages(body)?
  let head = rows[0].require(Map[Any])?
  assert head.get("role")? == "system", "expected a system message"
  head.get("content")?.require()?
}

proc last_tool_json(body: Str) -> Result[Map[Any], Error] {
  let rows = messages(body)?
  let tail = rows[-1].require(Map[Any])?
  assert tail.get("role")? == "tool", "expected a tool result message"
  let content = tail.get("content")?.require(Str)?
  json.decode(content)?.require()?
}

proc build_parents() -> Result[List[Str], Error] {
  let first: Map[Any] = {writable_paths: ["src/"], attempt_limit: 1, acceptance_proof: "src/app.txt updated", stop_on: "scope violation"}
  let second: Map[Any] = {writable_paths: ["src/"], worktree: "@WT1@", branch: "@BRANCH1@", attempt_limit: 1}
  let again: Map[Any] = {writable_paths: ["src/"], attempt_limit: 2}
  Ok([
    tool_sse("subagent", json.encode({action: "start", prompt: "do the task", admission: first})?, "local-model")?,
    text_sse("started", "local-model")?,
    tool_sse("subagent", json.encode({action: "start", prompt: "second child", admission: second})?, "local-model")?,
    text_sse("refused", "local-model")?,
    tool_sse("subagent", json.encode({action: "status", session: "@CHILD1@"})?, "local-model")?,
    text_sse("checked", "local-model")?,
    tool_sse("subagent", json.encode({action: "start", prompt: "cancel me", admission: again})?, "local-model")?,
    text_sse("started c", "local-model")?,
    tool_sse("subagent", json.encode({action: "cancel", session: "@CHILDC@"})?, "local-model")?,
    text_sse("cancel requested", "local-model")?,
    tool_sse("subagent", json.encode({action: "status", session: "@CHILDC@"})?, "local-model")?,
    text_sse("settled c", "local-model")?,
    tool_sse("subagent", json.encode({action: "start", session: "@CHILDC@", prompt: "after cancel"})?, "local-model")?,
    text_sse("resumed", "local-model")?,
    tool_sse("subagent", json.encode({action: "status", session: "@CHILDC@"})?, "local-model")?,
    text_sse("checked c", "local-model")?,
    tool_sse("subagent", json.encode({action: "start", prompt: "take me over", admission: again})?, "local-model")?,
    text_sse("started d", "local-model")?,
    text_sse("ready", "local-model")?,
    tool_sse("subagent", json.encode({action: "start", session: "@CHILDD@", prompt: "continue after takeover"})?, "local-model")?,
    text_sse("resumed d", "local-model")?,
    tool_sse("subagent", json.encode({action: "status", session: "@CHILDD@"})?, "local-model")?,
    text_sse("checked d", "local-model")?,
  ])
}

proc read_vars(scratch: Path) -> Result[Map[Str], Error> {
  let path = scratch / "vars.json"
  var out: Map[Str] = {}
  return Ok(out) unless path.exists() ?? false
  let fields = parsed(path.read_text()?)?
  for {key, value} in fields {
    if let Ok(text) = value.require(Str) { out[key] = text }
  }
  Ok(out)
}

proc set_var(scratch: Path, key: Str, value: Str) {
  var vars = read_vars(scratch)?
  vars[key] = value
  (scratch / "vars.json").write(json.encode(vars)?)
  Ok(())
}

# Serve the scripted provider until the driver writes `<scratch>/done`: parent requests consume
# `build_parents()` in order (with `@NAME@` placeholders substituted from `<scratch>/vars.json`),
# child requests consume the child script (`hold` leaves the stream unanswered and records a marker).
proc serve(listener: TcpListener, scratch: Path) -> Result[List[Str], Error> {
  let parents = build_parents()?
  let children = ["child done", "hold", "after cancel done", "hold", "taken over done"]
  let requests = scratch / "requests"
  requests.mkdir()
  let done = scratch / "done"
  let deadline = (time.monotonic() ?? 0) + 240000000000
  var parent_index = 0
  var child_index = 0
  let held = collect {
    loop {
      break when done.exists() ?? false
      fail "packaged provider timed out" if (time.monotonic() ?? 0) >= deadline
      match listener.accept(timeout: 100ms) {
        Err(problem) => {
          continue when problem is Timeout
          return Err(problem)
        }
        Ok(peer) => {
          let body = read_request(peer)?
          let model = model_of(body)?
          if model == "child-model" {
            let index = child_index
            child_index += 1
            (requests / f"c-{index}.json").write(body)
            guard index < children.len() else { fail f"unexpected child provider request {index}" }
            let plan = children[index]
            if plan == "hold" {
              (scratch / f"hold-{index}.seen").write_atomic("1")
              yield peer
            } else {
              answer(peer, text_sse(plan, "child-model")?)
            }
          } else {
            let index = parent_index
            parent_index += 1
            (requests / f"p-{index}.json").write(body)
            guard index < parents.len() else { fail f"unexpected parent provider request {index}" }
            var response = parents[index]
            let vars = read_vars(scratch)?
            for {key, value} in vars { response = response.replace(f"@{key}@", with: value) }
            answer(peer, response)
          }
        }
      }
    }
  }
  for peer in held { let _ = peer.close() }
  Ok([f"{parent_index}", f"{child_index}"])
}

# --- packaged CLI helpers ---------------------------------------------------------------------------

proc env_xfx(home: Path, tmp: Path, fx: Path, store: Path) -> Map[Bytes] {
  var map: Map[Bytes] = {}
  map["HOME"] = bytes.from_text(f"{home}")
  map["PATH"] = bytes.from_text("/usr/bin:/bin")
  map["TMPDIR"] = bytes.from_text(f"{tmp}")
  map["FX_HOME"] = bytes.from_text(f"{fx}")
  map["XFX_XD_STORE"] = bytes.from_text(f"{store}")
  map
}

proc env_install(home: Path, tmp: Path) -> Map[Bytes] {
  var map: Map[Bytes] = {}
  map["HOME"] = bytes.from_text(f"{home}")
  map["PATH"] = bytes.from_text("/usr/bin:/bin")
  map["TMPDIR"] = bytes.from_text(f"{tmp}")
  map
}

proc run_cli(argv: List[Str], cwd: Path, env_map: Map[Bytes]) -> Result[Ran, Error] {
  let plan = process.command_argv(argv[0], argv, cwd:, stdin: p"/dev/null", env: env_map, env_clear: true, timeout: 90s)?
  let captured = process.capture(plan, max_output: 4194304) ?? { return Err(error.failure(f"{argv[0]} could not run ({.message})")) }
  Ok(Ran(ok: captured.status.ok, code: captured.status.exit_code() ?? 1, out: captured.stdout.utf8() ?? "", err: captured.stderr.utf8() ?? ""))
}

proc ask(install: Path, home: Path, tmp: Path, fx: Path, store: Path, repo: Path, resume: Str, prompt: Str) -> Result[Map[Any], Error> {
  var argv = [f"{install}/xfx", "ask", "--provider", "omlx", "--model", "local-model", "--json"]
  if !resume.is_empty() { argv += ["--resume", resume] }
  argv += [prompt]
  let ran = run_cli(argv, repo, env_xfx(home, tmp, fx, store))?
  guard ran.ok else { fail f"xfx ask failed ({ran.code}): {ran.err.trim()}" }
  let lines = ran.out.trim().lines()
  fail f"xfx ask printed no receipt: {ran.err.trim()}" if lines.is_empty()
  parsed(lines[-1])?
}

proc xd_run(install: Path, home: Path, tmp: Path, args: List[Str]) -> Result[Ran, Error> {
  let argv = [f"{install}/bin/xsh", f"{install}/xd/xd.xsh", @args]
  run_cli(argv, home, env_install(home, tmp))
}

proc adapter_run(install: Path, home: Path, tmp: Path, args: List[Str]) -> Result[Ran, Error] {
  let argv = [f"{install}/bin/xsh", f"{install}/integrations/xd/src/xd_delegate_cmd.xsh", "--", @args]
  run_cli(argv, home, env_install(home, tmp))
}

proc xd_show(install: Path, home: Path, tmp: Path, store: Path, task: Str) -> Result[Map[Any], Error> {
  let ran = xd_run(install, home, tmp, ["show", f"{store}", task])?
  guard ran.ok else { fail f"xd.xsh show {task} failed ({ran.code}): {ran.err.trim()}" }
  parsed(ran.out.trim())?
}

proc xd_ok(install: Path, home: Path, tmp: Path, args: List[Str]) -> Result[Str, Error> {
  let ran = xd_run(install, home, tmp, args)?
  guard ran.ok else { fail f"xd.xsh {args.join(" ")} failed ({ran.code}): {ran.err.trim()}" }
  ran.out.trim()
}

# --- row accessors ----------------------------------------------------------------------------------

pure text_field(fields: Map[Any], key: Str) -> Str? {
  if let Ok(value) = (fields.get(key) ?? null).require(Str) { return value }
  null
}

pure int_field(fields: Map[Any], key: Str) -> Int? {
  if let Ok(value) = (fields.get(key) ?? null).require(Int) { return value }
  null
}

pure bool_field(fields: Map[Any], key: Str) -> Bool? {
  if let Ok(value) = (fields.get(key) ?? null).require(Bool) { return value }
  null
}

pure list_field(fields: Map[Any], key: Str) -> List[Any]? {
  if let Ok(value) = (fields.get(key) ?? null).require(List[Any]) { return value }
  null
}

pure map_field(fields: Map[Any], key: Str) -> Map[Any]? {
  if let Ok(value) = (fields.get(key) ?? null).require(Map[Any]) { return value }
  null
}

proc need_str(fields: Map[Any], key: Str) -> Result[Str, Error] {
  guard let value = text_field(fields, key) else { fail f"missing string field {key}" }
  Ok(value)
}

proc need_int(fields: Map[Any], key: Str) -> Result[Int, Error] {
  guard let value = int_field(fields, key) else { fail f"missing integer field {key}" }
  Ok(value)
}

proc need_bool(fields: Map[Any], key: Str) -> Result[Bool, Error] {
  guard let value = bool_field(fields, key) else { fail f"missing boolean field {key}" }
  Ok(value)
}

proc need_map(fields: Map[Any], key: Str) -> Result[Map[Any], Error] {
  guard let value = map_field(fields, key) else { fail f"missing object field {key}" }
  Ok(value)
}

proc need_list(fields: Map[Any], key: Str) -> Result[List[Any], Error] {
  guard let value = list_field(fields, key) else { fail f"missing list field {key}" }
  Ok(value)
}

proc task_row(doc: Map[Any]) -> Result[Map[Any], Error> {
  need_map(doc, "task")
}

proc lease_state(doc: Map[Any]) -> Result[Map[Any], Error> {
  let task = task_row(doc)?
  assert need_str(task, "kind")? == "xd.lease", f"expected an xd.lease task, got {need_str(task, "kind")?}"
  parsed(need_str(task, "checkpoint")?)?
}

proc worker_input(doc: Map[Any]) -> Result[Map[Any], Error> {
  let task = task_row(doc)?
  assert need_str(task, "kind")? == "xd.worker", f"expected an xd.worker task, got {need_str(task, "kind")?}"
  parsed(need_str(task, "input")?)?
}

proc worker_checkpoint(doc: Map[Any]) -> Result[Map[Any]?, Error] {
  let task = task_row(doc)?
  assert need_str(task, "kind")? == "xd.worker", f"expected an xd.worker task, got {need_str(task, "kind")?}"
  guard let text = text_field(task, "checkpoint") else { return Ok(null) }
  guard let fields = json.decode(text)?.require(Map[Any]) else { fail "xd worker checkpoint is not an object" }
  Ok(fields)
}

proc worker_outcome(doc: Map[Any]) -> Result[Map[Any], Error> {
  let task = task_row(doc)?
  parsed(need_str(task, "value")?)?
}

# --- fixed-install assertions -----------------------------------------------------------------------

proc check_lease(install: Path, home: Path, tmp: Path, store: Path, lease: Str, state: Str, epoch: Int, holder: Str?) {
  let current = lease_state(xd_show(install, home, tmp, store, lease)?)?
  assert need_str(current, "state")? == state, f"lease {lease} is {need_str(current, "state")?}, not {state}"
  assert need_int(current, "epoch")? == epoch, f"lease {lease} is at epoch {need_int(current, "epoch")?}, not {epoch}"
  let current_holder = text_field(current, "holder")
  assert current_holder == holder, f"lease {lease} holder is {current_holder ?? "null"}, not {holder ?? "null"}"
  Ok(())
}

proc check_worker_input(install: Path, fx: Path, doc: Map[Any], child_id: Str, worktree: Str) {
  let input = worker_input(doc)?
  let raw = need_list(input, "argv")?
  let words: List[Str] = collect {
    for item in raw {
      guard let word = item.require(Str) else { fail "worker argv item is not a string" }
      yield word
    }
  }
  assert words.len() == 5, f"worker argv has {words.len()} words"
  assert words[0] == f"{install}/bin/xsh", f"worker runner is {words[0]}, not the install's bin/xsh"
  assert words[1] == f"{install}/src/entry_subagent.xsh", f"worker entry is {words[1]}, not the install's entry_subagent.xsh"
  assert words[2] == "--", words[2]
  assert words[3] == f"{fx}", words[3]
  assert words[4] == child_id, words[4]
  assert need_str(input, "cwd")? == worktree, need_str(input, "cwd")?
  assert need_str(input, "log")? == f"{fx}/sessions/v2/{child_id}/runner.log", need_str(input, "log")?
  Ok(())
}

proc check_worker_running(install: Path, home: Path, tmp: Path, store: Path, worker_id: Str, child_id: Str, fx: Path, worktree: Str) -> Result[Map[Any], Error] {
  let deadline = (time.monotonic() ?? 0) + 15000000000
  loop {
    let doc = xd_show(install, home, tmp, store, worker_id)?
    let _ = check_worker_input(install, fx, doc, child_id, worktree)?
    if let checkpoint = worker_checkpoint(doc)? {
      if let pid = int_field(checkpoint, "pid") {
        return Ok(checkpoint) when pid > 0 and int_field(checkpoint, "start") != null
      }
    }
    fail f"xd worker {worker_id} did not reach running" if (time.monotonic() ?? 0) >= deadline
    time.sleep(50ms)
  }
}

proc check_worker_done(install: Path, home: Path, tmp: Path, store: Path, worker_id: Str, verdict: Str, phases: List[Str], pid: Int?) -> Result[Map[Any], Error] {
  let doc = xd_show(install, home, tmp, store, worker_id)?
  let task = task_row(doc)?
  assert need_str(task, "phase")? == "done", f"xd worker {worker_id} phase is {need_str(task, "phase")?}"
  let seen_verdict = need_str(task, "verdict")?
  assert seen_verdict == verdict, f"xd worker {worker_id} verdict is {seen_verdict}, not {verdict}"
  let outcome = worker_outcome(doc)?
  let phase = need_str(outcome, "phase")?
  assert phase in phases, f"xd worker {worker_id} outcome phase is {phase}"
  if let wanted = pid {
    assert need_int(outcome, "pid")? == wanted, f"xd worker {worker_id} pid is {need_int(outcome, "pid")?}, not {wanted}"
  }
  Ok(outcome)
}

# A cancelled child may have stopped gracefully (worker exited on its own) or been stopped by identity.
proc check_worker_cancelled(install: Path, home: Path, tmp: Path, store: Path, worker_id: Str, pid: Int) {
  let doc = xd_show(install, home, tmp, store, worker_id)?
  let task = task_row(doc)?
  assert need_str(task, "phase")? == "done", f"xd worker {worker_id} phase is {need_str(task, "phase")?}"
  let verdict = need_str(task, "verdict")?
  let outcome = worker_outcome(doc)?
  let phase = need_str(outcome, "phase")?
  assert need_int(outcome, "pid")? == pid, f"xd worker {worker_id} pid is {need_int(outcome, "pid")?}, not {pid}"
  if verdict == "cancelled" {
    assert phase == "stopped" or phase == "exited", f"xd worker {worker_id} phase {phase}"
    assert bool_field(outcome, "stopped") == true or bool_field(outcome, "gone") == true
  } else {
    assert verdict == "completed" and phase == "exited", f"xd worker {worker_id} ended {verdict}/{phase}"
  }
  Ok(())
}

# --- child record helpers ---------------------------------------------------------------------------

proc child_record(fx: Path, id: Str) -> Result[Map[Any], Error> {
  parsed((fx / f"sessions/v2/{id}/child.json").read_text()?)?
}

proc wait_child_terminal(fx: Path, id: Str, ms: Int) -> Result[Map[Any], Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    let record = child_record(fx, id)?
    let state = need_str(record, "state")?
    return Ok(record) if state in TERMINAL
    fail f"child {id} did not settle (state {state})" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc wait_file(path: Path, ms: Int) {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    return Ok(()) when path.exists() ?? false
    fail f"{path} did not appear" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc runner_gone(pid: Int, start: Int) -> Result[Bool, Error> {
  for row in process.list()? {
    if row.pid == pid {
      return Ok(true) when row.status.starts_with("Z") or row.status.starts_with("X")
      return Ok(true) when row.start_time_ms != start
      return Ok(false)
    }
  }
  Ok(true)
}

proc wait_gone(pid: Int, start: Int, ms: Int) {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    return Ok(()) when runner_gone(pid, start)
    fail f"process {pid} is still running" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc worker_log_exit(fx: Path, child_id: Str) -> Result[Str, Error> {
  let path = fx / f"sessions/v2/{child_id}/runner.log.exit"
  let _ = wait_file(path, 8000)?
  Ok(path.read_text()?.trim())
}

# The lease name XD and XFX both derive from a worktree path: `w_` plus sha256 of the resolved path.
proc admission_lease(worktree: Str) -> Result[Str, Error> {
  Ok(f"w_{hash.sha256(bytes.from_text(worktree)).hex()[..48]}")
}

# --- the scenario -----------------------------------------------------------------------------------

proc scenario(install: Path, home: Path, tmp: Path, fx: Path, store: Path, repo: Path, scratch: Path, git_base: Str) -> Result[List[Str], Error> {
  var names = []

  # 0. The extracted launcher runs from its own closure with no XSH_MODULE_PATH.
  let version = run_cli([f"{install}/xfx", "--version"], repo, env_install(home, tmp))?
  assert version.ok and version.out.trim() == "0.0.21", f"packaged xfx --version: {version.out.trim()} {version.err.trim()}"
  names += ["smoke"]

  # 1. One scoped child through packaged xfx: native admission + xd.lease claim + xd.worker launch.
  let first = ask(install, home, tmp, fx, store, repo, "", "start a scoped child")?
  assert need_str(first, "output")? == "started", f"start turn output: {need_str(first, "output")?}"
  let parent1 = need_str(first, "session_id")?
  let started = last_tool_json((scratch / "requests/p-1.json").read_text()?)?
  assert need_str(started, "status")? == "running" and need_int(started, "attempts")? == 1, json.encode(started)?
  let child1 = need_str(started, "session")?
  let completed1 = wait_child_terminal(fx, child1, 30000)?
  assert need_str(completed1, "state")? == "completed", f"child ended {need_str(completed1, "state")?}: {text_field(completed1, "error") ?? ""}"
  assert need_int(completed1, "attempts")? == 1 and need_int(completed1, "lease_epoch")? == 1
  assert text_field(completed1, "lease") == null and text_field(completed1, "run") == null
  let result1 = need_map(completed1, "result")?
  assert need_str(result1, "text")? == "child done", need_str(result1, "text")?
  let short1 = child1[..12]
  let worktree1 = need_str(completed1, "worktree")?
  let branch1 = need_str(completed1, "branch")?
  assert worktree1.ends_with(f"/.work/wt/child-{short1}"), worktree1
  assert branch1 == f"child/{short1}", branch1
  assert need_str(completed1, "base_revision")? == git_base, need_str(completed1, "base_revision")?
  let lease1 = admission_lease(worktree1)?
  let worker1 = f"{lease1}/w-1"
  assert text_field(completed1, "worker") == worker1
  let child_req0 = (scratch / "requests/c-0.json").read_text()?
  assert model_of(child_req0)? == "child-model"
  let sys0 = system_text(child_req0)?
  assert sys0.find("[Worktree admission]") != null and sys0.find("src/app.txt updated") != null, sys0
  assert last_text(child_req0)? == "do the task", last_text(child_req0)?
  let held1 = lease_state(xd_show(install, home, tmp, store, lease1)?)?
  assert need_str(held1, "state")? == "held" and need_int(held1, "epoch")? == 1 and need_str(held1, "holder")? == child1
  assert need_str(held1, "target")? == f"{repo}", need_str(held1, "target")?
  assert need_str(held1, "base")? == git_base and need_str(held1, "branch")? == branch1
  let worker_doc1 = xd_show(install, home, tmp, store, worker1)?
  let _ = check_worker_input(install, fx, worker_doc1, child1, worktree1)?
  assert worker_log_exit(fx, child1)? == "0"
  names += ["worker_turn"]

  # 2. A second child on the same worktree is refused by the held xd.lease through packaged xfx.
  let _ = set_var(scratch, "WT1", worktree1)?
  let _ = set_var(scratch, "BRANCH1", branch1)?
  let _ = set_var(scratch, "CHILD1", child1)?
  let second = ask(install, home, tmp, fx, store, repo, parent1, "start a second child on the same worktree")?
  assert need_str(second, "output")? == "refused", need_str(second, "output")?
  let refused = last_tool_json((scratch / "requests/p-3.json").read_text()?)?
  assert need_str(refused, "status")? == "failed", json.encode(refused)?
  let refusal = need_str(refused, "error")?
  assert refusal.find("held in the xd store by") != null and refusal.find(child1) != null, refusal
  let refused_record = child_record(fx, need_str(refused, "session")?)?
  assert need_str(refused_record, "state")? == "failed", need_str(refused_record, "state")?
  assert int_field(refused_record, "lease_epoch") == null and text_field(refused_record, "worker") == null
  let _ = check_lease(install, home, tmp, store, lease1, "held", 1, child1)?
  names += ["second_child_refused"]

  # 3. Status through packaged xfx drives the finished worker and releases the lease.
  let checked = ask(install, home, tmp, fx, store, repo, parent1, "check the child")?
  assert need_str(checked, "output")? == "checked", need_str(checked, "output")?
  let snapshot = last_tool_json((scratch / "requests/p-5.json").read_text()?)?
  assert need_str(snapshot, "session")? == child1 and need_str(snapshot, "status")? == "completed", json.encode(snapshot)?
  assert text_field(snapshot, "worker") == worker1 and text_field(snapshot, "lease") == null
  let worker_out1 = check_worker_done(install, home, tmp, store, worker1, "completed", ["exited"], null)?
  assert need_int(worker_out1, "pid")? > 0
  let _ = check_lease(install, home, tmp, store, lease1, "free", 1, null)?
  names += ["status_release"]

  # 4. A late release through the packaged adapter CLI is a no-op at the same epoch.
  for epoch in ["", "1"] {
    var release_args = ["release", f"{store}", f"{fx}", child1]
    if !epoch.is_empty() { release_args += [epoch] }
    let ran = adapter_run(install, home, tmp, release_args)?
    assert ran.ok, f"adapter release failed ({ran.code}): {ran.err.trim()}"
    let state = parsed(ran.out.trim())?
    assert need_str(state, "state")? == "free" and need_int(state, "epoch")? == 1, ran.out.trim()
    assert text_field(state, "holder") == null
  }
  let _ = check_lease(install, home, tmp, store, lease1, "free", 1, null)?
  names += ["release_late"]

  # 5. Cancel through packaged xfx stops the child and releases its lease; status settles the worker.
  let started_c = ask(install, home, tmp, fx, store, repo, parent1, "start a child to cancel")?
  assert need_str(started_c, "output")? == "started c", need_str(started_c, "output")?
  let call_c = last_tool_json((scratch / "requests/p-7.json").read_text()?)?
  assert need_str(call_c, "status")? == "running"
  let child_c = need_str(call_c, "session")?
  let record_c0 = child_record(fx, child_c)?
  let worktree_c = need_str(record_c0, "worktree")?
  let lease_c = admission_lease(worktree_c)?
  let worker_c1 = f"{lease_c}/w-1"
  assert text_field(record_c0, "worker") == worker_c1
  let _ = set_var(scratch, "CHILDC", child_c)?
  let _ = wait_file(scratch / "hold-1.seen", 15000)?
  let running_c = check_worker_running(install, home, tmp, store, worker_c1, child_c, fx, worktree_c)?
  let pid_c = need_int(running_c, "pid")?
  let start_c = need_int(running_c, "start")?
  let cancelled = ask(install, home, tmp, fx, store, repo, parent1, "cancel the child")?
  assert need_str(cancelled, "output")? == "cancel requested", need_str(cancelled, "output")?
  let cancelled_result = last_tool_json((scratch / "requests/p-9.json").read_text()?)?
  assert need_str(cancelled_result, "status")? == "cancelled" and need_bool(cancelled_result, "cancelled")? == true, json.encode(cancelled_result)?
  assert text_field(cancelled_result, "run") == null and text_field(cancelled_result, "lease") == null
  let record_c1 = child_record(fx, child_c)?
  assert need_str(record_c1, "state")? == "cancelled" and bool_field(record_c1, "cancel_requested") == true
  let settled_c = ask(install, home, tmp, fx, store, repo, parent1, "settle the cancelled child")?
  assert need_str(settled_c, "output")? == "settled c", need_str(settled_c, "output")?
  let settled_snapshot = last_tool_json((scratch / "requests/p-11.json").read_text()?)?
  assert need_str(settled_snapshot, "status")? == "cancelled" and text_field(settled_snapshot, "worker") == worker_c1, json.encode(settled_snapshot)?
  let _ = check_worker_cancelled(install, home, tmp, store, worker_c1, pid_c)?
  let _ = wait_gone(pid_c, start_c, 5000)?
  let _ = check_lease(install, home, tmp, store, lease_c, "free", 1, null)?
  names += ["cancel"]

  # 6. Resuming the cancelled child through packaged xfx claims epoch 2 and a fresh worker completes.
  let resumed_c = ask(install, home, tmp, fx, store, repo, parent1, "resume the cancelled child")?
  assert need_str(resumed_c, "output")? == "resumed", need_str(resumed_c, "output")?
  let resumed_call = last_tool_json((scratch / "requests/p-13.json").read_text()?)?
  assert need_str(resumed_call, "status")? == "running" and need_int(resumed_call, "attempts")? == 2, json.encode(resumed_call)?
  let completed_c = wait_child_terminal(fx, child_c, 30000)?
  assert need_str(completed_c, "state")? == "completed", f"resumed child ended {need_str(completed_c, "state")?}: {text_field(completed_c, "error") ?? ""}"
  assert need_int(completed_c, "attempts")? == 2 and need_int(completed_c, "lease_epoch")? == 2
  let result_c = need_map(completed_c, "result")?
  assert need_str(result_c, "text")? == "after cancel done", need_str(result_c, "text")?
  let worker_c2 = f"{lease_c}/w-2"
  assert text_field(completed_c, "worker") == worker_c2
  let worker_doc_c2 = xd_show(install, home, tmp, store, worker_c2)?
  let _ = check_worker_input(install, fx, worker_doc_c2, child_c, worktree_c)?
  let input_c2 = worker_input(worker_doc_c2)?
  assert need_int(input_c2, "epoch")? == 2 and need_str(input_c2, "holder")? == child_c, json.encode(input_c2)?
  let _ = check_lease(install, home, tmp, store, lease_c, "held", 2, child_c)?
  let checked_c = ask(install, home, tmp, fx, store, repo, parent1, "check the resumed child")?
  assert need_str(checked_c, "output")? == "checked c", need_str(checked_c, "output")?
  let _ = check_worker_done(install, home, tmp, store, worker_c2, "completed", ["exited"], null)?
  let _ = check_lease(install, home, tmp, store, lease_c, "free", 2, null)?
  names += ["cancel_resume"]

  # 7. Takeover through the packaged adapter CLI: new holder at epoch 2, old worker stopped.
  let started_d = ask(install, home, tmp, fx, store, repo, parent1, "start a child to take over")?
  assert need_str(started_d, "output")? == "started d", need_str(started_d, "output")?
  let call_d = last_tool_json((scratch / "requests/p-17.json").read_text()?)?
  let child_d = need_str(call_d, "session")?
  let record_d0 = child_record(fx, child_d)?
  let worktree_d = need_str(record_d0, "worktree")?
  let lease_d = admission_lease(worktree_d)?
  let worker_d1 = f"{lease_d}/w-1"
  assert text_field(record_d0, "worker") == worker_d1
  let _ = set_var(scratch, "CHILDD", child_d)?
  let _ = wait_file(scratch / "hold-3.seen", 15000)?
  let running_d = check_worker_running(install, home, tmp, store, worker_d1, child_d, fx, worktree_d)?
  let pid_d = need_int(running_d, "pid")?
  let start_d = need_int(running_d, "start")?
  let ready = ask(install, home, tmp, fx, store, repo, "", "ready")?
  assert need_str(ready, "output")? == "ready", need_str(ready, "output")?
  let parent2 = need_str(ready, "session_id")?
  assert parent2 != parent1
  let taken = adapter_run(install, home, tmp, ["takeover", f"{store}", f"{fx}", child_d, parent2])?
  assert taken.ok, f"adapter takeover failed ({taken.code}): {taken.err.trim()}"
  let taken_state = parsed(taken.out.trim())?
  assert need_str(taken_state, "state")? == "held" and need_int(taken_state, "epoch")? == 2 and need_str(taken_state, "holder")? == parent2
  assert need_str(taken_state, "target")? == f"{repo}" and need_str(taken_state, "base")? == git_base
  assert need_str(taken_state, "branch")? == f"child/{child_d[..12]}"
  let _ = check_worker_done(install, home, tmp, store, worker_d1, "cancelled", ["stopped", "exited"], pid_d)?
  let _ = wait_gone(pid_d, start_d, 5000)?
  let stopped_d = child_record(fx, child_d)?
  assert need_str(stopped_d, "state")? == "failed", need_str(stopped_d, "state")?
  let stop_message = text_field(stopped_d, "error") ?? ""
  assert stop_message.find("runner process is gone") != null, stop_message
  assert text_field(stopped_d, "run") == null and text_field(stopped_d, "lease") == null
  assert need_int(stopped_d, "lease_epoch")? == 2 and text_field(stopped_d, "worker") == null
  let stale = adapter_run(install, home, tmp, ["takeover", f"{store}", f"{fx}", child_d, "late-holder", "1"])?
  assert !stale.ok and stale.err.find("stale") != null, f"stale takeover: {stale.code} {stale.out.trim()} {stale.err.trim()}"
  let _ = check_lease(install, home, tmp, store, lease_d, "held", 2, parent2)?
  names += ["takeover"]

  # 8. The new parent resumes the child through packaged xfx: worker w-2 under the new holder.
  let resumed_d = ask(install, home, tmp, fx, store, repo, parent2, "resume the child after takeover")?
  assert need_str(resumed_d, "output")? == "resumed d", need_str(resumed_d, "output")?
  let resumed_d_call = last_tool_json((scratch / "requests/p-20.json").read_text()?)?
  assert need_str(resumed_d_call, "status")? == "running" and need_int(resumed_d_call, "attempts")? == 2, json.encode(resumed_d_call)?
  let completed_d = wait_child_terminal(fx, child_d, 30000)?
  assert need_str(completed_d, "state")? == "completed", f"resumed child ended {need_str(completed_d, "state")?}: {text_field(completed_d, "error") ?? ""}"
  let result_d = need_map(completed_d, "result")?
  assert need_str(result_d, "text")? == "taken over done", need_str(result_d, "text")?
  assert need_str(completed_d, "parent")? == parent1 and need_str(completed_d, "owner")? == parent2
  let history = need_list(completed_d, "owner_history")?
  assert history.len() == 1 and need_str(history[0].require()?, "session")? == parent1
  assert need_int(completed_d, "attempts")? == 2 and need_int(completed_d, "lease_epoch")? == 2
  let worker_d2 = f"{lease_d}/w-2"
  assert text_field(completed_d, "worker") == worker_d2
  let worker_doc_d2 = xd_show(install, home, tmp, store, worker_d2)?
  let _ = check_worker_input(install, fx, worker_doc_d2, child_d, worktree_d)?
  let input_d2 = worker_input(worker_doc_d2)?
  assert need_int(input_d2, "epoch")? == 2 and need_str(input_d2, "holder")? == parent2, json.encode(input_d2)?
  let _ = check_lease(install, home, tmp, store, lease_d, "held", 2, parent2)?
  let checked_d = ask(install, home, tmp, fx, store, repo, parent2, "check the recovered child")?
  assert need_str(checked_d, "output")? == "checked d", need_str(checked_d, "output")?
  let _ = check_worker_done(install, home, tmp, store, worker_d2, "completed", ["exited"], null)?
  let _ = check_lease(install, home, tmp, store, lease_d, "free", 2, null)?
  names += ["takeover_resume"]

  # 9. Receipts through the packaged xd.xsh: integrity, list --all and observe --jsonl.
  let integrity = parsed(xd_ok(install, home, tmp, ["check", f"{store}"])?)?
  assert need_str(integrity, "integrity")? == "ok", json.encode(integrity)?
  let listed = xd_ok(install, home, tmp, ["list", f"{store}", "--all"])?
  var seen_leases = 0
  var seen_workers = 0
  for line in listed.lines() {
    continue when line.trim().is_empty()
    let row = parsed(line)?
    let kind = need_str(row, "kind")?
    if kind == "xd.lease" { seen_leases += 1 }
    if kind == "xd.worker" { seen_workers += 1 }
  }
  assert seen_leases == 3 and seen_workers == 5, f"xd list --all: {seen_leases} leases, {seen_workers} workers"
  let observed = xd_ok(install, home, tmp, ["observe", f"{store}", "--jsonl"])?
  assert observed.find(lease1) != null and observed.find(lease_d) != null, "observe --jsonl lacks the lease elements"
  names += ["receipts"]

  Ok(names)
}

proc make_repo(dir: Path) -> Result[Str, Error> {
  dir.mkdir()
  let _ = git_run(dir, ["init", "-q", "-b", "main"])?
  (dir / "README.md").write("readme\n")
  (dir / "src").mkdir()
  (dir / "src" / "app.txt").write("app\n")
  let _ = git_run(dir, ["add", "."])?
  let _ = git_run(dir, ["commit", "-q", "-m", "init"])?
  git_run(dir, ["rev-parse", "HEAD"])
}

proc git_run(dir: Path, args: List[Str]) -> Result[Str, Error] {
  let plan = process.command_argv("/usr/bin/git", ["git", "-C", f"{dir}", "-c", "user.email=test@example.invalid", "-c", "user.name=Test", @args], stdin: p"/dev/null")
  let captured = process.capture(plan, max_output: 1048576)?
  let out = captured.stdout.decode_lossy().trim()
  if !captured.status.exited() or (captured.status.exit_code() ?? 1) != 0 {
    fail f"git {args.join(" ")} failed: {captured.stderr.decode_lossy()}"
  }
  Ok(out)
}

proc write_settings(fx: Path, port: Int) {
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}, high: {reasoning_effort: "high"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata, "child-model": metadata}}
  let settings: Map[Any] = {
    provider: "omlx",
    auto_upgrade: false,
    models: {omlx: "local-model"},
    providers: {omlx: provider},
    permission: {"*": "deny", read: "allow", edit: "allow", shell: "allow", subagent: "allow"},
    tools: ["read_file", "write_file", "edit_file", "shell", "subagent"],
    subagent: {model: "child-model", effort: "high", max_steps: 8, timeout_seconds: 30},
  }
  (fx / "settings.json").write(json.encode(settings)?)
}

proc extract(archive: Path, install: Path) {
  install.mkdir()
  let plan = process.command_argv("/usr/bin/tar", ["/usr/bin/tar", "-xf", f"{archive}", "-C", f"{install}"], stdin: p"/dev/null", timeout: 120s)?
  let captured = process.capture(plan, max_output: 1048576) ?? { return Err(error.failure(f"tar extraction failed ({.message})")) }
  guard captured.status.ok else { fail f"tar extraction failed: {captured.stderr.decode_lossy()}" }
  for required in ["xfx", "bin/xsh", "xsht-config.ini", "xd/xd/delegate.xsh", "xd/xd.xsh", "integrations/xd/src/xd_delegate_cmd.xsh", "integrations/xd/src/xd_delegate.xsh"] {
    fail f"the archive lacks {required}" unless (install / required).exists() ?? false
  }
  Ok(())
}

cli main(archive: Path) {
  let tmp_env = fp"{e"TMPDIR"?}".resolve()?
  let root = fs.tempdir_in(tmp_env)?
  let temp = root.host_path()?
  let install = temp / "install"
  let _ = extract(archive, install)?
  let home = temp / "home"
  home.mkdir()
  let tmp = temp / "tmp"
  tmp.mkdir()
  let fx = temp / "fx"
  fx.mkdir()
  let repo = temp / "work"
  let git_base = make_repo(repo)?
  let store = temp / "delegate.xd"
  let scratch = temp / "driver"
  scratch.mkdir()
  let listener = net.listen("127.0.0.1", 0)?
  write_settings(fx, listener.port)
  let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
    if job == "listen" {
      let served = serve(listener, scratch)?
      {job: "listen", bodies: served}
    } else {
      defer { let _ = (scratch / "done").write_atomic("1") }
      let names = scenario(install, home, tmp, fx, store, repo, scratch, git_base)?
      {job: "drive", bodies: names}
    }
  } |> collect()
  let driver = if result[0].job == "drive" { result[0] } else { result[1] }
  for name in driver.bodies { print f"PACKAGED {name} ok" }
}
