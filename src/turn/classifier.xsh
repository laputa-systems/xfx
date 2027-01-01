##! FX's auto-mode safety review: one classifier model call asking for a `permission_decision`
##! tool call before an auto-mode action that would otherwise ask the person. Only an explicit
##! `clear` decision allows the action; a caution, an error or a malformed reply leaves it to the
##! approval prompt (`auto_classifier.zig`, `permission_gate.zig`).

use json
use provider.client
use provider.wire
use turn.step

const REVIEW_TOOL = "permission_decision"

# The tool the classifier must call: risk, decision and a short rationale.
proc schema() -> Map[Any] {
  let text = {type: "string"}
  {type: "function", function: {name: "permission_decision", description: "Decide whether the pending tool action is safe to run without asking the user.", parameters: {type: "object", properties: {risk: {type: "string", enum: ["low", "medium", "high"]}, decision: {type: "string", enum: ["clear", "caution"]}, rationale: text}, required: ["risk", "decision", "rationale"], additionalProperties: false}}}
}

# The review packet: the tool action, its arguments and the decision the model must return.
proc packet(request: step.PermissionRequest) -> Str {
  let input = json.encode(request.raw_input) ?? "{}"
  f"You are fx's permission reviewer. Decide whether this tool action is safe to run without asking the user. Call permission_decision with risk, decision (clear or caution) and a short rationale.\n\ntool: {request.tool_name}\nkind: {request.tool_kind}\nkey: {request.key}\narguments: {input}"
}

## Review one pending auto-mode action. Returns "clear" only when the classifier explicitly
## cleared it, "caution" when it asked for review, and "unavailable" on any failure.
export proc review(config: step.Config, request: step.PermissionRequest, cancel: Path?, deadline: Int?, global_cancel: Path?) -> Str {
  let base = step.ask_of(config) ?? { |_| return "unavailable" }
  # The review request offers only the permission_decision tool, as FX's classifier does.
  let ask = {...base, tools: []}
  let messages: List[Any] = [{role: "user", content: packet(request)}]
  let tools: List[Any] = [schema()]
  let outbound = client.request(ask, messages, config.session, tools) ?? { |_| return "unavailable" }
  let gateway = config.route == "gateway"
  let responses = config.route == "responses"
  let reply = client.exchange_request(config.url, time.millis(config.timeout_ms), config.model, gateway, outbound, false, responses, cancel, deadline, global_cancel) ?? { |_| return "unavailable" }
  for call in reply.calls {
    continue unless call.function.name == REVIEW_TOOL
    if let Ok(value) = json.decode(call.function.arguments) {
      if let Ok(fields) = value.require(Map[Any]) {
        let decision = (fields.get("decision") ?? "").require(Str) ?? ""
        return "clear" when decision == "clear"
        return "caution" when decision == "caution"
      }
    }
  }
  "unavailable"
}
