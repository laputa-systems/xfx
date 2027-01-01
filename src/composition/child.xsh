##! Async delegation actions behind the `subagent` tool: start, status, wait, steer,
##! answer, cancel and list, backed by the durable child records in `session.child`.

use composition.subagent as child_tool
use config.identity
use json
use random
use session.child
use session.child_process as runner
use session.route_fallback as route_fallback
use session.store
use time

## A compact view of one child record as the model sees it.
export proc snapshot(id: Str, record: child.ChildRecord) -> Map[Any] {
  var question: Any = null
  if let pending = record.question {
    var answered: Any = null
    if let at = pending.answered_at { answered = at }
    let row: Map[Any] = {id: pending.id, text: pending.text, asked_at: pending.asked_at, answered_at: answered}
    question = row
  }
  var usage: Any = null
  var text = ""
  var truncated = false
  var steps = 0
  if let result = record.result {
    text = result.text
    truncated = result.truncated
    steps = result.steps
    let row: Map[Any] = {input_tokens: result.inputs, output_tokens: result.outputs}
    usage = row
  }
  var run_row: Any = null
  if let current = record.run {
    let row: Map[Any] = {pid: current.pid, start: current.start, start_ms: current.start_ms}
    run_row = row
  }
  var error: Any = null
  if let message = record.error { error = message }
  var route_row: Any = null
  if let chosen = record.route {
    let row: Map[Any] = {provider: chosen.provider, model: chosen.model, effort: chosen.effort}
    route_row = row
  }
  var fallback_detail: Any = null
  if let detail = record.fallback_detail { fallback_detail = detail }
  let body: Map[Any] = {
    session: id,
    parent: record.parent,
    owner: record.owner,
    workspace: record.workspace,
    status: record.state,
    model: record.model,
    effort: record.effort,
    attempts: record.attempts,
    created_at: record.created_at,
    updated_at: record.updated_at,
    prompt: record.prompt,
    text: text,
    truncated: truncated,
    steps: steps,
    usage: usage,
    question: question,
    error: error,
    run: run_row,
    pending_steers: record.steers.len(),
    steers: record.steer_count,
    route: route_row,
    route_status: child.route_status_name(record.route_status),
    routes_tried: record.routes_tried,
    fallback_detail: fallback_detail,
  }
  body
}

proc failed_call(session: Str, message: Str) -> child_tool.Outcome {
  child_tool.Outcome(false, json.encode({session: session, status: "failed", error: message}) ?? "{}")
}

proc child_policy_of(policy: Map[Any]) -> Map[Any] {
  var out = policy
  out["subagent"] = "deny"
  out["toolbox"] = "deny"
  out["question"] = "allow"
  out
}

proc child_tools_for(tools: List[Str]) -> List[Str] {
  [name for name in tools if name != "subagent" and name != "toolbox"]
}

proc list_children(home: Path, workspace: Str, caller: Str) -> Result[child_tool.Outcome, Error] {
  let entries = child.list_workspace(home, workspace, caller)?
  let rows: List[Any] = [snapshot(entry.id, entry.record) for entry in entries]
  Ok(child_tool.ok({children: rows}))
}

