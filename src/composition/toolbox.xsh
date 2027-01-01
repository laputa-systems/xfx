##! Native structured Code Mode: one toolbox tool to search, open and run MCP and built-in tools.

use composition.mcp_call
use json
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use tools.edit
use tools.read
use tools.shell

const MAX_LIMIT = 20
const DEFAULT_LIMIT = 10
const MAX_TEXT = 24576
const ALLOWED_KEYS = ["open", "run", "search", "arguments", "server", "limit"]

const INTRO = "Tools you can search, open or run through the toolbox tool are listed below.\nUse toolbox with search to find tools by name or words, with open to see a tool's arguments or list an MCP server's tools, and with run to run a tool by its name with its arguments.\n"

## Model-visible outcome of one toolbox action.
export type Outcome = {success: Bool, text: Str}

## OpenAI function schema for the toolbox tool.
export proc schema() -> Map[Any] {
  {
    type: "function",
    function: {
      name: "toolbox",
      description: "Search, open and run tools that the toolbox menu lists. Give exactly one of search (find tools by name or words), open (see a tool's arguments or list one MCP server's tools), or run (run a tool by its name with its arguments).",
      parameters: {
        type: "object",
        properties: {
          search: {type: "string", description: "Words or a tool or server name to find."},
          open: {type: "string", description: "A tool name or an MCP server name to open."},
          run: {type: "string", description: "The tool name to run."},
          server: {type: "string", description: "Restrict a search to one MCP server."},
          limit: {type: "integer", description: "Most search results, from 1 to 20."},
          arguments: {type: "object", description: "The run tool's arguments."},
        },
        additionalProperties: false,
      },
    },
  }
}

## The model-visible toolbox menu for a prepared host, or "" when it lists nothing.
export pure menu(host: children.Host) -> Str {
  return "" if host.children.is_empty()
  var lines = [INTRO.trim(), "<toolbox>", "MCP servers"]
  for child in host.children {
    let names = [tool.exposed for tool in child.tools]
    if names.is_empty() {
      lines += [f"- {child.server}"]
    } else {
      lines += [f"- {child.server} ({names.len()} tools): " + names.join(", ")]
    }
  }
  lines += ["</toolbox>"]
  lines.join("\n") + "\n"
}

proc tool_description(tool: children.Tool) -> Str {
  let function_value = tool.schema.get("function") ?? null
  if let Ok(fields) = function_value.require(Map[Any]) {
    if let Ok(text) = (fields.get("description") ?? null).require(Str) {
      return text
    }
  }
  ""
}

proc tool_parameters(tool: children.Tool) -> Any {
  let function_value = tool.schema.get("function") ?? null
  if let Ok(fields) = function_value.require(Map[Any]) {
    if let Ok(parameters) = (fields.get("parameters") ?? null).require(Map[Any]) {
      return parameters
    }
  }
  {type: "object"}
}

proc failure(kind: Str, reason: Str, message: Str, tool_name: Str) -> Outcome {
  let text = json.encode({error: {type: kind, reason: reason, message: message, denied: kind == "tool_permission_denied", tool_name: tool_name}}) ?? "{}"
  Outcome(false, text)
}

proc denied(tool_name: Str) -> Outcome {
  failure("tool_permission_denied", "policy_denied", "", tool_name)
}

proc truncated(text: Str) -> Str {
  return text when text.byte_len() <= MAX_TEXT
  text.byte_slice(0, length: MAX_TEXT)
}

proc text_field(fields: Map[Any], key: Str) -> Result[Str, Outcome] {
  let value = fields.get(key) ?? null
  if value is Str {
    let text = value.require(Str) ?? { |_| return Err(failure("tool_argument_error", "invalid_argument", f"toolbox {key} must be a string", "toolbox")) }
    return Ok(text)
  }
  Err(failure("tool_argument_error", "invalid_argument", f"toolbox {key} must be a string", "toolbox"))
}

