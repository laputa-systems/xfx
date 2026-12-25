##! One submission and effect loop for every presentation.

use bytes
use config.identity
use mcp.children
use permission.rules as permission
use provider.client
use provider.wire
use session.store
use time
use tools.edit
use tools.read
use tools.shell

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

type ParsedArgs = {map: Map[Any], valid_json: Bool, is_object: Bool}
type ToolStep = {call: Map[Any], message: Map[Any], stop: Stop?}

proc parse_arguments(raw: Str) -> ParsedArgs {
  if let Ok(value) = json.decode(raw) {
    if let Ok(fields) = value.require(Map[Any]) {
      ParsedArgs(map: fields, valid_json: true, is_object: true)
    } else {
      ParsedArgs(map: {}, valid_json: true, is_object: false)
    }
  } else {
    ParsedArgs(map: {}, valid_json: false, is_object: false)
  }
}

proc failure_text(kind: Str, reason: Str, message: Str, tool_name: Str) -> Str {
  json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: tool_name}}) ?? "{}"
}

proc denial_text(tool_name: Str) -> Str {
  json.encode({error: {type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: tool_name}}) ?? "{}"
}

proc result_record(text: Str) -> Map[Any] {
  {text: text, bytes: text.byte_len(), truncated: false}
}

proc emit(hooks: Hooks, control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) {
  hooks.emit(control, session, mode, event) ?? { |cause| return Err(TurnError.Hook(cause)) }
}

proc decide_tool(hooks: Hooks, control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) -> Result[permission.Decision, Error] {
  hooks.decide(control, session, policy, interactive, deadline, key, path, raw_input, tool_name, tool_kind) ?? { |cause| return Err(TurnError.Hook(cause)) }
}

proc decision_input(candidate: Str?) -> Map[Any] {
  if let path = candidate { return {path: path} }
  {}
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

proc read_candidate(fields: Map[Any]) -> Str? {
  return null when "path" not in fields
  let raw = fields.get("path") ?? null
  if let Ok(value) = raw.require(Str) {
    if permission.valid_path(value) { value } else { null }
  } else {
    null
  }
}

proc run_read(tool: wire.Tool, cmd: identity.Ask, session: Str, hooks: Hooks, control: Path?, deadline: Int?, parsed: ParsedArgs) -> Result[ToolStep, Error] {
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  emit(hooks, control, session, cmd.mode, {kind: "tool_start", call_id: tool.id, name: tool.function.name, arguments: parsed.map, tool_kind: "read"})
  let candidate = read_candidate(parsed.map)
  let decision = decide_tool(hooks, control, session, cmd.policy, interactive, deadline, "read", candidate, decision_input(candidate), "read_file", "read")?
  if decision == .Stop or decision == .Cancel {
    let stop: Stop = if decision == .Cancel { .Cancelled } else { .Refused }
    if hooks.cancelled(control, session) { return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled)) }
    return Ok(ToolStep(call: {}, message: {}, stop:))
  }
  if hooks.cancelled(control, session) {
    return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled))
  }
  let rules = cmd.rules
  var scope = rules
  if decision == .Allow and !rules.workspace {
    if let approved = candidate {
      scope = permission.Scope(false, [@rules.paths, approved])
    }
  }
  let call = read.perform(tool.id, tool.function.name, tool.function.arguments, scope) ?? { |cause| return Err(TurnError.Tool(cause)) }
  let status = if call.success { "completed" } else { "error" }
  emit(hooks, control, session, cmd.mode, {kind: "tool_end", call_id: tool.id, name: tool.function.name, status: status, text: call.result.text})
  let projected: Map[Any] = {name: call.name, call_id: call.call_id, arguments: call.arguments, result: call.result, status: if call.success { "success" } else { "error" }}
  let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: call.result.text}
  Ok(ToolStep(call: projected, message:, stop: null))
}

proc tool_error_step(tool: wire.Tool, session: Str, hooks: Hooks, control: Path?, mode: identity.Mode, name: Str, text: Str, arguments: Map[Any]) -> Result[ToolStep, Error] {
  emit(hooks, control, session, mode, {kind: "tool_end", call_id: tool.id, name: name, status: "error", text: text})
  let status_bytes = bytes.from_text(text).len()
  let call: Map[Any] = {name: name, call_id: tool.id, arguments: arguments, result: {text: text, bytes: status_bytes, truncated: false}, status: "error"}
  let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: text}
  Ok(ToolStep(call:, message:, stop: null))
}

