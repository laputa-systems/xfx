##! One submission and effect loop for every presentation.

use composition.child as child_actions
use composition.hooks as pre_hooks
use composition.mcp_call
use composition.subagent as child_tool
use composition.toolbox
use config.identity
use mcp.children
use permission.rules as permission
use permission.mode as pmode
use provider.wire
use random
use session.admission
use session.child as child_session
use session.compact
use session.route_fallback
use session.store
use tools.question as question_tool
use tools.shell
use turn.classifier as classifier
use turn.exec
use turn.step

## Causes kept internally while public diagnostics expose only the phase.
export error TurnError = Session(cause: Error) | Write(cause: Error) | Provider(cause: Error) | Tool(cause: Error) | Hook(cause: Error) | Config(cause: Error) | Compaction(cause: Error)

## Terminal state of one turn.
export enum Stop { EndTurn, Cancelled, Refused, MaxTurnRequests, MaxTokens, StoppedOn }

## Result of the shared turn loop for a projection.
export type Outcome = {stop: Stop, text: Str, inputs: Int, outputs: Int, calls: List[Any], steps: Int, session: Str}

## Projection hooks shared by CLI and ACP.
export type Hooks = {
  emit: proc(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] -> Result[Unit, Error],
  decide: proc(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error],
  cancelled: proc(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool,
}

type ChildRun = {ran: Bool, failed: Str, turn: Outcome?}

## Child record context for one background child turn: steering and its question tool.
export type ChildTurn = {home: Path, id: Str, control: Path?}

proc hooks_verdict(cmd: identity.Ask, workspace: Str, session: Str, tool_name: Str, tool_input: Map[Any], tool_use_id: Str) -> Str {
  let verdict = pre_hooks.verdict(cmd.home, workspace, hook_surface(cmd.mode), session, tool_name, tool_input, tool_use_id)
  return "deny" when verdict.starts_with("deny:")
  return "ask" when verdict.starts_with("ask:")
  verdict
}

proc hook_event(cmd: identity.Ask, workspace: Str, id: Str, event: Str, fields: Map[Any]) -> pre_hooks.EventResult {
  pre_hooks.run_event(cmd.home, workspace, hook_surface(cmd.mode), id, event, fields)
}

proc hook_surface(mode: identity.Mode) -> Str {
  return "acp" when mode == .Acp
  return "interactive" when mode == .Interactive
  "ask"
}

proc emit(hooks: Hooks, control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) {
  hooks.emit(control, session, mode, event) ?? { |cause| return Err(TurnError.Hook(cause)) }
}

proc discard(state: store.Cursor?) {
  if let open = state {
    store.cursor_abort(open) ?? { |cause| return Err(TurnError.Write(cause)) }
  }
  Ok(())
}

proc stop_outcome(stop: Stop, state: store.Cursor?, inputs: Int, outputs: Int, calls: List[Any], steps: Int, session: Str, text: Str) -> Result[Outcome, Error] {
  discard(state)
  Ok(Outcome(stop:, text:, inputs:, outputs:, calls:, steps:, session:))
}

proc convert_stop(value: step.Stop) -> Stop {
  match value {
    step.EndTurn => EndTurn
    step.Cancelled => Cancelled
    step.Refused => Refused
    step.MaxTurnRequests => MaxTurnRequests
    step.MaxTokens => MaxTokens
    step.StoppedOn => StoppedOn
  }
}

proc convert_outcome(value: step.Outcome) -> Outcome {
  Outcome(stop: convert_stop(value.stop), text: value.text, inputs: value.inputs, outputs: value.outputs, calls: value.calls, steps: value.steps, session: value.session)
}

proc child_emit(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] {
  let _ = control
  let _ = session
  let _ = mode
  let _ = event
  Ok(())
}

proc child_cancelled(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool {
  guard let dir = control else { return false }
  ((dir / f"cancel-{session}").exists() ?? false) or ((dir / "signal").exists() ?? false)
}

## Hooks for a child turn: no events, ask rules deny, cancellation through the file.
export proc child_hooks() -> Hooks {
  Hooks(emit: child_emit, decide: cli_decide, cancelled: child_cancelled)
}

## Underlying failure text of a turn error for CLI, ACP and TUI diagnostics.
export proc turn_failure_text(problem: Error) -> Str {
  if let TurnError.Session {cause} = problem { return cause.message }
  if let TurnError.Write {cause} = problem { return cause.message }
  if let TurnError.Provider {cause} = problem { return cause.message }
  if let TurnError.Tool {cause} = problem { return cause.message }
  if let TurnError.Hook {cause} = problem { return cause.message }
  if let TurnError.Config {cause} = problem { return cause.message }
  if let TurnError.Compaction {cause} = problem { return cause.message }
  problem.message
}

proc child_tool_outcome(arguments: Map[Any], outcome: child_tool.Outcome) -> step.ToolOutcome {
  step.ToolOutcome(arguments, outcome.success, outcome.text)
}

proc stop_state_name(stop: Stop) -> Str {
  match stop {
    EndTurn => "completed"
    Cancelled => "cancelled"
    Refused => "refused"
    MaxTurnRequests => "step_limit"
    MaxTokens => "token_limit"
    StoppedOn => "stopped_on"
  }
}

proc stop_child_state(stop: Stop) -> child_session.ChildState {
  match stop {
    EndTurn => child_session.STATE_COMPLETED
    Cancelled => child_session.STATE_CANCELLED
    Refused => child_session.STATE_REFUSED
    MaxTurnRequests => child_session.STATE_STEP_LIMIT
    MaxTokens => child_session.STATE_TOKEN_LIMIT
    StoppedOn => child_session.STATE_STOPPED_ON
  }
}

proc child_stopped(session: Str, stop: Stop, text: Str, steps: Int) -> step.ToolOutcome {
  child_tool_outcome({}, child_tool.stopped(session, stop_state_name(stop), text, steps))
}

proc subagent_run(cmd: identity.Ask, parent_id: Str, workspace: Str, arguments: Map[Any], hooks: Hooks, control: Path?, deadline: Int?) -> Result[step.ToolOutcome, Error] {
  let call = child_tool.parse(arguments) ?? { |outcome| return Ok(child_tool_outcome(arguments, outcome)) }
  if call.action in ["list", "status", "wait", "steer", "answer", "cancel", "start"] {
    let outcome = child_actions.perform(cmd, parent_id, workspace, call) ?? { |cause| return Err(TurnError.Tool(cause)) }
    return Ok(child_tool_outcome(arguments, outcome))
  }
  guard let settings = cmd.subagent else {
    return Ok(child_tool_outcome(arguments, child_tool.failed("subagent is unavailable in this profile")))
  }
  let resume_flag = call.action == "resume"
  let child_id = if resume_flag { call.session } else { random.secure_bytes(16)?.hex() ?? "" }
  return Ok(child_tool_outcome(arguments, child_tool.failed("cannot allocate a child session"))) if child_id.is_empty()
  var child_policy = cmd.policy
  child_policy["subagent"] = "deny"
  child_policy["toolbox"] = "deny"
  let child_tools = [name for name in cmd.tools if name != "subagent" and name != "toolbox" and name != "ask_user_question"]
  let self_run = child_session.self_identity() ?? { |_| null }
  let candidates = route_fallback.candidates(settings, cmd.provider, cmd.route, cmd.url, cmd.auth_path)
  let chosen = route_fallback.choose(workspace, candidates, time.now()) ?? { return Ok(child_tool_outcome(arguments, child_tool.failed(f"child routes cannot be read ({.message})"))) }
  var attempt = 1
  var run_workspace = workspace
  var system_text = cmd.system
  var scoped: admission.Scope? = null
  guard let route = chosen.route else {
    let detail = chosen.detail ?? "every child route is in cooldown"
    if resume_flag {
      let opened = child_session.begin_next(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), settings.model, identity.effort_name(settings.effort), child_session.MODE_SYNC, self_run) ?? {
        return Ok(child_tool_outcome(arguments, child_tool.failed(.message)))
      }
      attempt = opened.attempts
    } else {
      let _ = child_session.create_sync(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), settings.model, identity.effort_name(settings.effort), self_run) ?? {
        return Ok(child_tool_outcome(arguments, child_tool.failed(f"child record cannot be created ({.message})")))
      }
    }
    let _ = route_fallback.write_route(cmd.home, child_id, route_fallback.RouteFields(route: null, status: child_session.ROUTE_EXHAUSTED, tried: [], detail: detail)) ?? { |_| () }
    let message = route_fallback.exhausted_text(detail)
    let _ = child_session.finish(cmd.home, child_id, attempt, child_session.STATE_FAILED, null, message)
    return Ok(child_tool_outcome(arguments, child_tool.failed(message)))
  }
  let via = identity.route_of_name(route.route) ?? { return Ok(child_tool_outcome(arguments, child_tool.failed(f"child route is invalid ({.message})"))) }
  let chosen_effort = identity.effort_of(route.effort) ?? { return Ok(child_tool_outcome(arguments, child_tool.failed(f"child route is invalid ({.message})"))) }
  if resume_flag {
    let loaded = child_session.load(cmd.home, child_id) ?? { return Ok(child_tool_outcome(arguments, child_tool.failed(.message))) }
    var tree = ""
    var branch = ""
    var base = ""
    var writable = []
    var limit = 0
    var proof = ""
    var stop_condition = ""
    var admitted = false
    if let existing = loaded {
      if let found_tree = existing.worktree {
        admitted = true
        tree = found_tree
        branch = existing.branch ?? ""
        base = existing.base_revision ?? ""
        writable = existing.writable_paths
        limit = existing.attempt_limit
        proof = existing.acceptance_proof
        stop_condition = existing.stop_on
      }
    }
    let opened = child_session.begin_next(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), route.model, route.effort, child_session.MODE_SYNC, self_run) ?? {
      return Ok(child_tool_outcome(arguments, child_tool.failed(.message)))
    }
    attempt = opened.attempts
    if admitted {
      let _ = admission.ensure(workspace, tree, branch, base) ?? {
        let _ = child_session.finish(cmd.home, child_id, attempt, child_session.STATE_FAILED, null, f"child worktree cannot be restored ({.message})")
        return Ok(child_tool_outcome(arguments, child_tool.failed(f"child worktree cannot be restored ({.message})")))
      }
      run_workspace = tree
      scoped = admission.Scope(worktree: tree, base_revision: base, writable_paths: writable)
      let block = admission.brief(tree, branch, base, writable, limit, proof, stop_condition)
      system_text = if cmd.system.is_empty() { block } else { f"{cmd.system}\n\n{block}" }
    }
  }
  let child_ask = identity.Ask(
    home: cmd.home, provider: route.provider, route: via, url: route.url, model: route.model, effort: chosen_effort,
    prompt: call.prompt, mode: cmd.mode, resume: if resume_flag { child_id } else { null }, save: true,
    steps: settings.steps, timeout: time.millis(settings.timeout_ms), timeout_ms: settings.timeout_ms,
    rules: cmd.rules, policy: child_policy, permission_mode: cmd.permission_mode, workspace: run_workspace, mcp_limit: 0, system: system_text,
    tools: child_tools, auth_path: route.auth_path, subagent: null, compaction: cmd.compaction,
  )
  var session_provider = route.provider
  var session_model = route.model
  if resume_flag {
    if let Ok(summary) = store.inspect(cmd.home, child_id) {
      session_provider = summary.provider
      session_model = summary.model
    }
  }
  let child_state = store.begin_cursor(cmd.home, run_workspace, child_id, session_provider, session_model, resume_flag, resume_flag) ?? {
    let _ = child_session.finish(cmd.home, child_id, attempt, child_session.STATE_FAILED, null, f"child session cannot be opened ({.message})")
    return Ok(child_tool_outcome(arguments, child_tool.failed(f"child session cannot be opened ({.message})")))
  }
  if !resume_flag {
    let _ = child_session.create_sync(cmd.home, child_id, parent_id, workspace, child_tool.clip(call.prompt), route.model, route.effort, self_run) ?? {
      return Ok(child_tool_outcome(arguments, child_tool.failed(f"child record cannot be created ({.message})")))
    }
  }
  let route_status: child_session.RouteStatus = if chosen.skipped.is_empty() { child_session.ROUTE_SELECTED } else { child_session.ROUTE_SKIPPED }
  let tried = [route_fallback.label_of(route)]
  let _ = route_fallback.write_route(cmd.home, child_id, route_fallback.RouteFields(route: route_fallback.target_of(route), status: route_status, tried:, detail: chosen.detail)) ?? {
    return Ok(child_tool_outcome(arguments, child_tool.failed(f"child route cannot be recorded ({.message})")))
  }
  let route_run = route_fallback.Run(workspace:, home: cmd.home, child: child_id, remaining: route_fallback.remaining_after(candidates, chosen.index), tried:)
  let now = time.monotonic() ?? 0
  let budget = now + settings.timeout_ms * 1000000
  var child_deadline = budget
  if let inherited = deadline {
    if inherited < child_deadline { child_deadline = inherited }
  }
  let child_host = children.Host([])
  var outcome: Result[Outcome, Error] = Err(error.failure("child turn did not run"))
  if let dir = control {
    let done = dir / f"subagent-done-{child_id}-{now}"
    let cancel_child = dir / f"cancel-{child_id}"
    let work = [0, 1].to_queue()
    var settled: Outcome? = null
    var failed = ""
    for item in work |> par-map(jobs: 2) { |index|
      if index == 0 {
        let finished = execute(child_ask, child_id, child_state, child_hooks(), child_host, control, child_deadline, route: route_run, scope: scoped)
        let _ = done.write_atomic("1")
        match finished {
          Ok(value) => Ok(ChildRun(true, "", value))
          Err(cause) => Ok(ChildRun(true, turn_failure_text(cause), null))
        }
      } else {
        loop {
          break when done.exists() ?? false
          let current = time.monotonic() ?? 0
          if hooks.cancelled(control, parent_id) or current >= child_deadline {
            let _ = cancel_child.write_atomic("1")
            break
          }
          time.sleep(20ms)
        }
        Ok(ChildRun(false, "", null))
      }
    } {
      match item {
        Ok(found) => {
          if found.ran {
            if !found.failed.is_empty() { failed = found.failed }
            if let value = found.turn { settled = value }
            break
          }
        }
        Err(cause) => { failed = turn_failure_text(cause); break }
      }
    }
    let _ = done.remove()
    let _ = cancel_child.remove()
    if !failed.is_empty() {
      outcome = Err(error.failure(failed))
    } else if let value = settled {
      outcome = Ok(value)
    }
  } else {
    outcome = execute(child_ask, child_id, child_state, child_hooks(), child_host, control, child_deadline, route: route_run, scope: scoped)
  }
  var terminal: child_session.ChildState = child_session.STATE_FAILED
  var result: child_session.ChildResult? = null
  var error_text: Str? = null
  match outcome {
    Ok(settled) => {
      terminal = stop_child_state(settled.stop)
      if settled.stop == .StoppedOn {
        error_text = if settled.text.is_empty() { "scope violation" } else { settled.text }
      } else {
        result = child_session.make_result(settled.text, settled.steps, settled.inputs, settled.outputs)
      }
    }
    Err(cause) => {
      let _ = store.cursor_abort(child_state)
      error_text = turn_failure_text(cause)
    }
  }
  let _ = child_session.finish(cmd.home, child_id, attempt, terminal, result, error_text)
  match outcome {
    Ok(settled) => {
      if settled.stop == EndTurn {
        return Ok(child_tool_outcome(arguments, child_tool.completed(child_id, settled.text, settled.steps, settled.inputs, settled.outputs)))
      }
      Ok(child_stopped(child_id, settled.stop, settled.text, settled.steps))
    }
    Err(cause) => Ok(child_tool_outcome(arguments, child_tool.failed(f"child turn failed ({turn_failure_text(cause)})")))
  }
}

