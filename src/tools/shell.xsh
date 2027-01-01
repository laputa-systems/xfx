##! Bounded shell command tool with explicit permission metadata.

use composition.environment
use composition.mcp_call
use process
use time

const MAX_COMMAND = 16384
const MAX_OUTPUT = 24576
const CAPTURE_LIMIT = 262144
const DEFAULT_TIMEOUT_MS = 30000
const MAX_TIMEOUT_MS = 300000
const POLL_MS = 25

## Caller-supplied cancellation paths and monotonic deadline for one tool run.
export type Cancel = {cancel: Path?, deadline: Int?, global_cancel: Path?}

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

proc cancelled(watch: Cancel?) -> Bool {
  guard let rules = watch else { return false }
  return true when rules.cancel != null and (rules.cancel.exists() ?? false)
  return true when rules.global_cancel != null and (rules.global_cancel.exists() ?? false)
  if rules.deadline != null {
    let now = time.monotonic() ?? 0
    return true when now >= rules.deadline
  }
  false
}

proc execute(call_id: Str, name: Str, fields: Map[Any], command: Str, timeout_ms: Int, watch: Cancel?, bridge: mcp_call.Bridge?, root: Path?) -> Result[Call, Error] {
  let cwd = if let chosen = root { chosen } else { fs.cwd()? }
  let interpreter = if fs.access(p"/bin/bash", execute: true) ?? false { "/bin/bash" } else { "/bin/sh" }
  var kept_env = environment.scrubbed_env() ?? { |_| return fail_call(call_id, name, fields, "tool_shell_error", "spawn_failed", "shell environment could not be prepared") }
  if let live = bridge {
    for {key, value} in mcp_call.env_entries(live) { kept_env[key] = value }
  }
  if cancelled(watch) {
    return fail_call(call_id, name, fields, "tool_shell_error", "cancelled", "shell command was cancelled")
  }
  let plan = process.command_argv(interpreter, ["bash", "-c", command], cwd:, env: kept_env, env_clear: true)
  guard let handle = process.spawn_duplex(plan, lifetime: 24h) else {
    return fail_call(call_id, name, fields, "tool_shell_error", "spawn_failed", "shell command could not be started")
  }
  let started = time.monotonic() ?? 0
  let limit_ns = timeout_ms * 1000000
  var stdout = b""
  var stderr = b""
  var stdout_open = true
  var stderr_open = true
  var stop_kind = ""
  loop {
    if cancelled(watch) {
      stop_kind = "cancelled"
      break
    }
    let now = time.monotonic() ?? 0
    if now - started >= limit_ns {
      stop_kind = "timeout"
      break
    }
    mcp_call.serve_pending(bridge)
    let slice = time.millis(POLL_MS)
    if stdout_open {
      match handle.read_stdout(65536, timeout: slice) {
        Ok(chunk) => { if let part = chunk { stdout = bytes.concat([stdout, part]) } else { stdout_open = false } }
        Err(problem) => { if !(problem is Timeout) { stdout_open = false } }
      }
      if stdout.len() > CAPTURE_LIMIT {
        stop_kind = "output_limit"
        break
      }
    }
    if stderr_open {
      match handle.read_stderr(65536, timeout: slice) {
        Ok(chunk) => { if let part = chunk { stderr = bytes.concat([stderr, part]) } else { stderr_open = false } }
        Err(problem) => { if !(problem is Timeout) { stderr_open = false } }
      }
      if stderr.len() > CAPTURE_LIMIT {
        stop_kind = "output_limit"
        break
      }
    }
    break when !stdout_open and !stderr_open
  }
  if stop_kind != "" {
    let _ = handle.cancel(signal: "TERM", kill_after: 2s)
    if stop_kind == "cancelled" {
      return fail_call(call_id, name, fields, "tool_shell_error", "cancelled", "shell command was cancelled")
    }
    if stop_kind == "timeout" {
      return fail_call(call_id, name, fields, "tool_shell_error", "timeout", f"shell command exceeded {timeout_ms} ms")
    }
    return fail_call(call_id, name, fields, "tool_shell_error", "output_limit", f"shell output exceeded {CAPTURE_LIMIT} bytes")
  }
  guard let status = wait handle else {
    return fail_call(call_id, name, fields, "tool_shell_error", "spawn_failed", "shell command could not be reaped")
  }
  let stdout_truncated = stdout.len() > MAX_OUTPUT
  let stderr_truncated = stderr.len() > MAX_OUTPUT
  var code: Any = null
  if status.exited() {
    code = status.exit_code() ?? null
  }
  var signal: Any = null
  if status.signaled() {
    signal = status.signal_number() ?? null
  }
  let body: Map[Any] = {
    exit_code: code,
    signal: signal,
    stdout: bounded_text(stdout),
    stderr: bounded_text(stderr),
    truncated: stdout_truncated or stderr_truncated,
  }
  let text = json.encode(body) ?
  Ok(tool_result(call_id, name, status.exited() and status.exited_with(0), fields, text))
}

## Perform one shell action=run call with bounded output and time.
export proc perform(id: Str, name: Str, arguments: Str, watch: Cancel? = null, bridge: mcp_call.Bridge? = null, root: Path? = null) -> Result[Call, Error] {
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
  execute(id, name, fields, command, timeout_ms, watch, bridge, root)
}