proc action_of(fields: Map[Any]) -> Result[Str, Outcome] {
  var chosen = ""
  var count = 0
  for key in ["open", "run", "search"] {
    if key in fields {
      let value = fields.get(key) ?? null
      if !(value is Str) {
        return Err(failure("tool_argument_error", "invalid_argument", f"toolbox {key} must be a string", "toolbox"))
      }
      let text = value.require(Str) ?? ""
      if text.trim().is_empty() {
        return Err(failure("tool_argument_error", "invalid_argument", f"toolbox {key} must not be empty", "toolbox"))
      }
      chosen = key
      count += 1
    }
  }
  return Err(failure("tool_argument_error", "missing_action", "toolbox needs one of open, run, or search", "toolbox")) when count == 0
  return Err(failure("tool_argument_error", "multiple_actions", "toolbox takes exactly one of open, run, or search", "toolbox")) when count > 1
  Ok(chosen)
}

proc search_outcome(host: children.Host, query: Str, server_filter: Str, limit: Int) -> Outcome {
  let terms = [term.lower() for term in query.lower().split(separator: " ") if !term.is_empty()]
  let rows = collect {
    for child in host.children {
      continue when !server_filter.is_empty() and child.server != server_filter
      for tool in child.tools {
        let description = tool_description(tool)
        let haystack = (child.server + " " + tool.name + " " + tool.exposed + " " + description).lower()
        var matched = !terms.is_empty()
        for term in terms {
          if haystack.find(term) == null { matched = false }
        }
        if matched {
          yield {name: tool.exposed, server: child.server, tool: tool.name, description: description}
        }
      }
    }
  }
  let shown = if rows.len() > limit { rows[0..limit] } else { rows }
  let text = json.encode({query: query, total: rows.len(), tools: shown}) ?? "{}"
  Outcome(true, truncated(text))
}

proc open_outcome(host: children.Host, target: Str) -> Outcome {
  for child in host.children {
    if child.server == target {
      let tools = [{name: tool.exposed, description: tool_description(tool), parameters: tool_parameters(tool)} for tool in child.tools]
      let text = json.encode({server: child.server, tools: tools}) ?? "{}"
      return Outcome(true, truncated(text))
    }
  }
  for child in host.children {
    for tool in child.tools {
      if tool.exposed == target or tool.name == target {
        let text = json.encode({tool: {name: tool.exposed, server: child.server, tool: tool.name, description: tool_description(tool), parameters: tool_parameters(tool)}}) ?? "{}"
        return Outcome(true, truncated(text))
      }
    }
  }
  failure("tool_argument_error", "unknown_tool", f"No tool named {target}", target)
}

proc builtin_kind(name: Str) -> Str {
  return "read" when name == "read_file"
  return "edit" when name == "write_file" or name == "edit_file"
  return "shell" when name == "shell"
  ""
}

proc path_candidate(fields: Map[Any]) -> Str? {
  return null when "path" not in fields
  let raw = fields.get("path") ?? null
  if let Ok(value) = raw.require(Str) {
    return value when permission.valid_path(value)
  }
  null
}

proc run_builtin(call_id: Str, target: Str, arguments: Str, rules: permission.Scope, watch: shell.Cancel?, bridge: mcp_call.Bridge?) -> Result[Outcome, Error] {
  if target == "read_file" {
    let call = read.perform(call_id, target, arguments, rules)?
    return Ok(Outcome(call.success, call.result.text))
  }
  if target == "write_file" or target == "edit_file" {
    let call = edit.perform(call_id, target, arguments)?
    return Ok(Outcome(call.success, call.result.text))
  }
  let call = shell.perform(call_id, target, arguments, watch, bridge)?
  Ok(Outcome(call.success, call.result.text))
}

proc run_outcome(call_id: Str, host: children.Host, target: Str, args_map: Map[Any], policy: Map[Any], tools: List[Str], rules: permission.Scope, mode: pmode.Mode, watch: shell.Cancel?, bridge: mcp_call.Bridge?) -> Result[Outcome, Error] {
  for child in host.children {
    for tool in child.tools {
      if tool.exposed == target {
        let decision = permission.decide_mode(mode, policy, target, null)
        return Ok(denied(target)) when decision != .Allow
        let cancel_path: Path? = watch?.cancel
        match children.call(host, target, args_map, cancel_path) {
          Ok(result) => { return Ok(Outcome(result.success, truncated(result.text))) }
          Err(problem) => { return Ok(failure("tool_error", "mcp_error", problem.message, target)) }
        }
      }
    }
  }
  let kind = builtin_kind(target)
  if !kind.is_empty() {
    if target not in tools {
      return Ok(failure("tool_argument_error", "unknown_tool", f"No tool named {target}", target))
    }
    let candidate = if kind == "read" or kind == "edit" { path_candidate(args_map) } else { null }
    let key = if kind == "read" { "read" } else if kind == "edit" { "edit" } else { "shell" }
    let decision = permission.decide_mode(mode, policy, key, candidate)
    return Ok(denied(target)) when decision != .Allow
    let encoded = json.encode(args_map) ?? "{}"
    return run_builtin(call_id, target, encoded, rules, watch, bridge)
  }
  Ok(failure("tool_argument_error", "unknown_tool", f"No tool named {target}", target))
}

