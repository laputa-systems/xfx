##! Typed, serializable turn continuation: pure transitions over explicit state.

use bytes
use config.identity
use hash
use json
use permission.mode as pmode
use permission.rules as permission
use provider.client
use provider.wire
use time

const VERSION = 1

## Terminal state of a turn, serialized as its ACP stop reason string.
export enum Stop: Str { EndTurn = "end_turn", Cancelled = "cancelled", Refused = "refused", MaxTurnRequests = "max_turn_requests", MaxTokens = "max_tokens", StoppedOn = "stopped_on" }

## Reducer phase: what the next boundary expects.
export enum Phase: Str { NeedSubmit = "submit", NeedTool = "tool", NeedCommit = "commit" }

## How an effect may be repeated after an attempt whose outcome is not known.
export enum Replay: Str { Once = "once", Keyed = "keyed", Repeatable = "repeatable" }

## Configuration identity needed to rebuild requests, permissions and limits.
export type Config = {
  session: Str,
  workspace: Str,
  provider: Str,
  route: Str,
  url: Str,
  model: Str,
  effort: Str,
  timeout_ms: Int,
  steps: Int,
  interactive: Bool,
  system: Str,
  tools: List[Str],
  policy: Map[Any],
  permission_mode: pmode.Mode,
  rules: permission.Scope,
  extra_tools: List[Any],
  auth_path: Str? = null,
  fast_mode: Bool = false,
  ultrafast_mode: Bool = false,
}

## One tool call supplied by a provider reply.
export type ToolCall = {id: Str, name: Str, arguments: Str}

## One provider reply, as recorded by the reply boundary.
export type ReplyCall = {id: Str, name: Str, arguments: Str}
## Provider reply fields with usage accounting, limit flags and provider identity.
export type Reply = {text: Str, calls: List[ReplyCall], inputs: Int, outputs: Int, accounted: Bool, limited: Bool, request_id: Str? = null, reasoning: Int? = null, cache_read: Int? = null, cache_write: Int? = null, model_observed: Str? = null, effort_observed: Str? = null}

## One tool result supplied to the tool boundary.
export type ToolOutcome = {arguments: Map[Any], success: Bool, text: Str}

## Serializable turn state: versioned JSON with no host handles or credentials.
export type State = {
  version: Int,
  config: Config,
  messages: List[Any],
  calls: List[Any],
  seen: List[Str],
  pending: List[ToolCall],
  step: Int,
  inputs: Int,
  outputs: Int,
  phase: Phase,
  stop: Stop?,
  text: Str,
  cancelled: Bool,
  inflight: Str?,
  permission_id: Str?,
  permission_decision: Str?,
  request_id: Str? = null,
  usage: List[Any] = [],
}

## One logical effect with a stable operation id, key and replay class.
export type Effect = {id: Str, operation: Str, key: Str, replay: Replay, payload: Map[Any]}

## An explicit permission input the driver must supply for an `ask` rule.
export type PermissionRequest = {id: Str, call_id: Str, key: Str, path: Str, raw_input: Map[Any], arguments: Map[Any], tool_name: Str, tool_kind: Str, options: List[Str]}

## Terminal outcome of one turn, mapped one-to-one to ACP stop reasons.
export type Outcome = {stop: Stop, text: Str, inputs: Int, outputs: Int, calls: List[Any], steps: Int, session: Str}

## The next external input the driver must supply.
export enum Action {
  Submit(Effect),
  Permission(PermissionRequest),
  Tool(Effect),
  Finish(Outcome),
}

## What an executor or reconciliation learned about an effect.
export enum Finding {
  Applied(Any),
  Rejected(Str),
  NotApplied(Str),
  Doubt(Str),
}

## State at the boundary plus the action the driver must perform next.
export type Advance = {state: State, action: Action}

type ParsedArgs = {map: Map[Any], valid_json: Bool, is_object: Bool}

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

pure read_candidate(fields: Map[Any]) -> Str? {
  return null when "path" not in fields
  let raw = fields.get("path") ?? null
  if let Ok(value) = raw.require(Str) {
    return value when permission.valid_path(value)
  }
  null
}