# The partial assistant text of the last provider request recorded in an interactive turn's progress file.
proc last_step_text(progress: Path?) -> Str {
  guard let file = progress else { return "" }
  let raw = file.read_text() ?? ""
  var text = ""
  for line in raw.split("\n") {
    continue when line.is_empty()
    if let Ok(value) = json.decode(line) {
      if let Ok(fields) = value.require(Map[Any]) {
        let kind = (fields.get("op") ?? "").require(Str) ?? ""
        if kind == "start" { text = "" }
        if kind == "delta" { text += (fields.get("text") ?? "").require(Str) ?? "" }
      }
    }
  }
  text
}

# FX's user steering envelope (src/core/agent/runtime/execution_memory.zig steeringMessage).
proc steering_message(text: Str) -> Str {
  f"<user_steering>\nApply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine obstacle prevents progress.\n\n{text}\n</user_steering>"
}

## One submission and effect loop. A child turn adds its question schema, drains steering
## notes at each submission boundary and handles the child-only question tool.
export proc execute(cmd: identity.Ask, id: Str, state: store.Cursor?, hooks: Hooks, host: children.Host, control: Path?, deadline: Int?, extra: List[Any] = [], child_turn: ChildTurn? = null, route: route_fallback.Run? = null, scope: admission.Scope? = null) -> Result[Outcome, Error] {
  var live = state
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  let tui = cmd.mode == .Interactive
  # Interactive progress records share the turn's event stream so their order with the turn's
  # own events is the append order the projection reads.
  let progress: Path? = if control != null and tui { control / "events.jsonl" } else { null }
  let steer_file: Path? = if control != null and tui { control / "steer" } else { null }
  let retry_limit = if tui { 2 } else { 0 }
  var route_run = route
  let workspace = if cmd.workspace.is_empty() { f"{fs.cwd()?.resolve()?}" } else { cmd.workspace }
  let menu = toolbox.system_text(host, cmd.policy, cmd.tools, cmd.permission_mode)
  let system = if menu.is_empty() { cmd.system } else if cmd.system.is_empty() { menu } else { f"{cmd.system}\n{menu}" }
  let schemas = [@children.schemas(host), @extra]
  let config = step.config_of(cmd, id, workspace, schemas, system) ?? { |cause| return Err(TurnError.Config(cause)) }
  var history = []
  var compaction_inputs = 0
  var compaction_outputs = 0
  var compaction_rounds: List[compact.Outcome] = []
  let cancel_file: Path? = if control != null { control / f"cancel-{id}" } else { null }
  let global_cancel: Path? = if control != null { control / "signal" } else { null }
  if let open = live {
    let committed = store.cursor_committed(open) ?? { |cause| return Err(TurnError.Session(cause)) }
    history = committed.history
    if cmd.compaction.auto and !history.is_empty() {
      match compact.auto_before_turn(cmd, id, workspace, history, system, cmd.prompt, cancel_file, global_cancel, deadline, cursor: open) {
        Ok(value) => {
          history = value.history
          compaction_inputs = value.inputs
          compaction_outputs = value.outputs
          compaction_rounds = value.rounds
          if let advanced = value.cursor { live = advanced }
        }
        Err(cause) => {
          if interactive and (cause is wire.StreamError.Interrupted or cause is Timeout) {
            return stop_outcome(.Cancelled, live, 0, 0, [], 0, id, "")
          }
          return Err(TurnError.Compaction(cause))
        }
      }
    }
  }
  emit(hooks, control, id, cmd.mode, {kind: "turn_start", session_id: id, model: cmd.model, provider: cmd.provider})
  for round in compaction_rounds {
    emit(hooks, control, id, cmd.mode, {kind: "compacted", count: round.summarized})
  }
  # SessionStart hooks run for their side effects and added context; a block is ignored.
  let session = hook_event(cmd, workspace, id, "SessionStart", {source: "startup"})
  if session.context != "" {
    history += [{role: "user", content: f"[SessionStart hook: {session.context}]"}]
  }
  var current = step.begin(config, history, cmd.prompt) ?? { |cause| return Err(TurnError.Config(cause)) }
  if !compaction_rounds.is_empty() {
    current = {...current, inputs: compaction_inputs, outputs: compaction_outputs}
  }
  let prompt_hook = hook_event(cmd, workspace, id, "UserPromptSubmit", {prompt: cmd.prompt})
  if prompt_hook.block != "" {
    return Err(TurnError.Hook(error.failure(f"a UserPromptSubmit hook blocked the prompt: {prompt_hook.block}")))
  }
  if prompt_hook.context != "" {
    current = {...current, messages: [@current.messages, {role: "user", content: f"[UserPromptSubmit hook: {prompt_hook.context}]"}]}
  }
  var stop_blocked = false
  var announced: List[Str] = []
  loop {
    if hooks.cancelled(control, id) {
      return stop_outcome(.Cancelled, live, current.inputs, current.outputs, current.calls, current.step, id, "")
    }
    if let turn = child_turn {
      if current.phase == .NeedSubmit and current.inflight == null {
        let notes = child_session.drain_steer(turn.home, turn.id) ?? { |cause| return Err(TurnError.Tool(cause)) }
        for note in notes {
          current = {...current, messages: [@current.messages, {role: "user", content: f"Steering note from parent: {note.text}"}]}
        }
      }
    }
    let advanced = step.advance(current) ?? { |cause| return Err(TurnError.Tool(cause)) }
    current = advanced.state
    let action = advanced.action
    match action {
      step.Permission(request) => {
        if request.call_id not in announced {
          emit(hooks, control, id, cmd.mode, {kind: "tool_start", call_id: request.call_id, name: request.tool_name, arguments: request.arguments, tool_kind: request.tool_kind})
          announced += [request.call_id]
        }
        var path_arg: Str? = null
        if !request.path.is_empty() { path_arg = request.path }
        # Auto mode asks the provider's safety review first; only an explicit `clear` runs the
        # action without the approval prompt, and any failure falls back to asking the person.
        let reviewed = tui and cmd.permission_mode == .Auto and request.key not in ["read", "edit", "question"]
        var raw_decision: permission.Decision = .Ask
        if reviewed and classifier.review(current.config, request, cancel_file, deadline, global_cancel) == "clear" {
          raw_decision = .Allow
        } else {
          raw_decision = hooks.decide(control, id, config.policy, interactive, deadline, request.key, path_arg, request.raw_input, request.tool_name, request.tool_kind) ?? { |cause| return Err(TurnError.Hook(cause)) }
        }
        var adjusted = raw_decision
        let hook_verdict = hooks_verdict(cmd, workspace, id, request.tool_name, request.raw_input, request.call_id)
        if hook_verdict == "deny" { adjusted = .Deny }
        if hook_verdict == "allow" and raw_decision == .Ask { adjusted = .Allow }
        if hook_verdict == "ask" { adjusted = .Deny }
        let decision: permission.Decision = if adjusted == .Ask { .Deny } else { adjusted }
        current = step.resolve_permission(current, request.id, decision) ?? { |cause| return Err(TurnError.Tool(cause)) }
      }
      step.Submit(effect) => {
        if let open = live {
          match store.cursor_pending(open, current.messages) {
            Ok(next) => { live = next }
            Err(cause) => { return Err(TurnError.Write(cause)) }
          }
        }
        let outcome = exec.run_submit(effect, cancel_file, deadline, global_cancel, progress, retry_limit)
        var finding = step.Rejected("")
        match outcome {
          Ok(value) => { finding = value }
          Err(cause) => {
            # A steer request supersedes the in-flight provider request inside the same turn: the
            # partial reply and the user's update join the conversation and the turn resubmits.
            if let steer_path = steer_file {
              if (steer_path.exists() ?? false) and (cause is wire.StreamError.Interrupted or cause is Timeout) {
                let steer_text = (steer_path.read_text() ?? "").trim()
                let _ = steer_path.remove()
                if !steer_text.is_empty() {
                  let partial = last_step_text(progress)
                  var messages = current.messages
                  if !partial.is_empty() { messages += [{role: "assistant", content: partial}] }
                  messages += [{role: "user", content: steering_message(steer_text)}]
                  current = {...current, messages: messages, phase: .NeedSubmit, inflight: null, stop: null, text: "", step: current.step + 1}
                  if let open = live {
                    match store.cursor_pending(open, current.messages) {
                      Ok(next) => { live = next }
                      Err(problem) => { return Err(TurnError.Write(problem)) }
                    }
                  }
                  continue
                }
              }
            }
            if let running = route_run {
              let now = time.now()
              let label = route_fallback.label_parts(current.config.provider, current.config.model, current.config.effort)
              let route_target = child_session.RouteTarget(provider: current.config.provider, model: current.config.model, effort: current.config.effort)
              if let recognized = route_fallback.refusal(cause.message, now) {
                let _ = route_fallback.record_refusal(running.workspace, current.config.provider, current.config.model, recognized, now) ?? { |problem| return Err(TurnError.Provider(problem)) }
                let detail = route_fallback.refusal_detail(label, cause.message)
                let trail = [@running.trail, detail]
                # A route may only be switched before any tool effect is committed in this attempt.
                if current.calls.is_empty() and current.seen.is_empty() and current.step == 0 {
                  let picked = route_fallback.choose(running.workspace, running.remaining, now) ?? { |problem| return Err(TurnError.Provider(problem)) }
                  var next_trail = trail
                  if let skipped = picked.detail { next_trail = [@trail, f"skipped {skipped}"] }
                  if let next = picked.route {
                    let next_tried = [@running.tried, route_fallback.label_of(next)]
                    let combined = next_trail.join("; ")
                    let _ = route_fallback.write_route(running.home, running.child, route_fallback.RouteFields(route: route_fallback.target_of(next), status: child_session.ROUTE_FALLBACK, tried: next_tried, detail: route_fallback.clip_detail(combined))) ?? { |problem| return Err(TurnError.Provider(problem)) }
                    current = {...current, config: {...current.config, provider: next.provider, route: next.route, url: next.url, model: next.model, effort: next.effort, auth_path: next.auth_path}, inflight: null}
                    route_run = route_fallback.Run(workspace: running.workspace, home: running.home, child: running.child, remaining: route_fallback.remaining_after(running.remaining, picked.index), tried: next_tried, trail: next_trail)
                    continue
                  }
                  let combined = next_trail.join("; ")
                  let message = route_fallback.exhausted_text(combined)
                  let _ = route_fallback.write_route(running.home, running.child, route_fallback.RouteFields(route: route_target, status: child_session.ROUTE_EXHAUSTED, tried: running.tried, detail: route_fallback.clip_detail(combined))) ?? { |_| () }
                  return Err(TurnError.Provider(error.failure(message)))
                }
                return Err(TurnError.Provider(cause))
              }
              return Err(TurnError.Provider(cause))
            }
            if interactive {
              let stop: Stop = if cause is wire.StreamError.Interrupted or cause is Timeout { Cancelled } else { Refused }
              if cmd.mode == .Acp and rx"^(subscription route rejected \([0-9]{3}\)(: [A-Za-z0-9_.-]{1,64})?|provider response failed: [A-Za-z0-9_.-]{1,64}|provider stream error: [A-Za-z0-9_.-]{1,64})$".matches(cause.message) {
                eprint f"xfx acp: provider stop: {cause.message}"
                io.flush_stderr()
              }
              return stop_outcome(stop, live, current.inputs, current.outputs, current.calls, current.step, id, "")
            }
            return Err(TurnError.Provider(cause))
          }
        }
        var settled_reply: Map[Any]? = null
        if finding is step.Applied(_) {
          match finding {
            step.Applied(value) => {
              if let Ok(reply) = value.require(step.Reply) {
                let event: Map[Any] = {kind: "step", text: reply.text, inputs: reply.inputs, outputs: reply.outputs, calls: reply.calls.len(), limited: reply.limited}
                settled_reply = event
              }
            }
            else => {}
          }
        }
        current = step.settle(current, effect.id, finding) ?? { |cause| return Err(TurnError.Tool(cause)) }
        if let event = settled_reply {
          emit(hooks, control, id, cmd.mode, event)
        }
      }
      step.Tool(effect) => {
        let call_id = effect.payload.get("call_id")?.require(Str)?
        let name = effect.payload.get("name")?.require(Str)?
        let tool_kind = effect.payload.get("tool_kind")?.require(Str)?
        var arguments: Map[Any] = {}
        if let Ok(found) = (effect.payload.get("parsed") ?? null).require(Map[Any]) { arguments = found }
        if call_id not in announced {
          emit(hooks, control, id, cmd.mode, {kind: "tool_start", call_id: call_id, name: name, arguments: arguments, tool_kind: tool_kind})
          announced += [call_id]
        }
        if let open = live {
          match store.cursor_effect(open, current.messages) {
            Ok(next) => { live = next }
            Err(cause) => { return Err(TurnError.Write(cause)) }
          }
        }
        if hooks.cancelled(control, id) {
          return stop_outcome(.Cancelled, live, current.inputs, current.outputs, current.calls, current.step, id, "")
        }
        var runnable = effect
        if let Ok(decision_value) = (effect.payload.get("decision") ?? null).require(Str) {
          if decision_value == "allow" {
            let tool_verdict = hooks_verdict(cmd, workspace, id, name, arguments, call_id)
            if tool_verdict == "deny" { runnable = {...effect, payload: effect.payload.set("decision", "deny").set("reason", "hook_denied")} }
            if tool_verdict == "ask" { runnable = {...effect, payload: effect.payload.set("decision", "deny").set("reason", "hook_ask")} }
          }
        }
        let bridge = if name == "shell" or name == "toolbox" { mcp_call.open(host, cmd.policy, cmd.permission_mode) ?? { |_| null } } else { null }
        let allowed = ((runnable.payload.get("decision") ?? null).require(Str) ?? "") == "allow"
        let allowed_subagent = name == "subagent" and allowed
        let allowed_question = name == "question" and allowed
        let asked_question = name == "ask_user_question" and allowed
        var tool_outcome = step.ToolOutcome(arguments, false, "")
        if allowed_subagent {
          tool_outcome = subagent_run(cmd, id, workspace, arguments, hooks, control, deadline) ?? { |cause| return Err(TurnError.Tool(cause)) }
        } else if asked_question {
          let raw_arguments = effect.payload.get("arguments")?.require(Str)?
          let answered = question_tool.perform(call_id, name, raw_arguments, control, deadline) ?? { |cause| return Err(TurnError.Tool(cause)) }
          tool_outcome = step.ToolOutcome(arguments: answered.arguments, success: answered.success, text: answered.text)
        } else if allowed_question {
          if let turn = child_turn {
            tool_outcome = child_session.ask_parent(turn.home, turn.id, turn.control, deadline, arguments) ?? { |cause| return Err(TurnError.Tool(cause)) }
          }
        } else {
          tool_outcome = exec.run_tool(runnable, host, shell.Cancel(cancel: cancel_file, deadline:, global_cancel:), bridge, scope) ?? { |cause| return Err(TurnError.Tool(cause)) }
        }
        if let live = bridge { mcp_call.close(live) }
        let status = if tool_outcome.success { "completed" } else { "error" }
        let post = hook_event(cmd, workspace, id, "PostToolUse", {
          tool_name: name, tool_input: arguments, tool_use_id: call_id,
          tool_response: {text: tool_outcome.text, success: tool_outcome.success},
        })
        let post_note = if post.block != "" { post.block } else { post.context }
        var settled_outcome = tool_outcome
        if post_note != "" {
          settled_outcome = {...tool_outcome, text: f"{tool_outcome.text}\n[PostToolUse hook: {post_note}]"}
        }
        emit(hooks, control, id, cmd.mode, {kind: "tool_end", call_id: call_id, name: name, status: status, text: tool_outcome.text})
        current = step.settle(current, effect.id, .Applied(settled_outcome)) ?? { |cause| return Err(TurnError.Tool(cause)) }
        if let scoped = scope {
          let tree = admission.check_tree(scoped) ?? { |cause| return Err(TurnError.Tool(cause)) }
          if !tree.out_of_scope.is_empty() {
            admission.restore(scoped, tree.out_of_scope) ?? { |cause| return Err(TurnError.Tool(cause)) }
            let message = admission.violation_text(scoped, tree.out_of_scope)
            return stop_outcome(.StoppedOn, live, current.inputs, current.outputs, current.calls, current.step, id, message)
          }
        }
      }
      step.Finish(final) => {
        let outcome = convert_outcome(final)
        if outcome.stop == .EndTurn {
          let stop = hook_event(cmd, workspace, id, "Stop", {
            stop_hook_active: stop_blocked, last_assistant_message: outcome.text,
            usage: {input_tokens: outcome.inputs, output_tokens: outcome.outputs, total_tokens: outcome.inputs + outcome.outputs},
          })
          let stop_reason = if stop.block != "" { stop.block } else { stop.context }
          if stop_reason != "" {
            stop_blocked = true
            current = {
              ...current,
              messages: [@current.messages, {role: "user", content: f"[Stop hook: {stop_reason}]"}],
              stop: null, text: "", phase: .NeedSubmit,
            }
            continue
          }
          if let open = live {
            match store.cursor_finish(open, current.messages, current.usage) {
              Ok(next) => { live = next }
              Err(cause) => { return Err(TurnError.Write(cause)) }
            }
          }
          emit(hooks, control, id, cmd.mode, {kind: "message", text: outcome.text})
        } else {
          if let open = live {
            if let Err(cause) = store.cursor_abort(open) { return Err(TurnError.Write(cause)) }
          }
          if !outcome.text.is_empty() {
            emit(hooks, control, id, cmd.mode, {kind: "message", text: outcome.text})
          }
        }
        return Ok(outcome)
      }
    }
  }
}

