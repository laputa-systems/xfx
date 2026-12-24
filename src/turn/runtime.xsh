##! One submission and effect loop for all headless presentations.
use config.identity
use provider.client
use session.store
use tools.read

## Preserve causes internally while exposing only the failed phase.
export error TurnError = Session(cause: Error) | Write(cause: Error) | Provider(cause: Error) | Tool(cause: Error)

proc execute(cmd: identity.Ask, id: Str, state: store.Store?) {
  var messages: List[Any] = []
  if state != null { messages = store.history(state) ?? { |cause| return Err(TurnError.Session(cause)) } }
  messages += [{role: "user", content: cmd.prompt}]
  let events = cmd.mode == .Events
  if events { print (json.encode({type: "turn_start", session_id: id, model: cmd.model, provider: identity.provider_name(cmd.route)})?) }
  var inputs = 0
  var outputs = 0
  var calls: List[Any] = []
  var seen = []
  for step in range(cmd.steps) {
    let outbound = client.request(cmd, messages, id) ?? { |cause| return Err(TurnError.Provider(cause)) }
    if state != null {
      if let Err(cause) = store.pending(state, messages) { return Err(TurnError.Write(cause)) }
    }
    let reply = client.exchange(cmd, outbound, step == 0) ?? { |cause| return Err(TurnError.Provider(cause)) }
    inputs += reply.inputs
    outputs += reply.outputs
    if !reply.calls.is_empty() {
      fail "step limit" when step + 1 == cmd.steps
      messages += [{role: "assistant", content: reply.text, tool_calls: [{id: t.id, type: "function", function: t.function} for t in reply.calls]}]
      for tool in reply.calls {
        fail "duplicate call" if tool.id in seen
        seen += [tool.id]
        if state != null {
          if let Err(cause) = store.effect(state, messages) { return Err(TurnError.Write(cause)) }
        }
        if events { print (json.encode({type: "tool_start", call_id: tool.id, name: tool.function.name})?) }
        let call = read.perform(tool.id, tool.function.name, tool.function.arguments, cmd.rules) ?? { |cause| return Err(TurnError.Tool(cause)) }
        calls += [{name: call.name, call_id: call.call_id, arguments: call.arguments, result: call.result, status: if call.success { "success" } else { "error" }}]
        if events { print (json.encode({type: "tool_end", call_id: tool.id, name: tool.function.name, status: if call.success { "completed" } else { "error" }})?) }
        messages += [{role: "tool", tool_call_id: tool.id, content: call.result.text}]
      }
      continue
    }
    fail "incomplete turn" unless reply.accounted and !reply.text.trim().is_empty()
    messages += [{role: "assistant", content: reply.text}]
    if state != null {
      if let Err(cause) = store.finish(state, messages) { return Err(TurnError.Write(cause)) }
    }
    let usage = {input_tokens: inputs, output_tokens: outputs}
    let output = reply.text
    let receipt = {output, final_output: output, exit_code: 0, model: cmd.model, session_id: id, steps: step, usage, tool_calls: calls}
    if cmd.mode == .Text {
      print $output
    } else if cmd.mode == .Json {
      print (json.encode(receipt)?)
    } else {
      print (json.encode({type: "result", output, final_output: output, exit_code: 0, model: cmd.model, session_id: id, steps: step, usage, tool_calls: calls})?)
    }
    return
  }
  fail "exhausted"
}

## Hold the exclusive writer through all provider and tool effects.
export proc run_turn(cmd: identity.Ask) {
  let id = cmd.resume ?? random.secure_bytes(16)?.hex()
  fail "invalid session identity" unless rx"^[0-9a-f]{32}$".matches(id)
  within cmd.timeout {
    if cmd.save {
      let _writer = fs.lock(cmd.home / f"writer-{id}.lock", nonblocking: true, mode: 0o600) ?? { |cause| return Err(TurnError.Session(cause)) }
      let state = store.begin(cmd.home, f"{fs.cwd()?.resolve()?}", id, identity.provider_name(cmd.route), cmd.model, cmd.resume != null) ?? { |cause| return Err(TurnError.Session(cause)) }
      execute(cmd, id, state)
    } else {
      execute(cmd, id, null)
    }
  }
  Ok(())
}