## Convert a validated Ask into the serializable config identity.
export proc config_of(cmd: identity.Ask, session: Str, workspace: Str, schemas: List[Any], system: Str) -> Result[Config, Error] {
  Ok(Config(
    session:, workspace:, provider: cmd.provider, route: identity.route_name(cmd.route), url: cmd.url, model: cmd.model,
    effort: identity.effort_name(cmd.effort), timeout_ms: cmd.timeout_ms, steps: cmd.steps,
    interactive: cmd.mode == .Acp or cmd.mode == .Interactive, system:, tools: cmd.tools, policy: cmd.policy,
    permission_mode: cmd.permission_mode, rules: cmd.rules, extra_tools: schemas, auth_path: cmd.auth_path,
    fast_mode: cmd.fast_mode, ultrafast_mode: cmd.ultrafast_mode,
  ))
}

## Rebuild the validated Ask record an executor uses for provider exchange.
export proc ask_of(config: Config) -> Result[identity.Ask, Error] {
  let route = identity.route_of_name(config.route)?
  let effort = identity.effort_of_any(config.effort)?
  Ok(identity.Ask(
    home: p"", provider: config.provider, route:, url: config.url, model: config.model, effort:, prompt: "",
    mode: if config.interactive { .Acp } else { .Text }, resume: null, save: false, steps: config.steps,
    timeout: time.millis(config.timeout_ms), timeout_ms: config.timeout_ms, rules: config.rules, policy: config.policy,
    permission_mode: config.permission_mode, workspace: config.workspace, mcp_limit: 8, system: config.system,
    tools: config.tools, auth_path: config.auth_path, fast_mode: config.fast_mode, ultrafast_mode: config.ultrafast_mode,
  ))
}

## Start a turn from committed history and the user prompt.
export proc begin(config: Config, history: List[Any], prompt: Str) -> Result[State, Error] {
  fail "invalid step budget" unless config.steps >= 1
  let messages = [@history, {role: "user", content: prompt}]
  Ok(State(version: VERSION, config:, messages:, calls: [], seen: [], pending: [], step: 0, inputs: 0, outputs: 0,
           phase: .NeedSubmit, stop: null, text: "", cancelled: false, inflight: null, permission_id: null, permission_decision: null))
}

pure prefix_identity(config: Config) -> Str {
  json.encode({model: config.model, effort: config.effort, provider: config.provider, route: config.route, system: config.system, tools: config.tools, extra_tools: config.extra_tools}) ?? "{}"
}

## Full SHA-256 hex digest of the request prefix identity: model, effort, provider route, instructions and tool schemas.
export pure prefix_hash(config: Config) -> Str {
  hash.sha256(bytes.from_text(prefix_identity(config))).hex()
}

## Epoch label of the request prefix: first 12 hex digits of the prefix hash.
export pure cache_epoch(config: Config) -> Str {
  "e1-" + prefix_hash(config)[0..12]
}

proc optional_unknown(unknown: List[Any], name: Str, value: Any) -> List[Any] {
  if value == null { [@unknown, name] } else { unknown }
}

proc usage_row(config: Config, reply: Reply) -> Result[Map[Any], Error] {
  var unknown = []
  unknown = optional_unknown(unknown, "request_id", reply.request_id)
  unknown = optional_unknown(unknown, "reasoning_tokens", reply.reasoning)
  unknown = optional_unknown(unknown, "cache_read_tokens", reply.cache_read)
  unknown = optional_unknown(unknown, "cache_write_tokens", reply.cache_write)
  unknown = optional_unknown(unknown, "model_observed", reply.model_observed)
  unknown = optional_unknown(unknown, "effort_observed", reply.effort_observed)
  var input_tokens: Any = null
  var prompt_tokens: Any = null
  var output_tokens: Any = null
  if reply.accounted {
    var uncached = reply.inputs
    if let reads = reply.cache_read {
      fail "cache reads exceed prompt tokens" when reads > reply.inputs
      uncached = reply.inputs - reads
    }
    input_tokens = uncached
    prompt_tokens = reply.inputs
    output_tokens = reply.outputs
  } else {
    unknown = [@unknown, "input_tokens", "prompt_tokens", "output_tokens"]
  }
  Ok({
    request_id: reply.request_id,
    model: config.model,
    model_observed: reply.model_observed,
    effort: config.effort,
    effort_observed: reply.effort_observed,
    purpose: "primary",
    turn_id: null,
    timestamp: null,
    input_tokens: input_tokens,
    prompt_tokens: prompt_tokens,
    output_tokens: output_tokens,
    reasoning_tokens: reply.reasoning,
    cache_read_tokens: reply.cache_read,
    cache_write_tokens: reply.cache_write,
    cache_epoch: cache_epoch(config),
    prefix_hash: prefix_hash(config),
    status: "completed",
    unknown: unknown,
  })
}