proc run_edit(tool: wire.Tool, cmd: identity.Ask, session: Str, hooks: Hooks, control: Path?, deadline: Int?, parsed: ParsedArgs) -> Result[ToolStep, Error] {
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  let name = tool.function.name
  emit(hooks, control, session, cmd.mode, {kind: "tool_start", call_id: tool.id, name: name, arguments: parsed.map, tool_kind: "edit"})
  if !parsed.valid_json or !parsed.is_object {
    let reason = if !parsed.valid_json { "invalid_json" } else { "invalid_arguments" }
    let text = failure_text("tool_argument_error", reason, f"{name} arguments must be a JSON object", name)
    return tool_error_step(tool, session, hooks, control, cmd.mode, name, text, {})
  }
  let candidate = read_candidate(parsed.map)
  let decision = decide_tool(hooks, control, session, cmd.policy, interactive, deadline, "edit", candidate, decision_input(candidate), name, "edit")?
  if decision == .Stop or decision == .Cancel {
    let stop: Stop = if decision == .Cancel { .Cancelled } else { .Refused }
    if hooks.cancelled(control, session) { return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled)) }
    return Ok(ToolStep(call: {}, message: {}, stop:))
  }
  if hooks.cancelled(control, session) {
    return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled))
  }
  if decision != .Allow {
    return tool_error_step(tool, session, hooks, control, cmd.mode, name, denial_text(name), parsed.map)
  }
  let call = edit.perform(tool.id, name, tool.function.arguments) ?? { |cause| return Err(TurnError.Tool(cause)) }
  let status = if call.success { "completed" } else { "error" }
  emit(hooks, control, session, cmd.mode, {kind: "tool_end", call_id: tool.id, name: name, status: status, text: call.result.text})
  let projected: Map[Any] = {name: call.name, call_id: call.call_id, arguments: call.arguments, result: call.result, status: if call.success { "success" } else { "error" }}
  let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: call.result.text}
  Ok(ToolStep(call: projected, message:, stop: null))
}

proc run_shell(tool: wire.Tool, cmd: identity.Ask, session: Str, hooks: Hooks, control: Path?, deadline: Int?, parsed: ParsedArgs) -> Result[ToolStep, Error] {
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  emit(hooks, control, session, cmd.mode, {kind: "tool_start", call_id: tool.id, name: "shell", arguments: parsed.map, tool_kind: "execute"})
  if !parsed.valid_json or !parsed.is_object {
    let reason = if !parsed.valid_json { "invalid_json" } else { "invalid_arguments" }
    let text = failure_text("tool_argument_error", reason, "shell arguments must be a JSON object", "shell")
    return tool_error_step(tool, session, hooks, control, cmd.mode, "shell", text, {})
  }
  let decision = decide_tool(hooks, control, session, cmd.policy, interactive, deadline, "shell", null, parsed.map, "shell", "execute")?
  if decision == .Stop or decision == .Cancel {
    let stop: Stop = if decision == .Cancel { .Cancelled } else { .Refused }
    if hooks.cancelled(control, session) { return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled)) }
    return Ok(ToolStep(call: {}, message: {}, stop:))
  }
  if hooks.cancelled(control, session) {
    return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled))
  }
  if decision != .Allow {
    return tool_error_step(tool, session, hooks, control, cmd.mode, "shell", denial_text("shell"), parsed.map)
  }
  let call = shell.perform(tool.id, "shell", tool.function.arguments) ?? { |cause| return Err(TurnError.Tool(cause)) }
  let status = if call.success { "completed" } else { "error" }
  emit(hooks, control, session, cmd.mode, {kind: "tool_end", call_id: tool.id, name: "shell", status: status, text: call.result.text})
  let projected: Map[Any] = {name: call.name, call_id: call.call_id, arguments: call.arguments, result: call.result, status: if call.success { "success" } else { "error" }}
  let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: call.result.text}
  Ok(ToolStep(call: projected, message:, stop: null))
}

