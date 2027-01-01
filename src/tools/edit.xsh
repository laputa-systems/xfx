##! Bounded file creation and unique replacement tools.

use fs
use permission.rules as permission

const MAX_CONTENT = 1048576

## Tool result text, its UTF-8 byte length, and truncation state.
export type ResultText = {text: Str, bytes: Int, truncated: Bool}

## Recorded tool call with normalized arguments and result text.
export type Call = {name: Str, call_id: Str, success: Bool, arguments: Map[Any], result: ResultText}

type SchemaProperty = {type: Str}
type SchemaProperties = {path: SchemaProperty, content: SchemaProperty}
type SchemaParameters = {type: Str, properties: SchemaProperties, required: List[Str], additionalProperties: Bool}
type SchemaFunction = {name: Str, description: Str, parameters: SchemaParameters}
type ToolSchema = {type: Str, function: SchemaFunction}

type EditProperty = {type: Str}
type EditProperties = {path: EditProperty, old_string: EditProperty, new_string: EditProperty}
type EditParameters = {type: Str, properties: EditProperties, required: List[Str], additionalProperties: Bool}
type EditFunction = {name: Str, description: Str, parameters: EditParameters}
type EditSchema = {type: Str, function: EditFunction}

## OpenAI function schema for write_file.
export proc write_schema() -> ToolSchema {
  {type: "function", function: {name: "write_file", description: "Create a file, or overwrite one, with the complete content given.", parameters: {type: "object", properties: {path: {type: "string"}, content: {type: "string"}}, required: ["path", "content"], additionalProperties: false}}}
}

## OpenAI function schema for edit_file.
export proc edit_schema() -> EditSchema {
  {type: "function", function: {name: "edit_file", description: "Replace old_string with new_string in an existing file. old_string must match the file exactly, including whitespace, and appear exactly once.", parameters: {type: "object", properties: {path: {type: "string"}, old_string: {type: "string"}, new_string: {type: "string"}}, required: ["path", "old_string", "new_string"], additionalProperties: false}}}
}

pure tool_result(call_id: Str, name: Str, success: Bool, arguments: Map[Any], text: Str) -> Call {
  let result = ResultText(text, bytes.from_text(text).len(), false)
  Call(name:, call_id:, success:, arguments:, result:)
}

proc failure(call_id: Str, name: Str, arguments: Map[Any], kind: Str, reason: Str, message: Str) -> Result[Call, Error] {
  let text = json.encode({error: {type: kind, reason: reason, denied: false, tool_name: name, message: message}}) ?
  Ok(tool_result(call_id, name, false, arguments, text))
}

proc bounds(raw: Any, limit: Int) -> Bool {
  if let Ok(text) = raw.require(Str) {
    bytes.from_text(text).len() <= limit
  } else {
    false
  }
}

proc open_root(root: Path?) -> Result[FsRoot, Error] {
  if let chosen = root { fs.open_root(chosen) } else { fs.open_root(p".") }
}

proc write_file(call_id: Str, name: Str, fields: Map[Any], root: Path?) -> Result[Call, Error] {
  if "path" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_path", "write_file requires the path argument")
  }
  if "content" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_content", "write_file requires the content argument")
  }
  if fields.keys().len() != 2 {
    return failure(call_id, name, fields, "tool_argument_error", "unexpected_argument", "write_file accepts only path and content")
  }
  let raw_path = fields.get("path") ?? null
  let raw_content = fields.get("content") ?? null
  var path = ""
  if let Ok(value) = raw_path.require(Str) { path = value } else { return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "write_file path must be a string") }
  if !permission.valid_path(path) {
    return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "write_file path must be a relative path without NUL, empty, . or .. components")
  }
  var content = ""
  if let Ok(value) = raw_content.require(Str) { content = value } else { return failure(call_id, name, fields, "tool_argument_error", "invalid_content", "write_file content must be a string") }
  if !bounds(raw_content, MAX_CONTENT) {
    return failure(call_id, name, fields, "tool_edit_error", "content_too_large", "write_file content exceeds 1048576 bytes")
  }
  guard let relative = fp"{path}".require(RelPath) else {
    return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "write_file path must be a relative path without NUL, empty, . or .. components")
  }
  guard let opened = open_root(root) else {
    return failure(call_id, name, fields, "tool_write_error", "write_failed", "write_file could not open the workspace")
  }
  match opened.write_atomic(relative, content, mode: 0o644, replace: "regular_or_absent") {
    Ok(_) => Ok(tool_result(call_id, name, true, fields, f"wrote {path} ({bytes.from_text(content).len()} bytes)"))
    Err(_) => failure(call_id, name, fields, "tool_write_error", "write_failed", "write_file could not write the requested file")
  }
}