## Build the usage row for a compaction request.
export proc compaction_usage(config: Config, reply: Reply) -> Result[Map[Any], Error] {
  var row = usage_row(config, reply)?
  row["purpose"] = "compaction"
  Ok(row)
}

## Encode the continuation state as canonical JSON.
export pure encode(state: State) -> Result[Str, Error] {
  json.encode(state)
}

## Decode and validate a saved continuation state.
export proc decode(text: Str) -> Result[State, Error] {
  let state = json.decode(text)?.require(State)?
  fail "unsupported continuation version" unless state.version == VERSION
  fail "invalid continuation session" if state.config.session.is_empty()
  fail "invalid continuation budget" unless state.config.steps >= 1 and state.step >= 0 and state.step <= state.config.steps
  fail "invalid continuation phase" when state.phase == .NeedTool and state.pending.is_empty()
  Ok(state)
}

## The canonical reply record a provider executor reports as Applied.
export pure reply_record(reply: wire.Reply) -> Reply {
  let calls = [ReplyCall(id: call.id, name: call.function.name, arguments: call.function.arguments) for call in reply.calls]
  Reply(text: reply.text, calls:, inputs: reply.inputs, outputs: reply.outputs, accounted: reply.accounted, limited: reply.limited, request_id: reply.request_id, reasoning: reply.reasoning, cache_read: reply.cache_read, cache_write: reply.cache_write, model_observed: reply.model_observed, effort_observed: reply.effort_observed)
}

## Record an explicit cancellation input before asking for the next action.
export pure cancel(state: State) -> State {
  {...state, cancelled: true, inflight: null, permission_id: null, permission_decision: null}
}

## Record an external stop such as a cancelled or refused provider exchange.
export pure finish(state: State, stop: Stop, text: Str) -> State {
  {...state, phase: .NeedCommit, stop: stop, text: text, inflight: null, permission_id: null, permission_decision: null}
}

pure effect_key(session: Str, id: Str, operation: Str, payload: Map[Any]) -> Result[Str, Error] {
  let data = session + "\n" + operation + "\n" + id + "\n" + json.encode(payload)?
  Ok(hash.sha256(bytes.from_text(data)).hex())
}

proc effect(session: Str, id: Str, operation: Str, replay: Replay, payload: Map[Any]) -> Result[Effect, Error] {
  let key = effect_key(session, id, operation, payload)?
  Ok(Effect(id:, operation:, key:, replay:, payload:))
}

pure mcp_names(extra_tools: List[Any]) -> List[Str] {
  let names = collect {
    for item in extra_tools {
      if let Ok(fields) = item.require(Map[Any]) {
        if let Ok(fn_value) = (fields.get("function") ?? null).require(Map[Any]) {
          if let Ok(name) = (fn_value.get("name") ?? null).require(Str) {
            yield name
          }
        }
      }
    }
  }
  names
}

pure permission_key(kind: Str, name: Str) -> Str {
  return "read" when kind == "read"
  return "edit" when kind == "edit"
  return "shell" when kind == "shell"
  return "toolbox" when kind == "toolbox"
  return "subagent" when kind == "subagent"
  name
}

pure tool_kind_text(kind: Str) -> Str {
  return "read" when kind == "read"
  return "edit" when kind == "edit"
  return "execute" when kind == "shell"
  "other"
}

pure tool_class(config: Config, name: Str) -> Str {
  return "read" when name == "read_file" and name in config.tools
  return "edit" when (name == "write_file" or name == "edit_file") and name in config.tools
  return "shell" when name == "shell" and name in config.tools
  return "toolbox" when name == "toolbox" and name in config.tools
  return "subagent" when name == "subagent" and name in config.tools
  return "question" when name == "ask_user_question" and name in config.tools
  return "mcp" when name in mcp_names(config.extra_tools)
  "unknown"
}