proc start_child(cmd: identity.Ask, parent_id: Str, workspace: Str, call: child_tool.Call) -> Result[child_tool.Outcome, Error] {
  guard let settings = cmd.subagent else {
    return Ok(failed_call(call.session, "subagent is unavailable in this profile"))
  }
  let resuming = !call.session.is_empty()
  var child_id = call.session
  if !resuming {
    child_id = random.secure_bytes(16)?.hex()
    return Ok(failed_call("", "cannot allocate a child session")) when child_id.is_empty()
  }
  let candidates = route_fallback.candidates(settings, cmd.provider, cmd.route, cmd.url, cmd.auth_path)
  let now = time.now()
  let chosen = route_fallback.choose(workspace, candidates, now) ?? { return Ok(failed_call(child_id, f"child routes cannot be read ({.message})")) }
  var model = settings.model
  var effort = identity.effort_name(settings.effort)
  if let route = chosen.route { model = route.model; effort = route.effort }
  if !resuming {
    if let route = chosen.route {
      let opened = store.begin(cmd.home, workspace, child_id, route.provider, route.model, false) ?? { return Ok(failed_call(child_id, f"child session cannot be opened ({.message})")) }
      let _ = opened
    }
    let _ = child.create_queued(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), model, effort) ?? {
      return Ok(failed_call(child_id, f"child record cannot be created ({.message})"))
    }
  } else {
    let _ = child.begin_next(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), model, effort, child.MODE_BACKGROUND, null) ?? {
      return Ok(failed_call(child_id, .message))
    }
  }
  let record = child.load(cmd.home, child_id) ?? { return Ok(failed_call(child_id, .message)) }
  guard let current = record else { return Ok(failed_call(child_id, "child record is missing")) }
  guard let route = chosen.route else {
    let detail = chosen.detail ?? "every child route is in cooldown"
    let _ = route_fallback.write_route(cmd.home, child_id, route_fallback.RouteFields(route: null, status: child.ROUTE_EXHAUSTED, tried: [], detail: detail)) ?? { |_| () }
    let message = route_fallback.exhausted_text(detail)
    let _ = child.finish(cmd.home, child_id, current.attempts, child.STATE_FAILED, null, message)
    return Ok(failed_call(child_id, message))
  }
  let status: child.RouteStatus = if chosen.skipped.is_empty() { child.ROUTE_SELECTED } else { child.ROUTE_SKIPPED }
  let tried = [route_fallback.label_of(route)]
  let _ = route_fallback.write_route(cmd.home, child_id, route_fallback.RouteFields(route: route_fallback.target_of(route), status:, tried:, detail: chosen.detail)) ?? {
    return Ok(failed_call(child_id, f"child route cannot be recorded ({.message})"))
  }
  let job = child.ChildJob(
    v: 1, child: child_id, parent: parent_id, owner: parent_id, workspace:, prompt: call.prompt,
    attempt: current.attempts, surface: child.surface_of(cmd.mode), provider: route.provider, route: route.route,
    url: route.url, model: route.model, effort: route.effort, steps: settings.steps,
    timeout_ms: settings.timeout_ms, policy: child_policy_of(cmd.policy), permission_mode: cmd.permission_mode,
    rules: cmd.rules, system: cmd.system, tools: child_tools_for(cmd.tools), auth_path: route.auth_path, compaction: cmd.compaction,
    routes: route_fallback.remaining_after(candidates, chosen.index),
  )
  child.write_job(cmd.home, child_id, job) ?? {
    let _ = child.spawn_failed(cmd.home, child_id, current.attempts, f"child job cannot be written ({.message})")
    return Ok(failed_call(child_id, f"child job cannot be written ({.message})"))
  }
  let launched = runner.launch_child(cmd.home, child_id, workspace) ?? {
    let _ = child.spawn_failed(cmd.home, child_id, current.attempts, f"child runner could not start ({.message})")
    return Ok(failed_call(child_id, f"child runner could not start ({.message})"))
  }
  let _ = child.after_spawn(cmd.home, child_id, current.attempts, launched)
  let refreshed = child.load(cmd.home, child_id) ?? { |_| return Ok(failed_call(child_id, "child record is unreadable")) }
  let state: child.ChildState = if let found = refreshed { found.state } else { child.STATE_QUEUED }
  Ok(child_tool.ok({session: child_id, status: state, attempts: current.attempts}))
}

proc action_result(call: child_tool.Call, result: Result[child.ChildRecord, Error]) -> child_tool.Outcome {
  match result {
    Ok(record) => child_tool.ok(snapshot(call.session, record))
    Err(cause) => failed_call(call.session, cause.message)
  }
}

## Run one async subagent tool action and return its model-visible outcome.
export proc perform(cmd: identity.Ask, parent_id: Str, workspace: Str, call: child_tool.Call) -> Result[child_tool.Outcome, Error] {
  return list_children(cmd.home, workspace, parent_id) when call.action == "list"
  if call.action == "status" {
    return list_children(cmd.home, workspace, parent_id) when call.session.is_empty()
    let rec = child.status(cmd.home, call.session, parent_id, workspace)
    return Ok(action_result(call, rec))
  }
  return start_child(cmd, parent_id, workspace, call) when call.action == "start"
  if call.action == "wait" {
    var timeout_ms = 30000
    if let seconds = call.timeout_seconds { timeout_ms = seconds * 1000 }
    let waited = child.wait_for(cmd.home, call.session, parent_id, workspace, timeout_ms) ?? { return Ok(failed_call(call.session, .message)) }
    var body = snapshot(call.session, waited)
    body["timed_out"] = child.is_active(waited.state) and waited.state != child.STATE_QUESTION
    return Ok(child_tool.ok(body))
  }
  if call.action == "steer" {
    let steered = child.request_steer(cmd.home, call.session, parent_id, workspace, call.text) ?? { return Ok(failed_call(call.session, .message)) }
    let body: Map[Any] = {session: call.session, status: steered.state, steered: true, pending_steers: steered.steers.len()}
    return Ok(child_tool.ok(body))
  }
  if call.action == "answer" {
    let answered = child.answer_question(cmd.home, call.session, parent_id, workspace, call.question, call.text) ?? { return Ok(failed_call(call.session, .message)) }
    var body = snapshot(call.session, answered)
    body["answered"] = call.question
    return Ok(child_tool.ok(body))
  }
  if call.action == "cancel" {
    let stopped = child.cancel(cmd.home, call.session, parent_id, workspace) ?? { return Ok(failed_call(call.session, .message)) }
    var body = snapshot(call.session, stopped)
    body["cancelled"] = stopped.state == child.STATE_CANCELLED
    return Ok(child_tool.ok(body))
  }
  Ok(failed_call(call.session, f"unknown subagent action {call.action}"))
}
