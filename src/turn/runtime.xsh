##! One submission and effect loop for every presentation.

use composition.hooks as pre_hooks
use composition.mcp_call
use composition.toolbox
use config.identity
use mcp.children
use permission.rules as permission
use provider.wire
use session.store
use tools.shell
use turn.exec
use turn.step

## Causes kept internally while public diagnostics expose only the phase.
export error TurnError = Session(cause: Error) | Write(cause: Error) | Provider(cause: Error) | Tool(cause: Error) | Hook(cause: Error) | Config(cause: Error)

## Terminal state of one turn.
export enum Stop { EndTurn, Cancelled, Refused, MaxTurnRequests, MaxTokens }

## Result of the shared turn loop for a projection.
export type Outcome = {stop: Stop, text: Str, inputs: Int, outputs: Int, calls: List[Any], steps: Int, session: Str}

## Projection hooks shared by CLI and ACP.
export type Hooks = {
  emit: proc(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] -> Result[Unit, Error],
  decide: proc(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error],
  cancelled: proc(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool,
}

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

proc discard(state: store.Store?) {
  if state != null {
    store.abort(state) ?? { |cause| return Err(TurnError.Write(cause)) }
  }
  Ok(())
}

proc stop_outcome(stop: Stop, state: store.Store?, inputs: Int, outputs: Int, calls: List[Any], steps: Int, session: Str, text: Str) -> Result[Outcome, Error] {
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
  }
}

proc convert_outcome(value: step.Outcome) -> Outcome {
  Outcome(stop: convert_stop(value.stop), text: value.text, inputs: value.inputs, outputs: value.outputs, calls: value.calls, steps: value.steps, session: value.session)
}