pure permission_fields(kind: Str, parsed: ParsedArgs) -> Map[Any] {
  # An edit request carries the whole tool arguments so the TUI can render FX's file review
  # (write_file's content, edit_file's old_string/new_string); read keeps the path alone.
  if kind == "edit" and parsed.valid_json and parsed.is_object {
    return parsed.map
  }
  if kind == "read" or kind == "edit" {
    if let candidate = read_candidate(parsed.map) { return {path: candidate} }
    return {}
  }
  if kind == "shell" or kind == "toolbox" or kind == "subagent" {
    return parsed.map when parsed.valid_json and parsed.is_object
    return {}
  }
  {}
}

pure decision_text(decision: permission.Decision) -> Str {
  match decision {
    permission.Allow => "allow"
    permission.Deny => "deny"
    permission.Stop => "stop"
    permission.Cancel => "cancel"
    permission.Ask => "ask"
  }
}

## Resolve a pending permission request with an explicit decision from the driver.
export proc resolve_permission(state: State, request_id: Str, decision: permission.Decision) -> Result[State, Error] {
  fail "no permission request pending" when state.permission_id == null
  fail "permission request mismatch" unless state.permission_id == request_id
  let text = decision_text(decision)
  fail "permission request needs allow or deny" when text == "ask"
  Ok({...state, permission_decision: text})
}

proc permission_request(state: State, call: ToolCall, kind: Str, key: Str, candidate: Str?, parsed: ParsedArgs) -> PermissionRequest {
  let request_id = f"permission:{state.step}:{call.id}"
  let path = candidate ?? ""
  let raw_input = permission_fields(kind, parsed)
  PermissionRequest(id: request_id, call_id: call.id, key:, path:, raw_input:, arguments: parsed.map, tool_name: call.name, tool_kind: tool_kind_text(kind), options: ["allow_once", "reject_once"])
}

proc submitted_messages(config: Config, messages: List[Any]) -> List[Any] {
  return messages when config.system.is_empty()
  [{role: "system", content: config.system}, @messages]
}

proc submit_effect(state: State) -> Result[Effect, Error] {
  let ask = ask_of(state.config)?
  let outbound = client.request(ask, submitted_messages(state.config, state.messages), state.config.session, state.config.extra_tools)?
  let payload: Map[Any] = {
    method: "POST",
    url: state.config.url,
    headers: outbound.headers,
    body: outbound.body,
    timeout_ms: state.config.timeout_ms,
    retryable: state.step == 0,
    model: state.config.model,
    gateway: state.config.route == "gateway",
    responses: state.config.route == "responses",
  }
  effect(state.config.session, f"submit:{state.step}", "provider.submit", .Once, payload)
}

pure read_scope(config: Config, decision: Str, candidate: Str?) -> permission.Scope {
  return config.rules when decision != "allow" or config.rules.workspace
  guard let approved = candidate else { return config.rules }
  permission.Scope(false, [@config.rules.paths, approved])
}

proc tool_effect(state: State, call: ToolCall, kind: Str, decision: Str, reason: Str, parsed: ParsedArgs, candidate: Str?) -> Result[Effect, Error] {
  let replay: Replay = if decision != "allow" or kind == "read" { Repeatable } else { Once }
  var payload: Map[Any] = {
    call_id: call.id,
    name: call.name,
    arguments: call.arguments,
    kind: kind,
    decision: decision,
    reason: reason,
    tool_kind: tool_kind_text(kind),
    parsed: parsed.map,
    parsed_valid: parsed.valid_json and parsed.is_object,
    rules: read_scope(state.config, decision, candidate),
  }
  if kind == "toolbox" {
    payload["policy"] = state.config.policy
    payload["tools"] = state.config.tools
    payload["permission_mode"] = state.config.permission_mode
  }
  effect(state.config.session, f"tool:{call.id}", f"tool.{call.name}", replay, payload)
}