proc run_mcp(tool: wire.Tool, cmd: identity.Ask, session: Str, hooks: Hooks, control: Path?, deadline: Int?, parsed: ParsedArgs, host: children.Host) -> Result[ToolStep, Error] {
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  let name = tool.function.name
  emit(hooks, control, session, cmd.mode, {kind: "tool_start", call_id: tool.id, name: name, arguments: parsed.map, tool_kind: "other"})
  if !parsed.valid_json or !parsed.is_object {
    let reason = if !parsed.valid_json { "invalid_json" } else { "invalid_arguments" }
    let text = failure_text("tool_argument_error", reason, f"{name} arguments must be a JSON object", name)
    emit(hooks, control, session, cmd.mode, {kind: "tool_end", call_id: tool.id, name: name, status: "error", text: text})
    let call: Map[Any] = {name: name, call_id: tool.id, arguments: {}, result: result_record(text), status: "error"}
    let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: text}
    return Ok(ToolStep(call:, message:, stop: null))
  }
  let decision = decide_tool(hooks, control, session, cmd.policy, interactive, deadline, name, null, {}, name, "other")?
  if decision == .Stop or decision == .Cancel {
    let stop: Stop = if decision == .Cancel { .Cancelled } else { .Refused }
    if hooks.cancelled(control, session) { return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled)) }
    return Ok(ToolStep(call: {}, message: {}, stop:))
  }
  if hooks.cancelled(control, session) {
    return Ok(ToolStep(call: {}, message: {}, stop: .Cancelled))
  }
  var success = false
  var text = ""
  if decision == .Allow {
    let result = children.call(host, name, parsed.map) ?? { |cause| return Err(TurnError.Tool(cause)) }
    success = result.success
    text = result.text
  } else {
    text = denial_text(name)
  }
  let status = if success { "completed" } else { "error" }
  emit(hooks, control, session, cmd.mode, {kind: "tool_end", call_id: tool.id, name: name, status: status, text: text})
  let call: Map[Any] = {name: name, call_id: tool.id, arguments: parsed.map, result: result_record(text), status: if success { "success" } else { "error" }}
  let message: Map[Any] = {role: "tool", tool_call_id: tool.id, content: text}
  Ok(ToolStep(call:, message:, stop: null))
}

proc await_cancel(cancel: Path?, deadline: Int?, global_cancel: Path?) -> Result[wire.Reply, Error] {
  loop {
    match wire.watch(cancel, deadline, global_cancel) {
      Ok(_) => { let _ = time.sleep(10ms) }
      Err(cause) => return Err(cause)
    }
  }
}

proc watched_exchange(cmd: identity.Ask, outbound: client.Request, retryable: Bool, cancel: Path?, deadline: Int?, global_cancel: Path?) -> Result[wire.Reply, Error] {
  if cancel == null and deadline == null and global_cancel == null {
    return client.exchange(cmd, outbound, retryable, cancel, deadline, global_cancel)
  }
  var outcome: Result[wire.Reply, Error] = Ok(wire.Reply(text: "", calls: [], inputs: 0, outputs: 0, accounted: false, limited: false))
  let work = [0, 1].to_queue()
  for result in work |> par-map(jobs: 2) { |index|
    if index == 0 {
      client.exchange(cmd, outbound, retryable, cancel, deadline, global_cancel)
    } else {
      await_cancel(cancel, deadline, global_cancel)
    }
  } {
    outcome = result
    break
  }
  outcome
}