proc edit_file(call_id: Str, name: Str, fields: Map[Any], root: Path?) -> Result[Call, Error] {
  if "path" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_path", "edit_file requires the path argument")
  }
  if "old_string" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_old_string", "edit_file requires the old_string argument")
  }
  if "new_string" not in fields {
    return failure(call_id, name, fields, "tool_argument_error", "missing_new_string", "edit_file requires the new_string argument")
  }
  if fields.keys().len() != 3 {
    return failure(call_id, name, fields, "tool_argument_error", "unexpected_argument", "edit_file accepts only path, old_string and new_string")
  }
  let raw_path = fields.get("path") ?? null
  var path = ""
  if let Ok(value) = raw_path.require(Str) { path = value } else { return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "edit_file path must be a string") }
  if !permission.valid_path(path) {
    return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "edit_file path must be a relative path without NUL, empty, . or .. components")
  }
  let raw_old = fields.get("old_string") ?? null
  var old_text = ""
  if let Ok(value) = raw_old.require(Str) { old_text = value } else { return failure(call_id, name, fields, "tool_argument_error", "invalid_old_string", "edit_file old_string must be a string") }
  if old_text.is_empty() {
    return failure(call_id, name, fields, "tool_argument_error", "invalid_old_string", "edit_file old_string must not be empty")
  }
  if !bounds(raw_old, MAX_CONTENT) {
    return failure(call_id, name, fields, "tool_edit_error", "old_string_too_large", "edit_file old_string exceeds 1048576 bytes")
  }
  let raw_new = fields.get("new_string") ?? null
  var new_text = ""
  if let Ok(value) = raw_new.require(Str) { new_text = value } else { return failure(call_id, name, fields, "tool_argument_error", "invalid_new_string", "edit_file new_string must be a string") }
  if !bounds(raw_new, MAX_CONTENT) {
    return failure(call_id, name, fields, "tool_edit_error", "new_string_too_large", "edit_file new_string exceeds 1048576 bytes")
  }
  guard let relative = fp"{path}".require(RelPath) else {
    return failure(call_id, name, fields, "tool_argument_error", "invalid_path", "edit_file path must be a relative path without NUL, empty, . or .. components")
  }
  guard let opened = open_root(root) else {
    return failure(call_id, name, fields, "tool_edit_error", "edit_failed", "edit_file could not open the workspace")
  }
  var data = bytes.from_text("")
  if let Ok(value) = opened.read_regular(relative, max_bytes: MAX_CONTENT) { data = value.data } else { return failure(call_id, name, fields, "tool_edit_error", "read_failed", "edit_file could not read the requested file") }
  var current = ""
  if let Ok(value) = data.utf8() { current = value } else { return failure(call_id, name, fields, "tool_edit_error", "invalid_utf8", "edit_file file is not valid UTF-8") }
  var first = -1
  if let found = current.find(old_text) { first = found } else { return failure(call_id, name, fields, "tool_edit_error", "old_string_missing", "edit_file old_string was not found in the file") }
  let after = first + old_text.byte_len()
  if current.find(old_text, start: after) != null {
    return failure(call_id, name, fields, "tool_edit_error", "old_string_ambiguous", "edit_file old_string appears more than once; include more surrounding text")
  }
  let prefix = current.byte_slice(0, first)
  let suffix = current.byte_slice(after, current.byte_len() - after)
  let replaced = prefix + new_text + suffix
  if bytes.from_text(replaced).len() > MAX_CONTENT {
    return failure(call_id, name, fields, "tool_edit_error", "result_too_large", "edit_file result exceeds 1048576 bytes")
  }
  match opened.write_atomic(relative, replaced, mode: 0o644, replace: "regular_or_absent") {
    Ok(_) => Ok(tool_result(call_id, name, true, fields, f"edited {path}"))
    Err(_) => failure(call_id, name, fields, "tool_write_error", "write_failed", "edit_file could not write the requested file")
  }
}

## Perform one write_file or edit_file call with explicit argument validation.
export proc perform(id: Str, name: Str, arguments: Str, root: Path? = null) -> Result[Call, Error] {
  fail "unsupported tool request" unless name == "write_file" or name == "edit_file"
  fail "invalid tool call id" if id.is_empty()
  guard let decoded = json.decode(arguments) else {
    let fallback = if name == "write_file" { "write_file arguments must be valid JSON" } else { "edit_file arguments must be valid JSON" }
    return failure(id, name, {}, "tool_argument_error", "invalid_json", fallback)
  }
  var fields: Map[Any] = {}
  if let Ok(value) = decoded.require(Map[Any]) { fields = value } else { return failure(id, name, {}, "tool_argument_error", "invalid_arguments", f"{name} arguments must be a JSON object") }
  if name == "write_file" {
    write_file(id, name, fields, root)
  } else {
    edit_file(id, name, fields, root)
  }
}
