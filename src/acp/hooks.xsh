##! Projection hooks for ACP updates, permissions, cancellation and deadlines.

use acp.protocol
use config.identity
use json
use permission.rules as permission
use time
use turn.runtime

proc field_str(event: Map[Any], key: Str) -> Str {
  let value = event.get(key) ?? ""
  if let Ok(text) = value.require(Str) {
    text
  } else {
    ""
  }
}

proc emit_hook(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] {
  let _ = control
  let _ = mode
  let kind = field_str(event, "kind")
  if kind == "tool_start" {
    let raw_input: Any = event.get("arguments") ?? {}
    let update: Map[Any] = {
      sessionUpdate: "tool_call",
      toolCallId: field_str(event, "call_id"),
      name: field_str(event, "name"),
      kind: field_str(event, "tool_kind"),
      status: "pending",
      rawInput: raw_input,
    }
    let params: Map[Any] = {sessionId: session, update: update}
    protocol.notify("session/update", params)
  } else if kind == "tool_end" {
    let status = if field_str(event, "status") == "completed" { "completed" } else { "failed" }
    let text = field_str(event, "text")
    let content: List[Any] = [{type: "content", content: {type: "text", text: text}}]
    let update: Map[Any] = {
      sessionUpdate: "tool_call_update",
      toolCallId: field_str(event, "call_id"),
      status: status,
      content: content,
    }
    let params: Map[Any] = {sessionId: session, update: update}
    protocol.notify("session/update", params)
  } else if kind == "message" {
    let text = field_str(event, "text")
    let update: Map[Any] = {sessionUpdate: "agent_message_chunk", content: {type: "text", text: text}}
    let params: Map[Any] = {sessionId: session, update: update}
    protocol.notify("session/update", params)
  }
  Ok(())
}

proc session_mode(control: Path, session: Str) -> identity.SessionMode {
  let deny = identity.DenySession
  let file = control / f"session-{session}.json"
  return deny unless file.exists() ?? false
  let raw = file.read_text() ?? { |_| return deny }
  let decoded = json.decode(raw) ?? { |_| return deny }
  let fields = decoded.require(Map[Any]) ?? { |_| return deny }
  let mode = fields.get("mode") ?? null
  return deny unless mode is Str
  let text = mode.require(Str) ?? { |_| return deny }
  if let Ok(found) = identity.session_mode_of(text) {
    return found
  }
  deny
}

proc decide_hook(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error] {
  let rule = permission.decide(policy, key, path)
  return Ok(rule) when rule != .Ask
  return Ok(.Deny) when control == null or ! interactive
  let mode = session_mode(control, session)
  return Ok(.Deny) when mode != .AskSession
  let stamp = time.monotonic() ?? 0
  let request_id = f"perm-{session}-{stamp}"
  let display_name = if tool_name.is_empty() { key } else { tool_name }
  let display_kind = if tool_kind.is_empty() { "other" } else { tool_kind }
  var input_value: Any = raw_input
  let tool_call: Map[Any] = {toolCallId: request_id, name: display_name, kind: display_kind, status: "pending", rawInput: input_value}
  let options: List[Any] = [
    {optionId: "allow_once", name: "Allow once", kind: "allow_once"},
    {optionId: "reject_once", name: "Reject once", kind: "reject_once"},
  ]
  let params: Map[Any] = {sessionId: session, toolCall: tool_call, options: options}
  let request: Map[Any] = {jsonrpc: "2.0", id: request_id, method: "session/request_permission", params: params}
  protocol.send(request)
  let reply_file = control / f"reply-{request_id}"
  let cancel_file = control / f"cancel-{session}"
  let signal_file = control / "signal"
  loop {
    return Ok(.Cancel) when cancel_file.exists() ?? false
    return Ok(.Cancel) when signal_file.exists() ?? false
    if deadline != null {
      let now = time.monotonic() ?? 0
      return Ok(.Cancel) when now >= deadline
    }
    if reply_file.exists() ?? false {
      let raw = reply_file.read_text() ?? { |_| "" }
      match reply_file.remove() {
        Ok(_) => ()
        Err(_) => ()
      }
      let decoded = json.decode(raw) ?? { |_| return Ok(.Stop) }
      let message = decoded.require(Map[Any]) ?? { |_| return Ok(.Stop) }
      let result_value = message.get("result") ?? null
      return Ok(.Stop) unless result_value is Map[Any]
      let result = result_value.require(Map[Any]) ?? { |_| return Ok(.Stop) }
      let outcome_value = result.get("outcome") ?? null
      return Ok(.Stop) unless outcome_value is Map[Any]
      let outcome = outcome_value.require(Map[Any]) ?? { |_| return Ok(.Stop) }
      let kind_value = outcome.get("outcome") ?? null
      return Ok(.Stop) unless kind_value is Str
      let kind = kind_value.require(Str) ?? { |_| return Ok(.Stop) }
      return Ok(.Stop) when kind == "cancelled"
      if kind == "selected" {
        let option_value = outcome.get("optionId") ?? null
        return Ok(.Stop) unless option_value is Str
        let option = option_value.require(Str) ?? { |_| return Ok(.Stop) }
        return Ok(.Allow) when option == "allow_once"
        return Ok(.Deny) when option == "reject_once"
        return Ok(.Stop)
      }
      return Ok(.Stop)
    }
    time.sleep(10ms)
  }
}

proc cancelled_hook(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool {
  guard control != null else { return false }
  ((control / f"cancel-{session}").exists() ?? false) or ((control / "signal").exists() ?? false)
}

## Build the ACP projection hooks for the shared turn loop.
export proc project_hooks() -> runtime.Hooks {
  runtime.Hooks(emit: emit_hook, decide: decide_hook, cancelled: cancelled_hook)
}