## Evaluate one toolbox call: search or open the menu, or run one tool under the policy.
export proc perform(call_id: Str, arguments: Str, host: children.Host, policy: Map[Any], tools: List[Str], rules: permission.Scope, mode: pmode.Mode, watch: shell.Cancel? = null, bridge: mcp_call.Bridge? = null) -> Result[Outcome, Error] {
  fail "invalid tool call id" if call_id.is_empty()
  guard let decoded = json.decode(arguments) else {
    return Ok(failure("tool_argument_error", "invalid_json", "toolbox arguments must be valid JSON", "toolbox"))
  }
  var fields: Map[Any] = {}
  if let Ok(found) = decoded.require(Map[Any]) { fields = found } else {
    return Ok(failure("tool_argument_error", "invalid_arguments", "toolbox arguments must be a JSON object", "toolbox"))
  }
  for key in fields.keys() {
    if key not in ALLOWED_KEYS {
      return Ok(failure("tool_argument_error", "unexpected_argument", "toolbox accepts only open, run, search, arguments, server and limit", "toolbox"))
    }
  }
  var action = ""
  match action_of(fields) {
    Ok(found) => { action = found }
    Err(outcome) => { return Ok(outcome) }
  }
  if action != "run" and "arguments" in fields {
    return Ok(failure("tool_argument_error", "unexpected_argument", "toolbox arguments goes with run", "toolbox"))
  }
  if action != "search" and ("server" in fields or "limit" in fields) {
    return Ok(failure("tool_argument_error", "unexpected_argument", "toolbox server and limit go with search", "toolbox"))
  }
  if action == "search" {
    let query = text_field(fields, "search") ?? { |outcome| return Ok(outcome) }
    var server_filter = ""
    if "server" in fields {
      server_filter = text_field(fields, "server") ?? { |outcome| return Ok(outcome) }
    }
    var limit = DEFAULT_LIMIT
    if "limit" in fields {
      let raw_limit = fields.get("limit") ?? null
      if raw_limit is Int {
        let wanted = raw_limit
        limit = if wanted < 1 { 1 } else if wanted > MAX_LIMIT { MAX_LIMIT } else { wanted }
      } else {
        return Ok(failure("tool_argument_error", "invalid_argument", "toolbox limit must be an integer", "toolbox"))
      }
    }
    return Ok(search_outcome(host, query, server_filter, limit))
  }
  if action == "open" {
    let target = text_field(fields, "open") ?? { |outcome| return Ok(outcome) }
    return Ok(open_outcome(host, target))
  }
  let target = text_field(fields, "run") ?? { |outcome| return Ok(outcome) }
  var args_map: Map[Any] = {}
  if "arguments" in fields {
    let raw_arguments = fields.get("arguments") ?? null
    if let Ok(found) = raw_arguments.require(Map[Any]) { args_map = found } else {
      return Ok(failure("tool_argument_error", "invalid_argument", "toolbox arguments must be a JSON object", "toolbox"))
    }
  }
  run_outcome(call_id, host, target, args_map, policy, tools, rules, mode, watch, bridge)
}

## Whether the toolbox tool is offered under the current policy and permission mode.
export proc offered(mode: pmode.Mode, policy: Map[Any], tools: List[Str]) -> Bool {
  return false unless "toolbox" in tools
  permission.decide_mode(mode, policy, "toolbox", null) != .Deny
}

## The system prompt addition that lists the toolbox menu, or "" when it is not offered or empty.
export proc system_text(host: children.Host, policy: Map[Any], tools: List[Str], mode: pmode.Mode) -> Str {
  return "" unless offered(mode, policy, tools)
  menu(host)
}
