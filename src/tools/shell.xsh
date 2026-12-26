##! Bounded shell command tool with explicit permission metadata.

use composition.environment
use process

const MAX_COMMAND = 16384
const MAX_OUTPUT = 24576
const CAPTURE_LIMIT = 262144
const DEFAULT_TIMEOUT_MS = 30000
const MAX_TIMEOUT_MS = 300000

## Tool result text, its UTF-8 byte length, and truncation state.
export type ResultText = {text: Str, bytes: Int, truncated: Bool}

## Recorded tool call with normalized arguments and result text.
export type Call = {name: Str, call_id: Str, success: Bool, arguments: Map[Any], result: ResultText}

type ActionProperty = {type: Str, enum: List[Str]}
type CommandProperty = {type: Str}
type TimeoutProperty = {type: Str}
type SchemaProperties = {action: ActionProperty, command: CommandProperty, timeout_ms: TimeoutProperty}
type SchemaParameters = {type: Str, properties: SchemaProperties, required: List[Str], additionalProperties: Bool}
type SchemaFunction = {name: Str, description: Str, parameters: SchemaParameters}
type ToolSchema = {type: Str, function: SchemaFunction}

## OpenAI function schema for one-shot shell commands.
export proc schema() -> ToolSchema {
  {type: "function", function: {name: "shell", description: "Run one shell command in the workspace and return its bounded stdout, stderr and exit status. Each call starts a new shell, so cd and export do not carry over. Owned processes are terminated when the command times out.", parameters: {type: "object", properties: {action: {type: "string", enum: ["run"]}, command: {type: "string"}, timeout_ms: {type: "integer"}}, required: ["action", "command"], additionalProperties: false}}}
}

pure tool_result(call_id: Str, name: Str, success: Bool, arguments: Map[Any], text: Str) -> Call {
  let result = ResultText(text, bytes.from_text(text).len(), false)
  Call(name:, call_id:, success:, arguments:, result:)
}

proc fail_call(call_id: Str, name: Str, arguments: Map[Any], kind: Str, reason: Str, message: Str) -> Result[Call, Error] {
  let text = json.encode({error: {type: kind, reason: reason, denied: false, tool_name: name, message: message}}) ?
  Ok(tool_result(call_id, name, false, arguments, text))
}

proc timeout_of(raw: Any) -> Int {
  if let Ok(value) = raw.require(Int) {
    return value when value >= 100 and value <= MAX_TIMEOUT_MS
    return 100 when value < 100
    return MAX_TIMEOUT_MS
  }
  DEFAULT_TIMEOUT_MS
}

proc bounded_text(data: Bytes) -> Str {
  if data.len() > MAX_OUTPUT { data[0..MAX_OUTPUT].decode_lossy() } else { data.decode_lossy() }
}

proc execute(call_id: Str, name: Str, fields: Map[Any], command: Str, timeout_ms: Int) -> Result[Call, Error] {
  let cwd = fs.cwd()?
  let interpreter = if fs.access(p"/bin/bash", execute: true) ?? false { "/bin/bash" } else { "/bin/sh" }
  let kept_env = environment.scrubbed_env() ?? { |_| return fail_call(call_id, name, fields, "tool_shell_error", "spawn_failed", "shell environment could not be prepared") }
  let plan = process.command_argv(interpreter, ["bash", "-c", command], cwd:, timeout: timeout_ms * 1ms, env: kept_env, env_clear: true)
  let captured_result = process.capture(plan, max_output: CAPTURE_LIMIT)
  if let Err(problem) = captured_result {
    if problem is Timeout {
      return fail_call(call_id, name, fields, "tool_shell_error", "timeout", f"shell command exceeded {timeout_ms} ms")
    }
    if problem is CaptureLimit {
      return fail_call(call_id, name, fields, "tool_shell_error", "output_limit", f"shell output exceeded {CAPTURE_LIMIT} bytes")
    }
    if problem is Canceled {
      return fail_call(call_id, name, fields, "tool_shell_error", "cancelled", "shell command was cancelled")
    }
    return fail_call(call_id, name, fields, "tool_shell_error", "spawn_failed", "shell command could not be started")
  }
  let captured = captured_result?
  let stdout_truncated = captured.stdout.len() > MAX_OUTPUT
  let stderr_truncated = captured.stderr.len() > MAX_OUTPUT
  var code: Any = null
  if captured.status.exited() {
    code = captured.status.exit_code() ?? null
  }
  var signal: Any = null
  if captured.status.signaled() {
    signal = captured.status.signal_number() ?? null
  }
  let body: Map[Any] = {
    exit_code: code,
    signal: signal,
    stdout: bounded_text(captured.stdout),
    stderr: bounded_text(captured.stderr),
    truncated: stdout_truncated or stderr_truncated,
  }
  let text = json.encode(body) ?
  Ok(tool_result(call_id, name, captured.status.exited() and captured.status.exited_with(0), fields, text))
}

## Perform one shell action=run call with bounded output and time.
export proc perform(id: Str, name: Str, arguments: Str) -> Result[Call, Error] {
  fail "unsupported tool request" unless name == "shell"
  fail "invalid tool call id" if id.is_empty()
  guard let decoded = json.decode(arguments) else {
    return fail_call(id, name, {}, "tool_argument_error", "invalid_json", "shell arguments must be valid JSON")
  }
  var fields: Map[Any] = {}
  if let Ok(value) = decoded.require(Map[Any]) { fields = value } else { return fail_call(id, name, {}, "tool_argument_error", "invalid_arguments", "shell arguments must be a JSON object") }
  for key in fields.keys() {
    if key not in ["action", "command", "timeout_ms"] {
      return fail_call(id, name, fields, "tool_argument_error", "unexpected_argument", "shell accepts only action, command and timeout_ms")
    }
  }
  let raw_action = fields.get("action") ?? null
  var action = ""
  if let Ok(value) = raw_action.require(Str) { action = value } else { return fail_call(id, name, fields, "tool_argument_error", "invalid_action", "shell action must be \"run\"") }
  if action != "run" {
    return fail_call(id, name, fields, "tool_argument_error", "unsupported_action", "shell supports only action \"run\"")
  }
  let raw_command = fields.get("command") ?? null
  var command = ""
  if let Ok(value) = raw_command.require(Str) { command = value } else { return fail_call(id, name, fields, "tool_argument_error", "invalid_command", "shell command must be a string") }
  if command.trim().is_empty() {
    return fail_call(id, name, fields, "tool_argument_error", "invalid_command", "shell command must not be empty")
  }
  if bytes.from_text(command).len() > MAX_COMMAND {
    return fail_call(id, name, fields, "tool_argument_error", "invalid_command", "shell command exceeds 16384 bytes")
  }
  let timeout_ms = timeout_of(fields.get("timeout_ms") ?? null)
  execute(id, name, fields, command, timeout_ms)
}
