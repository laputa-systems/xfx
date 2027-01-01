##! Effect executors for the serializable turn reducer.

use composition.mcp_call
use composition.toolbox
use config.identity
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use provider.client
use provider.wire
use session.admission
use time
use tools.edit
use tools.read
use tools.shell
use turn.step

proc header_value(entry: Any) -> Result[client.Header, Error] {
  let fields = entry.require(Map[Any])?
  let name = fields.get("name")?.require(Str)?
  let value = fields.get("value")?.require(Str)?
  Ok(client.Header(name:, value:))
}

proc request_of(payload: Map[Any]) -> Result[client.Request, Error] {
  let raw_headers = payload.get("headers")?.require(List[Any])?
  let headers = [header_value(entry)? for entry in raw_headers]
  let body = payload.get("body") ?? ""
  var body_text = ""
  if let Ok(found) = body.require(Str) { body_text = found }
  Ok(client.Request(headers:, body: body_text))
}

## Send one serialized provider submission and return its recorded reply. progress (a file) receives
## streamed text deltas and retry/rejection records; retries counts transient retries after the first try.
export proc run_submit(effect: step.Effect, cancel: Path?, deadline: Int?, global_cancel: Path?, progress: Path? = null, retries: Int = 0) -> Result[step.Finding, Error] {
  fail "unexpected submit operation" unless effect.operation == "provider.submit"
  let payload = effect.payload
  let outbound = request_of(payload)?
  let url = payload.get("url")?.require(Str)?
  let timeout_ms = payload.get("timeout_ms")?.require(Int)?
  let model = payload.get("model")?.require(Str)?
  let gateway_value = payload.get("gateway") ?? false
  let retryable_value = payload.get("retryable") ?? false
  let responses_value = payload.get("responses") ?? false
  let is_gateway = gateway_value.require(Bool) ?? false
  let retry_value = retryable_value.require(Bool) ?? false
  let is_responses = responses_value.require(Bool) ?? false
  let reply = execute_request(url, timeout_ms, model, is_gateway, is_responses, outbound, retry_value, cancel, deadline, global_cancel, progress, retries)?
  Ok(.Applied(step.reply_record(reply)))
}

proc execute_request(url: Str, timeout_ms: Int, model: Str, gateway: Bool, responses: Bool, outbound: client.Request, retryable: Bool, cancel: Path?, deadline: Int?, global_cancel: Path?, progress: Path? = null, retries: Int = 0) -> Result[wire.Reply, Error] {
  if cancel == null and deadline == null and global_cancel == null {
    return client.exchange_request(url, time.millis(timeout_ms), model, gateway, outbound, retryable, responses, null, null, null, progress, retries)
  }
  var outcome: Result[wire.Reply, Error] = Ok(wire.Reply(text: "", calls: [], inputs: 0, outputs: 0, accounted: false, limited: false))
  let work = [0, 1].to_queue()
  for result in work |> par-map(jobs: 2) { |index|
    if index == 0 {
      client.exchange_request(url, time.millis(timeout_ms), model, gateway, outbound, retryable, responses, cancel, deadline, global_cancel, progress, retries)
    } else {
      await_cancel(cancel, deadline, global_cancel)
    }
  } {
    outcome = result
    break
  }
  outcome
}

proc await_cancel(cancel: Path?, deadline: Int?, global_cancel: Path?) -> Result[wire.Reply, Error] {
  loop {
    match wire.watch(cancel, deadline, global_cancel) {
      Ok(_) => { let _ = time.sleep(10ms) }
      Err(cause) => return Err(cause)
    }
  }
}

proc failure_text(kind: Str, reason: Str, message: Str, tool_name: Str) -> Str {
  json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: tool_name}}) ?? "{}"
}

proc denied_text(tool_name: Str) -> Str {
  json.encode({error: {type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: tool_name}}) ?? "{}"
}

pure payload_map(payload: Map[Any]) -> Map[Any] {
  if let Ok(found) = (payload.get("parsed") ?? null).require(Map[Any]) { found } else { {} }
}