proc cli_emit(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] {
  let _ = control
  let _ = session
  guard mode == .Events else { return Ok(()) }
  let kind = event.get("kind")?.require(Str)?
  if kind == "turn_start" {
    let row: Map[Any] = {type: "turn_start", session_id: event.get("session_id") ?? "", model: event.get("model") ?? "", provider: event.get("provider") ?? ""}
    print (json.encode(row)?)
  } else if kind == "tool_start" {
    let row: Map[Any] = {type: "tool_start", call_id: event.get("call_id") ?? "", name: event.get("name") ?? ""}
    print (json.encode(row)?)
  } else if kind == "tool_end" {
    let row: Map[Any] = {type: "tool_end", call_id: event.get("call_id") ?? "", name: event.get("name") ?? "", status: event.get("status") ?? ""}
    print (json.encode(row)?)
  }
  Ok(())
}

proc cli_decide(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error] {
  let _ = control
  let _ = session
  let _ = interactive
  let _ = deadline
  let _ = raw_input
  let _ = tool_name
  let _ = tool_kind
  let rule = permission.decide(policy, key, path)
  return Ok(.Deny) when rule == .Ask or rule == .Stop or rule == .Cancel
  Ok(rule)
}

proc cli_cancelled(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool {
  let _ = control
  let _ = session
  false
}

## Hooks used by the headless CLI projection.
export proc cli_hooks() -> Hooks {
  Hooks(emit: cli_emit, decide: cli_decide, cancelled: cli_cancelled)
}

proc cli_print(cmd: identity.Ask, id: Str, outcome: Outcome) {
  if outcome.stop == .MaxTurnRequests { fail "step limit" }
  if outcome.stop != .EndTurn { fail "incomplete turn" }
  let usage = {input_tokens: outcome.inputs, output_tokens: outcome.outputs}
  if cmd.mode == .Text {
    print $outcome.text
  } else if cmd.mode == .Json {
    let receipt = {output: outcome.text, final_output: outcome.text, exit_code: 0, model: cmd.model, session_id: id, steps: outcome.steps, usage: usage, tool_calls: outcome.calls}
    print (json.encode(receipt)?)
  } else if cmd.mode == .Events {
    let row: Map[Any] = {type: "result", output: outcome.text, final_output: outcome.text, exit_code: 0, model: cmd.model, session_id: id, steps: outcome.steps, usage: usage, tool_calls: outcome.calls}
    print (json.encode(row)?)
  }
}

proc p_configured(cmd: identity.Ask, workspace: Str) -> Result[List[children.Server], Error] {
  let servers = children.configured(cmd.home, workspace) ?? { |cause| return Err(TurnError.Config(cause)) }
  children.bounded(servers, cmd.mcp_limit) ?? { |cause| return Err(TurnError.Config(cause)) }
  Ok(servers)
}

proc p_execute(cmd: identity.Ask, id: Str, state: store.Cursor?, hooks: Hooks, servers: List[children.Server], control: Path?, deadline: Int?) -> Result[Outcome, Error] {
  let host = children.prepare(servers, cmd.mcp_limit) ?? { |cause| return Err(TurnError.Config(cause)) }
  defer { children.close(host) }
  execute(cmd, id, state, hooks, host, control, deadline)
}

## Hold the exclusive writer through all provider and tool effects for one CLI command.
export proc run_turn(cmd: identity.Ask) {
  let id = cmd.resume ?? random.secure_bytes(16)?.hex()
  fail "invalid session identity" unless rx"^[0-9a-f]{32}$".matches(id)
  let workspace = if cmd.workspace.is_empty() { f"{fs.cwd()?.resolve()?}" } else { cmd.workspace }
  let servers = p_configured(cmd, workspace)?
  let hooks = cli_hooks()
  if cmd.save {
    let _writer = fs.lock(cmd.home / f"writer-{id}.lock", nonblocking: true, mode: 0o600) ?? { |cause| return Err(TurnError.Session(cause)) }
    let state = store.begin_cursor(cmd.home, workspace, id, cmd.provider, cmd.model, cmd.resume != null) ?? { |cause| return Err(TurnError.Session(cause)) }
    let outer = within cmd.timeout { p_execute(cmd, id, state, hooks, servers, null, null) } ?? { |cause| return Err(cause) }
    let settled = outer ?? { |cause| return Err(cause) }
    cli_print(cmd, id, settled)
  } else {
    let outer = within cmd.timeout { p_execute(cmd, id, null, hooks, servers, null, null) } ?? { |cause| return Err(cause) }
    let settled = outer ?? { |cause| return Err(cause) }
    cli_print(cmd, id, settled)
  }
  Ok(())
}

## Run one saved session turn for an ACP prompt with cancellation and a deadline.
export proc session_turn(cmd: identity.Ask, hooks: Hooks, servers: List[children.Server], control: Path, deadline: Int?) -> Result[Outcome, Error] {
  guard let id = cmd.resume else { fail "missing session" }
  fail "invalid session identity" unless rx"^[0-9a-f]{32}$".matches(id)
  children.bounded(servers, cmd.mcp_limit) ?? { |cause| return Err(TurnError.Config(cause)) }
  let _writer = fs.lock(cmd.home / f"writer-{id}.lock", nonblocking: true, mode: 0o600) ?? { |cause| return Err(TurnError.Session(cause)) }
  let workspace = if cmd.workspace.is_empty() { f"{fs.cwd()?.resolve()?}" } else { cmd.workspace }
  let state = store.begin_cursor(cmd.home, workspace, id, cmd.provider, cmd.model, true, true) ?? { |cause| return Err(TurnError.Session(cause)) }
  let outer = within cmd.timeout { p_execute(cmd, id, state, hooks, servers, control, deadline) }
  match outer {
    Ok(inner) => inner
    Err(cause) => {
      if cause is Timeout {
        let _ = store.abort_id(cmd.home, id)
        return Ok(Outcome(stop: .Cancelled, text: "", inputs: 0, outputs: 0, calls: [], steps: 0, session: id))
      }
      Err(cause)
    }
  }
}