proc execute(cmd: identity.Ask, id: Str, state: store.Store?, hooks: Hooks, host: children.Host, control: Path?, deadline: Int?) -> Result[Outcome, Error] {
  var messages: List[Any] = []
  if state != null {
    messages = store.history(state) ?? { |cause| return Err(TurnError.Session(cause)) }
  }
  messages += [{role: "user", content: cmd.prompt}]
  let interactive = cmd.mode == .Acp or cmd.mode == .Interactive
  emit(hooks, control, id, cmd.mode, {kind: "turn_start", session_id: id, model: cmd.model, provider: cmd.provider})
  let schemas = children.schemas(host)
  var inputs = 0
  var outputs = 0
  var calls = []
  var seen = []
  for step in range(cmd.steps) {
    if hooks.cancelled(control, id) {
      return stop_outcome(.Cancelled, state, inputs, outputs, calls, step, id, "")
    }
    let submitted = if cmd.system.is_empty() { messages } else { [{role: "system", content: cmd.system}, @messages] }
    let outbound = client.request(cmd, submitted, id, schemas) ?? { |cause| return Err(TurnError.Provider(cause)) }
    if state != null {
      if let Err(cause) = store.pending(state, messages) { return Err(TurnError.Write(cause)) }
    }
    let cancel_file: Path? = if control != null { control / f"cancel-{id}" } else { null }
    let global_cancel: Path? = if control != null { control / "signal" } else { null }
    let reply = watched_exchange(cmd, outbound, step == 0, cancel_file, deadline, global_cancel) ?? { |cause|
      if interactive {
        let stop: Stop = if cause is wire.StreamError.Interrupted or cause is Timeout { .Cancelled } else { .Refused }
        return stop_outcome(stop, state, inputs, outputs, calls, step, id, "")
      }
      return Err(TurnError.Provider(cause))
    }
    inputs += reply.inputs
    outputs += reply.outputs
    if !reply.calls.is_empty() {
      if step + 1 == cmd.steps {
        if interactive {
          return stop_outcome(.MaxTurnRequests, state, inputs, outputs, calls, step, id, "")
        }
        fail "step limit"
      }
      messages += [{role: "assistant", content: reply.text, tool_calls: [{id: t.id, type: "function", function: t.function} for t in reply.calls]}]
      for tool in reply.calls {
        fail "duplicate call" if tool.id in seen
        seen += [tool.id]
        if state != null {
          if let Err(cause) = store.effect(state, messages) { return Err(TurnError.Write(cause)) }
        }
        if hooks.cancelled(control, id) {
          return stop_outcome(.Cancelled, state, inputs, outputs, calls, step, id, "")
        }
        let parsed = parse_arguments(tool.function.arguments)
        let done = if tool.function.name == "read_file" and "read_file" in cmd.tools {
          run_read(tool, cmd, id, hooks, control, deadline, parsed) ?? { |cause| return Err(cause) }
        } else if (tool.function.name == "write_file" or tool.function.name == "edit_file") and tool.function.name in cmd.tools {
          run_edit(tool, cmd, id, hooks, control, deadline, parsed) ?? { |cause| return Err(cause) }
        } else if tool.function.name == "shell" and "shell" in cmd.tools {
          run_shell(tool, cmd, id, hooks, control, deadline, parsed) ?? { |cause| return Err(cause) }
        } else if children.has(host, tool.function.name) {
          run_mcp(tool, cmd, id, hooks, control, deadline, parsed, host) ?? { |cause| return Err(cause) }
        } else {
          return Err(TurnError.Tool(error.failure("unsupported tool request")))
        }
        if let stop = done.stop {
          let final_stop: Stop = if stop == .Cancelled { .Cancelled } else { .Refused }
          return stop_outcome(final_stop, state, inputs, outputs, calls, step, id, "")
        }
        calls += [done.call]
        messages += [done.message]
      }
      continue
    }
    if reply.limited {
      if interactive {
        if !reply.text.is_empty() {
          emit(hooks, control, id, cmd.mode, {kind: "message", text: reply.text})
        }
        return stop_outcome(.MaxTokens, state, inputs, outputs, calls, step, id, reply.text)
      }
      fail "incomplete turn"
    }
    if !reply.accounted or reply.text.trim().is_empty() {
      return stop_outcome(.Refused, state, inputs, outputs, calls, step, id, "") when interactive
      fail "incomplete turn"
    }
    messages += [{role: "assistant", content: reply.text}]
    if state != null {
      if let Err(cause) = store.finish(state, messages) { return Err(TurnError.Write(cause)) }
    }
    emit(hooks, control, id, cmd.mode, {kind: "message", text: reply.text})
    return Ok(Outcome(stop: .EndTurn, text: reply.text, inputs:, outputs:, calls:, steps: step, session: id))
  }
  fail "exhausted"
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

proc p_configured(cmd: identity.Ask) -> Result[List[children.Server], Error] {
  let servers = children.configured(cmd.home) ?? { |cause| return Err(TurnError.Config(cause)) }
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
  let servers = p_configured(cmd)?
  let hooks = cli_hooks()
  if cmd.save {
    let _writer = fs.lock(cmd.home / f"writer-{id}.lock", nonblocking: true, mode: 0o600) ?? { |cause| return Err(TurnError.Session(cause)) }
    let workspace = if cmd.workspace.is_empty() { f"{fs.cwd()?.resolve()?}" } else { cmd.workspace }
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
  let state = store.begin(cmd.home, workspace, id, cmd.provider, cmd.model, true) ?? { |cause| return Err(TurnError.Session(cause)) }
  let outer = within cmd.timeout { p_execute(cmd, id, state, hooks, servers, control, deadline) }
  match outer {
    Ok(inner) => inner
    Err(cause) => {
      return stop_outcome(.Cancelled, state, 0, 0, [], 0, id, "") when cause is Timeout
      Err(cause)
    }
  }
}