proc execute(cmd: identity.Ask, id: Str, state: store.Store?, hooks: Hooks, host: children.Host, control: Path?, deadline: Int?) -> Result[Outcome, Error] {
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  let workspace = if cmd.workspace.is_empty() { f"{fs.cwd()?.resolve()?}" } else { cmd.workspace }
  let menu = toolbox.system_text(host, cmd.policy, cmd.tools)
  let system = if menu.is_empty() { cmd.system } else if cmd.system.is_empty() { menu } else { f"{cmd.system}\n{menu}" }
  let config = step.config_of(cmd, id, workspace, children.schemas(host), system) ?? { |cause| return Err(TurnError.Config(cause)) }
  var history: List[Any] = []
  if state != null {
    history = store.history(state) ?? { |cause| return Err(TurnError.Session(cause)) }
  }
  emit(hooks, control, id, cmd.mode, {kind: "turn_start", session_id: id, model: cmd.model, provider: cmd.provider})
  # SessionStart hooks run for their side effects and added context; a block is ignored.
  let session = hook_event(cmd, workspace, id, "SessionStart", {source: "startup"})
  if session.context != "" {
    history += [{role: "user", content: f"[SessionStart hook: {session.context}]"}]
  }
  var current = step.begin(config, history, cmd.prompt) ?? { |cause| return Err(TurnError.Config(cause)) }
  let prompt_hook = hook_event(cmd, workspace, id, "UserPromptSubmit", {prompt: cmd.prompt})
  if prompt_hook.block != "" {
    return Err(TurnError.Hook(error.failure(f"a UserPromptSubmit hook blocked the prompt: {prompt_hook.block}")))
  }
  if prompt_hook.context != "" {
    current = {...current, messages: [@current.messages, {role: "user", content: f"[UserPromptSubmit hook: {prompt_hook.context}]"}]}
  }
  var stop_blocked = false
  let cancel_file: Path? = if control != null { control / f"cancel-{id}" } else { null }
  let global_cancel: Path? = if control != null { control / "signal" } else { null }
  var announced: List[Str] = []
  loop {
    if hooks.cancelled(control, id) {
      return stop_outcome(.Cancelled, state, current.inputs, current.outputs, current.calls, current.step, id, "")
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
        let raw_decision = hooks.decide(control, id, config.policy, interactive, deadline, request.key, path_arg, request.raw_input, request.tool_name, request.tool_kind) ?? { |cause| return Err(TurnError.Hook(cause)) }
        var adjusted = raw_decision
        let hook_verdict = hooks_verdict(cmd, workspace, id, request.tool_name, request.raw_input, request.call_id)
        if hook_verdict == "deny" { adjusted = .Deny }
        if hook_verdict == "allow" and raw_decision == .Ask { adjusted = .Allow }
        if hook_verdict == "ask" { adjusted = .Deny }
        let decision: permission.Decision = if adjusted == .Ask { .Deny } else { adjusted }
        current = step.resolve_permission(current, request.id, decision) ?? { |cause| return Err(TurnError.Tool(cause)) }
      }
      step.Submit(effect) => {
        if state != null {
          if let Err(cause) = store.pending(state, current.messages) { return Err(TurnError.Write(cause)) }
        }
        let outcome = exec.run_submit(effect, cancel_file, deadline, global_cancel)
        var finding = step.Rejected("")
        match outcome {
          Ok(value) => { finding = value }
          Err(cause) => {
            if interactive {
              let stop: Stop = if cause is wire.StreamError.Interrupted or cause is Timeout { Cancelled } else { Refused }
              if cmd.mode == .Acp and rx"^(subscription route rejected \([0-9]{3}\)(: [A-Za-z0-9_.-]{1,64})?|provider response failed: [A-Za-z0-9_.-]{1,64}|provider stream error: [A-Za-z0-9_.-]{1,64})$".matches(cause.message) {
                eprint f"xfx acp: provider stop: {cause.message}"
                io.flush_stderr()
              }
              return stop_outcome(stop, state, current.inputs, current.outputs, current.calls, current.step, id, "")
            }
            return Err(TurnError.Provider(cause))
          }
        }
        current = step.settle(current, effect.id, finding) ?? { |cause| return Err(TurnError.Tool(cause)) }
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
        if state != null {
          if let Err(cause) = store.effect(state, current.messages) { return Err(TurnError.Write(cause)) }
        }
        if hooks.cancelled(control, id) {
          return stop_outcome(.Cancelled, state, current.inputs, current.outputs, current.calls, current.step, id, "")
        }
        var runnable = effect
        if let Ok(decision_value) = (effect.payload.get("decision") ?? null).require(Str) {
          if decision_value == "allow" {
            let tool_verdict = hooks_verdict(cmd, workspace, id, name, arguments, call_id)
            if tool_verdict == "deny" { runnable = {...effect, payload: effect.payload.set("decision", "deny").set("reason", "hook_denied")} }
            if tool_verdict == "ask" { runnable = {...effect, payload: effect.payload.set("decision", "deny").set("reason", "hook_ask")} }
          }
        }
        let bridge = if name == "shell" or name == "toolbox" { mcp_call.open(host, cmd.policy) ?? { |_| null } } else { null }
        let tool_outcome = exec.run_tool(runnable, host, shell.Cancel(cancel: cancel_file, deadline:, global_cancel:), bridge) ?? { |cause| return Err(TurnError.Tool(cause)) }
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
      }
      step.Finish(final) => {
        let outcome = convert_outcome(final)
        if outcome.stop == .EndTurn {
          let stop = hook_event(cmd, workspace, id, "Stop", {
            stop_hook_active: stop_blocked, last_assistant_message: outcome.text,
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
          if state != null {
            if let Err(cause) = store.finish(state, current.messages, current.usage) { return Err(TurnError.Write(cause)) }
          }
          emit(hooks, control, id, cmd.mode, {kind: "message", text: outcome.text})
        } else {
          if state != null {
            if let Err(cause) = store.abort(state) { return Err(TurnError.Write(cause)) }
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

proc p_execute(cmd: identity.Ask, id: Str, state: store.Store?, hooks: Hooks, servers: List[children.Server], control: Path?, deadline: Int?) -> Result[Outcome, Error] {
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
    let state = store.begin(cmd.home, workspace, id, cmd.provider, cmd.model, cmd.resume != null) ?? { |cause| return Err(TurnError.Session(cause)) }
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
  let state = store.begin(cmd.home, workspace, id, cmd.provider, cmd.model, true, true) ?? { |cause| return Err(TurnError.Session(cause)) }
  let outer = within cmd.timeout { p_execute(cmd, id, state, hooks, servers, control, deadline) }
  match outer {
    Ok(inner) => inner
    Err(cause) => {
      return stop_outcome(.Cancelled, state, 0, 0, [], 0, id, "") when cause is Timeout
      Err(cause)
    }
  }
}
