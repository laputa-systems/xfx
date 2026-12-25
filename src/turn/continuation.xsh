##! Typed, serializable turn continuation independent of a running process.

use json

const VERSION = 1

## Terminal state of one turn.
export enum Stop: Str { EndTurn = "end_turn", Cancelled = "cancelled", Refused = "refused", MaxTurnRequests = "max_turn_requests", MaxTokens = "max_tokens" }

## Where the reducer expects the next effect.
export enum Phase: Str { ReadyToSubmit = "submit", ReadyForTool = "tool", ReadyToCommit = "commit" }

## One tool call supplied by a provider reply.
export type ToolCall = {id: Str, name: Str, arguments: Str}

## Provider reply fields needed by the reducer.
export type Reply = {text: Str, calls: List[ToolCall], inputs: Int, outputs: Int, accounted: Bool, limited: Bool}

## Serializable turn state: versioned, JSON-encodable, no host handles.
export type State = {
  version: Int,
  session: Str,
  messages: List[Any],
  calls: List[Any],
  pending_calls: List[ToolCall],
  seen: List[Str],
  step: Int,
  steps: Int,
  inputs: Int,
  outputs: Int,
  phase: Phase,
  stop: Stop?,
}

## What the driver must do next for this state.
export enum Move { Submit, Tool(ToolCall), Commit, Finish(Stop) }

## State and the move the driver performs at this boundary.
export type Step = {state: State, move: Move}

## Start a turn from committed history and the user prompt.
export proc begin(session: Str, history: List[Any], prompt: Str, steps: Int) -> Result[State, Error] {
  fail "invalid step budget" unless steps >= 1
  let messages = [@history, {role: "user", content: prompt}]
  Ok(State(version: VERSION, session:, messages:, calls: [], pending_calls: [], seen: [], step: 0, steps:, inputs: 0, outputs: 0, phase: .ReadyToSubmit, stop: null))
}

## Encode the continuation state as canonical JSON.
export pure encode(state: State) -> Result[Str, Error] {
  json.encode({version: state.version, session: state.session, messages: state.messages, calls: state.calls, pending_calls: state.pending_calls,
               seen: state.seen, step: state.step, steps: state.steps, inputs: state.inputs, outputs: state.outputs, phase: state.phase, stop: state.stop})
}

## Decode and validate a saved continuation state.
export proc decode(text: Str) -> Result[State, Error] {
  let decoded = json.decode(text)?.require(State)?
  fail "unsupported continuation version" unless decoded.version == VERSION
  fail "invalid continuation session" if decoded.session.is_empty()
  fail "invalid continuation budget" unless decoded.steps >= 1 and decoded.step >= 0 and decoded.step <= decoded.steps
  fail "invalid continuation phase" when decoded.phase == .ReadyForTool and decoded.pending_calls.is_empty()
  Ok(decoded)
}

## Encode a provider reply for an alternate driver boundary.
export pure encode_reply(reply: Reply) -> Result[Str, Error] {
  json.encode(reply)
}

## Decode a serialized provider reply.
export proc decode_reply(text: Str) -> Result[Reply, Error] {
  let reply = json.decode(text)?.require(Reply)?
  fail "invalid reply calls" when reply.calls |> any { .id.is_empty() or .name.is_empty() }
  Ok(reply)
}

pure next_step(state: State) -> Step {
  return Step(state, .Submit) when state.phase == .ReadyToSubmit
  if state.phase == .ReadyForTool {
    let call = state.pending_calls[0]
    return Step(state, .Tool(call))
  }
  if state.stop != null and state.stop != .EndTurn {
    return Step(state, .Finish(state.stop ?? .Cancelled))
  }
  Step(state, .Commit)
}

pure with_state(state: State, messages: List[Any], calls: List[Any], pending: List[ToolCall], seen: List[Str], step: Int, inputs: Int, outputs: Int, phase: Phase, stop: Stop?) -> State {
  State(version: state.version, session: state.session, messages:, calls:, pending_calls: pending, seen:, step:, steps: state.steps, inputs:, outputs:, phase:, stop:)
}

## Apply one provider reply. Returns the next boundary and move without touching the host.
export proc accept_reply(state: State, reply: Reply, interactive: Bool) -> Result[Step, Error] {
  fail "continuation is not ready to submit" unless state.phase == .ReadyToSubmit
  let inputs = state.inputs + reply.inputs
  let outputs = state.outputs + reply.outputs
  if reply.limited {
    return Ok(next_step(with_state(state, state.messages, state.calls, [], state.seen, state.step, inputs, outputs, .ReadyToCommit, .MaxTokens)))
  }
  if !reply.calls.is_empty() {
    if state.step + 1 >= state.steps {
      return Ok(next_step(with_state(state, state.messages, state.calls, [], state.seen, state.step, inputs, outputs, .ReadyToCommit, .MaxTurnRequests)))
    }
    let calls = [{id: t.id, type: "function", function: {name: t.name, arguments: t.arguments}} for t in reply.calls]
    let assistant: Map[Any] = {role: "assistant", content: reply.text, tool_calls: calls}
    let messages = [@state.messages, assistant]
    return Ok(next_step(with_state(state, messages, state.calls, reply.calls, state.seen, state.step, inputs, outputs, .ReadyForTool, null)))
  }
  if !reply.accounted or reply.text.trim().is_empty() {
    return Ok(next_step(with_state(state, state.messages, state.calls, [], state.seen, state.step, inputs, outputs, .ReadyToCommit, if interactive { .Refused } else { .Cancelled })))
  }
  let messages = [@state.messages, {role: "assistant", content: reply.text}]
  Ok(next_step(with_state(state, messages, state.calls, [], state.seen, state.step, inputs, outputs, .ReadyToCommit, .EndTurn)))
}

## Fold one tool result into the continuation, refusing duplicate call ids.
export proc accept_tool(state: State, call: ToolCall, arguments: Map[Any], success: Bool, text: Str) -> Result[Step, Error] {
  fail "continuation is not ready for a tool" unless state.phase == .ReadyForTool
  fail "pending tool mismatch" unless !state.pending_calls.is_empty() and state.pending_calls[0].id == call.id
  fail "duplicate tool call" when call.id in state.seen
  let seen = [@state.seen, call.id]
  let remaining = state.pending_calls[1..state.pending_calls.len()]
  let record: Map[Any] = {name: call.name, call_id: call.id, arguments: arguments, result: {text: text, bytes: text.byte_len(), truncated: false}, status: if success { "success" } else { "error" }}
  let message: Map[Any] = {role: "tool", tool_call_id: call.id, content: text}
  let messages = [@state.messages, message]
  let next_calls = [@state.calls, record]
  var phase: Phase = .ReadyForTool
  phase = .ReadyToSubmit when remaining.is_empty()
  let step = if remaining.is_empty() { state.step + 1 } else { state.step }
  Ok(next_step(with_state(state, messages, next_calls, remaining, seen, step, state.inputs, state.outputs, phase, null)))
}
