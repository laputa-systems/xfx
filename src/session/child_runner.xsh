##! One detached child turn: read the job file, run the turn in the child session,
##! publish the terminal record state and clean up the job.

use composition.subagent as child_tool
use config.identity
use fs
use mcp.children
use process
use session.admission
use session.child
use session.child_process as runner
use session.route_fallback
use session.store
use time
use turn.runtime

proc child_ask(job: child.ChildJob, home: Path, id: Str) -> Result[identity.Ask, Error] {
  let route = identity.route_of_name(job.route)?
  let effort = identity.effort_of_any(job.effort)?
  let mode = child.mode_of(job.surface)
  Ok(identity.Ask(
    home:, provider: job.provider, route:, url: job.url, model: job.model, effort:, prompt: job.prompt, mode:,
    resume: id, save: true, steps: job.steps, timeout: time.millis(job.timeout_ms), timeout_ms: job.timeout_ms,
    rules: job.rules, policy: job.policy, permission_mode: job.permission_mode, workspace: job.workspace, mcp_limit: 0,
    system: job.system, tools: job.tools, auth_path: job.auth_path, subagent: null, compaction: job.compaction,
  ))
}

type StopState = {state: child.ChildState, result: child.ChildResult?, error: Str?}

proc stop_state(outcome: Result[runtime.Outcome, Error], cancelled: Bool) -> StopState {
  match outcome {
    Ok(settled) => {
      var state: child.ChildState = child.STATE_FAILED
      if settled.stop == .EndTurn {
        state = child.STATE_COMPLETED
      } else if settled.stop == .Cancelled {
        state = child.STATE_CANCELLED
      } else if settled.stop == .Refused {
        state = child.STATE_REFUSED
      } else if settled.stop == .MaxTurnRequests {
        state = child.STATE_STEP_LIMIT
      } else if settled.stop == .MaxTokens {
        state = child.STATE_TOKEN_LIMIT
      } else if settled.stop == .StoppedOn {
        state = child.STATE_STOPPED_ON
      }
      if cancelled and state != child.STATE_COMPLETED { state = child.STATE_CANCELLED }
      if state == child.STATE_STOPPED_ON {
        let message = if settled.text.is_empty() { "scope violation" } else { settled.text }
        return StopState(state:, result: null, error: message)
      }
      let result = child.make_result(settled.text, settled.steps, settled.inputs, settled.outputs)
      StopState(state:, result:, error: null)
    }
    Err(cause) => {
      var state: child.ChildState = child.STATE_FAILED
      var error: Str? = runtime.turn_failure_text(cause)
      if cancelled { state = child.STATE_CANCELLED; error = null }
      StopState(state:, result: null, error:)
    }
  }
}

proc run_child(home: Path, id: Str) {
  guard let payload = child.read_job(home, id)? else { fail "child job is missing" }
  fail "child job does not match its session" unless payload.child == id
  let _writer = fs.lock(home / f"writer-{id}.lock", nonblocking: true, mode: 0o600) ?? {
    return Err(error.failure(f"child session is busy ({.message})"))
  }
  let control = child.control_dir(home, id)
  control.mkdir()
  let _ = control.chmod(0o700)
  var identity_run = child.ChildRun(pid: process.current_pid()?, start: "", start_ms: 0)
  if let found = runner.self_run()? { identity_run = child.ChildRun(...found) }
  let claimed = child.mark_running(home, id, payload.attempt, identity_run)?
  if !claimed {
    let current = child.load(home, id) ?? { |_| return Err(error.failure("child record is unreadable")) }
    if let record = current {
      if record.attempts == payload.attempt and record.cancel_requested {
        child.finish(home, id, payload.attempt, child.STATE_CANCELLED, null, null)
      }
    }
    child.remove_job(home, id)
    return Ok(())
  }
  let ask = child_ask(payload, home, id) ?? {
    child.finish(home, id, payload.attempt, child.STATE_FAILED, null, f"child configuration is invalid ({.message})") ?? { |_| () }
    child.remove_job(home, id) ?? { |_| () }
    return Err(.)
  }
  # A resumed child keeps the session journal identity it was created with even when this
  # attempt selected another route.
  var session_provider = payload.provider
  var session_model = payload.model
  if let Ok(summary) = store.inspect(home, id) {
    session_provider = summary.provider
    session_model = summary.model
  }
  let state = store.begin_cursor(home, payload.workspace, id, session_provider, session_model, true, true) ?? {
    child.finish(home, id, payload.attempt, child.STATE_FAILED, null, f"child session cannot be opened ({.message})")
    child.remove_job(home, id)
    return Ok(())
  }
  let deadline = (time.monotonic() ?? 0) + payload.timeout_ms * 1000000
  let host = children.Host([])
  let hooks = runtime.child_hooks()
  let turn = runtime.ChildTurn(home:, id:, control:)
  var scope_value: admission.Scope? = null
  if !payload.base_revision.is_empty() {
    scope_value = admission.Scope(worktree: payload.workspace, base_revision: payload.base_revision, writable_paths: payload.writable_paths)
  }
  let route_run = route_fallback.Run(workspace: payload.workspace, home:, child: id, remaining: payload.routes, tried: [route_fallback.label_parts(payload.provider, payload.model, payload.effort)])
  let outcome = runtime.execute(ask, id, state, hooks, host, control, deadline, extra: [child_tool.question_schema()], child_turn: turn, route: route_run, scope: scope_value)
  let latest = child.load(home, id) ?? { |_| return Err(error.failure("child record is unreadable")) }
  var cancelled = (control / f"cancel-{id}").exists() ?? false
  if let record = latest { if record.cancel_requested { cancelled = true } }
  let failed_turn = !(outcome is Ok(_))
  if failed_turn { let _ = store.abort_id(home, id) }
  let stopped = stop_state(outcome, cancelled)
  child.finish(home, id, payload.attempt, stopped.state, stopped.result, stopped.error)
  child.remove_job(home, id)
  Ok(())
}

## Run one detached child attempt described by `HOME CHILD`.
export proc perform(words: List[Str]) {
  guard words.len() == 2 else {
    eprint "Usage: xfx-subagent-runner HOME CHILD"
    exit 2
  }
  let home = fp"{words[0]}"
  let id = words[1]
  if !child.valid_id(id) {
    eprint "xfx subagent runner: invalid child session id"
    exit 2
  }
  match run_child(home, id) {
    Ok(_) => ()
    Err(cause) => {
      eprint f"xfx subagent runner: {cause.message}"
      exit 1
    }
  }
}