## Perform one serialized tool effect using the existing tool and MCP implementations.
export proc run_tool(effect: step.Effect, host: children.Host, watch: shell.Cancel? = null, bridge: mcp_call.Bridge? = null, scope: admission.Scope? = null) -> Result[step.ToolOutcome, Error] {
  let payload = effect.payload
  let call_id = payload.get("call_id")?.require(Str)?
  let name = payload.get("name")?.require(Str)?
  let arguments = payload.get("arguments")?.require(Str)?
  let kind = payload.get("kind")?.require(Str)?
  let decision = payload.get("decision")?.require(Str)?
  let reason = payload.get("reason")?.require(Str) ?? ""
  let parsed = payload_map(payload)
  if kind == "read" {
    let declared = (payload.get("rules") ?? null).require(permission.Scope)? ?? permission.Scope(false, [])
    let rules = if decision == "allow" { declared } else { permission.Scope(false, []) }
    var root: Path? = null
    if let scoped = scope { root = fp"{scoped.worktree}" }
    let call = read.perform(call_id, name, arguments, rules, root)?
    let {success: call_success, result: {text: call_text, ..}, ..} = call
    return Ok(step.ToolOutcome(arguments: call.arguments, success: call_success, text: call_text))
  }
  if kind == "toolbox" and decision == "allow" {
    let policy = (payload.get("policy") ?? null).require(Map[Any]) ?? {}
    let nested_tools = collect {
      if let Ok(items) = (payload.get("tools") ?? []).require(List[Any]) {
        for item in items {
          if let Ok(found) = item.require(Str) { yield found }
        }
      }
    }
    let declared_rules = (payload.get("rules") ?? null).require(permission.Scope)? ?? permission.Scope(false, [])
    var mode = pmode.Ask
    if let Ok(found) = (payload.get("permission_mode") ?? null).require(pmode.Mode) { mode = found }
    let outcome = toolbox.perform(call_id, arguments, host, policy, nested_tools, declared_rules, mode, watch, bridge)?
    return Ok(step.ToolOutcome(arguments: parsed, ...outcome))
  }
  if kind == "mcp" and decision == "allow" {
    let cancel_path: Path? = watch?.cancel
    let result = children.call(host, name, parsed, cancel_path)?
    let {success: mcp_success, text: mcp_text, ..} = result
    return Ok(step.ToolOutcome(arguments: parsed, success: mcp_success, text: mcp_text))
  }
  if kind == "edit" and decision == "allow" {
    var root: Path? = null
    if let scoped = scope {
      if let Ok(raw_path) = (parsed.get("path") ?? null).require(Str) {
        if permission.valid_path(raw_path) and !admission.allowed_write(scoped, raw_path) {
          let text = admission.denied_text(name, raw_path, scoped)
          return Ok(step.ToolOutcome(arguments: parsed, success: false, text:))
        }
      }
      root = fp"{scoped.worktree}"
    }
    let call = edit.perform(call_id, name, arguments, root)?
    let {success: call_success, result: {text: call_text, ..}, ..} = call
    return Ok(step.ToolOutcome(arguments: call.arguments, success: call_success, text: call_text))
  }
  if kind == "shell" and decision == "allow" {
    var root: Path? = null
    if let scoped = scope { root = fp"{scoped.worktree}" }
    let call = shell.perform(call_id, name, arguments, watch, bridge, root)?
    let {success: call_success, result: {text: call_text, ..}, ..} = call
    return Ok(step.ToolOutcome(arguments: call.arguments, success: call_success, text: call_text))
  }
  if decision == "invalid" {
    let target = if kind == "shell" { "shell" } else { name }
    let message = if reason == "invalid_json" { f"{target} arguments must be valid JSON" } else { f"{target} arguments must be a JSON object" }
    let text = failure_text("tool_argument_error", reason, message, target)
    return Ok(step.ToolOutcome(arguments: parsed, success: false, text:))
  }
  Ok(step.ToolOutcome(arguments: parsed, success: false, text: denied_text(name)))
}