## Advance the reducer through internal decisions until an external input is needed.
export proc advance(input: State) -> Result[Advance, Error] {
  var state = input
  loop {
    if state.cancelled {
      let outcome = Outcome(stop: .Cancelled, text: "", inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session)
      return Ok(Advance(state:, action: Finish(outcome)))
    }
    fail "effect in flight; settle or abort" when state.inflight != null
    if state.phase == .NeedCommit {
      let stop = state.stop ?? .EndTurn
      let outcome = Outcome(stop:, text: state.text, inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session)
      return Ok(Advance(state:, action: Finish(outcome)))
    }
    if state.phase == .NeedSubmit {
      let submit = submit_effect(state)?
      let next = {...state, inflight: submit.id}
      return Ok(Advance(state: next, action: Submit(submit)))
    }
    guard !state.pending.is_empty() else {
      state = {...state, phase: .NeedSubmit}
      continue
    }
    let call = state.pending[0]
    fail "duplicate call" when call.id in state.seen
    let kind = tool_class(state.config, call.name)
    if kind == "unknown" {
      fail "unsupported tool request"
    }
    let parsed = parse_arguments(call.arguments)
    var pre_invalid = false
    var invalid_reason = ""
    if kind != "read" and (!parsed.valid_json or !parsed.is_object) {
      pre_invalid = true
      invalid_reason = if !parsed.valid_json { "invalid_json" } else { "invalid_arguments" }
    }
    if pre_invalid {
      let invalid_effect = tool_effect(state, call, kind, "invalid", invalid_reason, parsed, null)?
      let next = {...state, seen: [@state.seen, call.id], inflight: invalid_effect.id}
      return Ok(Advance(state: next, action: Tool(invalid_effect)))
    }
    let candidate = if kind == "read" or kind == "edit" { read_candidate(parsed.map) } else { null }
    let key = permission_key(kind, call.name)
    var rule = if kind == "question" { permission.Allow } else { permission.decide_mode(state.config.permission_mode, state.config.policy, key, candidate) }
    if !state.config.interactive and (rule == .Ask or rule == .Stop or rule == .Cancel) { rule = .Deny }
    var choice = ""
    if rule == .Ask {
      let request = permission_request(state, call, kind, key, candidate, parsed)
      if state.permission_id == null or state.permission_id != request.id {
        let waiting = {...state, permission_id: request.id, permission_decision: null}
        return Ok(Advance(state: waiting, action: Permission(request)))
      }
      guard let resolved = state.permission_decision else {
        return Ok(Advance(state:, action: Permission(request)))
      }
      let cleared = {...state, permission_id: null, permission_decision: null}
      if resolved == "stop" {
        let ended = finish(cleared, .Refused, "")
        return Ok(Advance(state: ended, action: Finish(Outcome(stop: .Refused, text: "", inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session))))
      }
      if resolved == "cancel" {
        let ended = cancel(cleared)
        return Ok(Advance(state: ended, action: Finish(Outcome(stop: .Cancelled, text: "", inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session))))
      }
      choice = resolved
      state = cleared
    } else if rule == .Stop {
      return Ok(Advance(state: finish(state, .Refused, ""), action: Finish(Outcome(stop: .Refused, text: "", inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session))))
    } else if rule == .Cancel {
      return Ok(Advance(state: cancel(state), action: Finish(Outcome(stop: .Cancelled, text: "", inputs: state.inputs, outputs: state.outputs, calls: state.calls, steps: state.step, session: state.config.session))))
    } else if rule == .Allow {
      choice = "allow"
    } else {
      choice = "deny"
    }
    let tool_effect_value = tool_effect(state, call, kind, choice, "", parsed, candidate)?
    let next = {...state, seen: [@state.seen, call.id], inflight: tool_effect_value.id, permission_id: null, permission_decision: null}
    return Ok(Advance(state: next, action: Tool(tool_effect_value)))
  }
}

