##! Bounded read_file tool with explicit read permission checks.

use permission.rules as permission

## Tool result text, its UTF-8 byte length, and truncation state.
export type ResultText = {text: Str, bytes: Int, truncated: Bool}

## Recorded tool call with normalized arguments and result text.
export type Call = {name: Str, call_id: Str, status: Str, arguments: Map[Any], result: ResultText}

type SchemaProperty = {type: Str}
type SchemaProperties = {path: SchemaProperty}
type SchemaParameters = {type: Str, properties: SchemaProperties, required: List[Str], additionalProperties: Bool}
type SchemaFunction = {name: Str, parameters: SchemaParameters}

## OpenAI function-tool schema for read_file.
export type ToolSchema = {type: Str, function: SchemaFunction}

type ReadFailure = {reason: Str, message: Str}

## Returns the OpenAI read_file function schema, encodable as JSON.
export proc schema() -> ToolSchema {
  {type: "function", function: {name: "read_file", parameters: {type: "object", properties: {path: {type: "string"}}, required: ["path"], additionalProperties: false}}}
}

pure tool_result(call_id: Str, name: Str, status: Str, arguments: Map[Any], text: Str) -> Call {
  let result = ResultText(text, bytes.from_text(text).len(), false)
  Call(name:, call_id:, status:, arguments:, result:)
}

proc failure(call_id: Str, name: Str, arguments: Map[Any], kind: Str, reason: Str, message: Str) -> Result[Call, Error] {
  let text = json.encode({error: {type: kind, reason: reason, denied: false, tool_name: "read_file", message: message}})?
  Ok(tool_result(call_id, name, "error", arguments, text))
}

proc denial(call_id: Str, name: Str, arguments: Map[Any]) -> Result[Call, Error] {
  let text = json.encode({error: {type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: "read_file"}})?
  Ok(tool_result(call_id, name, "error", arguments, text))
}

pure read_failure(error: Error) -> ReadFailure {
  if error is NotFound {
    return ReadFailure(reason: "file_not_found", message: "read_file could not find the requested file")
  }
  if error is PermissionDenied {
    return ReadFailure(reason: "permission_denied", message: "read_file was denied by the host")
  }
  if error.message.find("exceeds max_bytes") != null {
    return ReadFailure(reason: "file_too_large", message: "read_file file exceeds 16384 bytes")
  }
  ReadFailure(reason: "read_failed", message: "read_file could not read the requested file")
}

proc perform_arguments(call_id: Str, name: Str, fields: Map[Any], rules: Any) -> Result[Call, Error] {
  if "path" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_path", "read_file requires the path argument")
  }
  if fields.keys().len() != 1 {
    return failure(call_id, name, fields, "tool_argument_error", "unexpected_argument", "read_file accepts only the path argument")
  }
  let value = fields["path"]
  if value is Str {
    let path = value
    if !permission.valid_path(path) {
      return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "read_file path must be a relative path without NUL, empty, . or .. components")
    }
    return denial(call_id, name, fields) unless permission.permitted(path, rules)
    guard let relative = fp"{path}".require(RelPath) else {
      return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "read_file path must be a relative path without NUL, empty, . or .. components")
    }
    guard let root = fs.open_root(p".") else {
      return failure(call_id, name, fields, "tool_read_error", "read_failed", "read_file could not read the requested file")
    }
    let fetched = root.read_regular(relative, max_bytes: 16384)
    let snapshot = fetched ?? { |error|
      let detail = read_failure(error)
      return failure(call_id, name, fields, "tool_read_error", detail.reason, detail.message)
    }
    guard let content = snapshot.data.utf8() else {
      return failure(call_id, name, fields, "tool_read_error", "invalid_utf8", "read_file file is not valid UTF-8")
    }
    let lines = content.lines()
    let numbered = [f"{i + 1}\t{lines[i]}" for i in range(lines.len())]
    let text = f"<path>{path}</path>\n<content>\n{numbered.join("\n")}\n</content>"
    return Ok(tool_result(call_id, name, "success", fields, text))
  }
  let text = "read_file field \"path\" must be a string"
  Ok(tool_result(call_id, name, "error", fields, text))
}

## Performs one read_file call and reports a recorded Call.
##
## The call_id is `id`, the tool name must be `read_file`, and `arguments` is
## a JSON object string. `rules` is the read permission setting: the string
## `allow` or a map from exact relative paths to `allow`; every other string,
## rule value, permission error, unknown type, missing rule, `ask` and `deny`
## deny. Workspace content never grants authority.
##
## Status is `success` for numbered `<path>` and `<content>` text, or `error`.
## Valid successes number each line as `N<TAB>line` in `<content>`.
## `Call.arguments` holds the decoded object fields, or `{}` when the
## arguments text is not a JSON object.
## Policy denial is JSON with one `error` object: `type` is
## `tool_permission_denied`, `reason` is `policy_denied`, `denied` is true, and
## `tool_name` is `read_file`.
## A non-string path text is exactly `read_file field "path" must be a string`.
## Other failures are JSON with one `error` object containing `type`, `reason`,
## `denied` false, `tool_name` `read_file`, and a fixed `message`.
## `tool_argument_error` messages and reasons are:
## `invalid_json`: `read_file arguments must be valid JSON`;
## `invalid_arguments`: `read_file arguments must be a JSON object`;
## `missing_path`: `read_file requires the path argument`;
## `unexpected_argument`: `read_file accepts only the path argument`;
## `invalid_path`: `read_file path must be a relative path without NUL, empty, . or .. components`.
## `tool_read_error` messages and reasons are:
## `file_not_found`: `read_file could not find the requested file`;
## `permission_denied`: `read_file was denied by the host`;
## `file_too_large`: `read_file file exceeds 16384 bytes`;
## `invalid_utf8`: `read_file file is not valid UTF-8`;
## `read_failed`: `read_file could not read the requested file`.
## An unsupported tool name or empty call_id fails with `unsupported tool request`.
export proc perform(id: Str, name: Str, arguments: Str, rules: Any) -> Result[Call, Error] {
  fail "unsupported tool request" unless name == "read_file" and !id.is_empty()
  guard let decoded = json.decode(arguments) else {
    return failure(id, name, {}, "tool_argument_error", "invalid_json", "read_file arguments must be valid JSON")
  }
  if decoded is Map[Any] {
    let fields = decoded
    return perform_arguments(id, name, fields, rules)
  }
  failure(id, name, {}, "tool_argument_error", "invalid_arguments", "read_file arguments must be a JSON object")
}