proc settle_submit(state: State, effect_id: Str, finding: Finding) -> Result[State, Error] {
  fail "continuation is not ready to submit" unless state.phase == .NeedSubmit
  fail "effect mismatch" unless effect_id == f"submit:{state.step}"
  if let inflight = state.inflight { fail "effect mismatch" unless inflight == effect_id }
  match finding {
    Applied(value) => {
      let reply = value.require(Reply)?
      let row = usage_row(state.config, reply)?
      let next = {...state, inputs: state.inputs + reply.inputs, outputs: state.outputs + reply.outputs,
        request_id: if reply.request_id != null { reply.request_id } else { state.request_id }, usage: [@state.usage, row]}
      if !reply.calls.is_empty() {
        if state.step + 1 == state.config.steps {
          return Ok(finish(next, .MaxTurnRequests, "")) when state.config.interactive
          fail "step limit"
        }
        let tool_calls = [{id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}} for call in reply.calls]
        let messages = [@state.messages, {role: "assistant", content: reply.text, tool_calls: tool_calls}]
        let pending = [ToolCall(...call) for call in reply.calls]
        return Ok({...next, messages: messages, pending: pending, phase: .NeedTool, stop: null, text: "", inflight: null, permission_id: null, permission_decision: null})
      }
      if reply.limited {
        return Ok(finish(next, .MaxTokens, reply.text)) when state.config.interactive
        fail "incomplete turn"
      }
      if !reply.accounted or reply.text.trim().is_empty() {
        return Ok(finish(next, .Refused, "")) when state.config.interactive
        fail "incomplete turn"
      }
      let messages = [@state.messages, {role: "assistant", content: reply.text}]
      Ok(finish({...next, messages: messages}, .EndTurn, reply.text))
    }
    Rejected(note) => {
      if state.config.interactive {
        Ok(finish(state, .Refused, ""))
      } else {
        fail note
      }
    }
    NotApplied(note) => {
      if state.config.interactive {
        Ok(finish(state, .Refused, ""))
      } else {
        fail note
      }
    }
    Doubt(note) => fail f"unknown effect outcome: {note}"
  }
}

pure tool_error_text(kind: Str, reason: Str, message: Str, tool_name: Str) -> Str {
  json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: tool_name}}) ?? "{}"
}

proc fold_tool(state: State, call: ToolCall, outcome: ToolOutcome) -> State {
  let record: Map[Any] = {
    name: call.name,
    call_id: call.id,
    arguments: outcome.arguments,
    result: {text: outcome.text, bytes: bytes.from_text(outcome.text).len(), truncated: false},
    status: if outcome.success { "success" } else { "error" },
  }
  let message: Map[Any] = {role: "tool", tool_call_id: call.id, content: outcome.text}
  let messages = [@state.messages, message]
  let calls = [@state.calls, record]
  let pending = state.pending[1..state.pending.len()]
  if pending.is_empty() {
    {...state, messages: messages, calls: calls, pending: pending, step: state.step + 1, phase: .NeedSubmit, inflight: null}
  } else {
    {...state, messages: messages, calls: calls, pending: pending, phase: .NeedTool, inflight: null}
  }
}

proc settle_tool(state: State, effect_id: Str, finding: Finding) -> Result[State, Error] {
  fail "continuation is not ready for a tool" unless state.phase == .NeedTool
  guard !state.pending.is_empty() else { fail "no pending tool call" }
  let call = state.pending[0]
  fail "effect mismatch" unless effect_id == f"tool:{call.id}"
  if let inflight = state.inflight { fail "effect mismatch" unless inflight == effect_id }
  match finding {
    Applied(value) => {
      let outcome = value.require(ToolOutcome)?
      Ok(fold_tool(state, call, outcome))
    }
    Rejected(note) => {
      let text = tool_error_text("tool_error", "effect_rejected", note, call.name)
      Ok(fold_tool(state, call, ToolOutcome(arguments: {}, success: false, text:)))
    }
    NotApplied(note) => {
      let text = tool_error_text("tool_error", "effect_not_applied", note, call.name)
      Ok(fold_tool(state, call, ToolOutcome(arguments: {}, success: false, text:)))
    }
    Doubt(note) => fail f"unknown effect outcome: {note}"
  }
}

## Fold one executor finding into the reducer state.
export proc settle(state: State, effect_id: Str, finding: Finding) -> Result[State, Error] {
  fail "permission request pending" when state.permission_id != null
  if state.phase == .NeedSubmit {
    settle_submit(state, effect_id, finding)
  } else if state.phase == .NeedTool {
    settle_tool(state, effect_id, finding)
  } else {
    fail "continuation is not waiting for an effect"
  }
}
