##! Command hooks from the FX-compatible hook files, under explicit approval: PreToolUse decides a tool call; PostToolUse,
##! UserPromptSubmit, SessionStart and Stop run around a turn.

use bytes
use composition.environment
use composition.trust
use fs
use hash
use json
use process

const MAX_HOOK_FILE = 1048576
const MAX_MATCHER = 1024
const MAX_HOOK_ID = 128
const MAX_HOOKS = 256
const DEFAULT_TIMEOUT_MS = 60000
const MAX_TIMEOUT_MS = 600000
const STDOUT_LIMIT = 1048576
const GROUP_OR_OTHER_WRITE = 0o022
const EVENT_NAME = "PreToolUse"
# Hook events read from hooks.json. PreToolUse can allow, ask or deny a tool call; the others run for their side
# effects and may block (exit 2 or {"decision": "block", "reason": "..."}).
const EVENTS = ["PreToolUse", "PostToolUse", "UserPromptSubmit", "SessionStart", "Stop"]

## The decision one hook batch gives for a tool call.
export enum Outcome { Proceed, Allow, Ask(Str), Deny(Str), Context(Str) }

## What one non-PreToolUse hook event gives: a block reason (or "") and the context its hooks added.
export type EventResult = {block: Str, context: Str}

type Handler = {event: Str, id: Str, matcher: Str, kind: Str, command: Str, argv: List[Str], timeout_ms: Int, on_failure: Str, hash: Str}

type HookFile = {path: Str, layer: Str, workspace: Str?, hooks: List[Handler]}

type Hook = {event: Str, id: Str, matcher: Str, kind: Str, command: Str, argv: List[Str], timeout_ms: Int, on_failure: Str}

type Approvals = {approved: List[Map[Any]], disabled: List[Map[Any]]}

proc text_of(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc json_list(value: Any) -> List[Any] {
  if let Ok(items) = value.require(List[Any]) { items } else { [] }
}

proc u64le_bytes(value: Int) -> Bytes {
  let out = collect {
    var rest = value
    var i = 0
    while i < 8 {
      yield rest % 256
      rest = rest / 256
      i += 1
    }
  }
  bytes.from_ints(out) ?? b""
}

pure claude_aliases(tool_name: Str) -> List[Str] {
  return ["Bash", "bash"] when tool_name == "shell"
  return ["Read"] when tool_name == "read_file"
  return ["Write"] when tool_name == "write_file"
  return ["Edit"] when tool_name == "edit_file"
  []
}

pure matcher_matches(pattern: Str, tool_name: Str) -> Bool {
  let candidates = [tool_name, @claude_aliases(tool_name)]
  return true when pattern.is_empty() or pattern == "*"
  if rx"^[A-Za-z0-9_|]+$".matches(pattern) {
    for name in pattern.split(separator: "|") {
      for candidate in candidates {
        return true when candidate == name
      }
    }
    return false
  }
  let compiled = regex.compile(pattern) ?? { |_| return true }
  for candidate in candidates {
    return true when compiled.matches(candidate)
  }
  false
}

proc timeout_of(raw: Map[Any], where: Str) -> Result[Int, Error] {
  let value = raw.get("timeout") ?? null
  return Ok(DEFAULT_TIMEOUT_MS) when value == null
  guard let seconds = value.require(Int) else { fail f"{where}: timeout must be a number of seconds above 0" }
  fail f"{where}: timeout must be a number of seconds above 0" when seconds <= 0
  let scaled = seconds * 1000
  Ok(if scaled > MAX_TIMEOUT_MS { MAX_TIMEOUT_MS } else { scaled })
}

proc handler_of(raw: Map[Any], where: Str, event: Str) -> Result[Handler, Error] {
  let kind = text_of(raw.get("type") ?? null) ?? ""
  fail f"{where}: type must be \"command\"" unless kind == "command"
  let command_value = raw.get("command") ?? null
  var command_kind = "shell"
  var command_text = ""
  var argv = []
  if let Ok(text) = command_value.require(Str) {
    fail f"{where}: command must not be empty" if text.is_empty()
    command_text = text
    let extra = json_list(raw.get("args") ?? null)
    if !extra.is_empty() {
      argv = [text, @[item.require(Str)? for item in extra]]
      command_kind = "argv"
    }
  } else if command_value is List[Any] {
    argv = [item.require(Str)? for item in command_value.require(List[Any])?]
    fail f"{where}: command must not be empty" if argv.is_empty()
    command_kind = "argv"
  } else {
    fail f"{where}: command must be a non-empty string or a list of strings"
  }
  let timeout_ms = timeout_of(raw, where)?
  var on_failure = "proceed"
  for key in ["on_failure", "onFailure"] {
    let value = raw.get(key) ?? null
    if value != null {
      let text = text_of(value) ?? ""
      fail f"{where}: on_failure must be \"block\" or \"proceed\"" unless text == "block" or text == "proceed"
      on_failure = text
    }
  }
  let matcher = text_of(raw.get("matcher") ?? null) ?? ""
  fail f"{where}: matcher too long" when matcher.byte_len() > MAX_MATCHER
  let payload = if command_kind == "shell" { command_text } else { argv.join("\u{0}") }
  let digest = hash.sha256(bytes.from_text(f"{event}\u{0}{matcher}\u{0}{command_kind}\u{0}{payload}\u{0}{timeout_ms}\u{0}{on_failure}")).hex()
  var id = text_of(raw.get("id") ?? null) ?? ""
  if id.is_empty() { id = digest[0..12] }
  fail f"{where}: hook id too long" when id.byte_len() > MAX_HOOK_ID
  Ok(Handler(event:, id:, matcher:, kind: command_kind, command: command_text, argv:, timeout_ms:, on_failure:, hash: digest))
}

proc parse_event(event: Str, event_value: Any, where: Str) -> List[Handler] {
  guard let groups = event_value.require(List[Any]) ?? null else { return [] }
  let handlers = collect {
    var seen_hooks = 0
    var group_index = 0
    for group in groups {
      break when seen_hooks >= MAX_HOOKS
      let fields = group.require(Map[Any]) ?? { |_| continue }
      var matcher = ""
      if "matcher" in fields {
        matcher = text_of(fields.get("matcher") ?? null) ?? ""
        continue when matcher.byte_len() > MAX_MATCHER
      }
      for raw_hook in json_list(fields.get("hooks") ?? null) {
        break when seen_hooks >= MAX_HOOKS
        if let Ok(handler_fields) = raw_hook.require(Map[Any]) {
          var merged = handler_fields
          if !("matcher" in merged) { merged["matcher"] = matcher }
          if let Ok(handler) = handler_of(merged, f"{where}.{event}[{group_index}]", event) {
            seen_hooks += 1
            yield handler
          }
        }
      }
      group_index += 1
    }
  }
  handlers
}

proc parse_events(hooks_value: Any, where: Str) -> List[Handler] {
  guard let events = hooks_value.require(Map[Any]) ?? null else { return [] }
  let handlers = collect {
    for event in EVENTS {
      let event_value = events.get(event) ?? null
      continue when event_value == null
      for handler in parse_event(event, event_value, where) { yield handler }
    }
  }
  handlers
}

proc read_hook_text(root: FsRoot, rel: RelPath, check_mode: Bool) -> Str? {
  let present = root.exists(rel, follow_symlinks: false) ?? { |_| false }
  return null unless present
  let snapshot = root.read_regular(rel, max_bytes: MAX_HOOK_FILE) ?? { |_| return null }
  return null unless snapshot.kind == "file"
  return null when check_mode and snapshot.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let text = snapshot.data.utf8() ?? { |_| return null }
  text
}

proc field_map(contents: Str) -> Map[Any]? {
  let decoded = json.decode(contents) ?? { |_| return null }
  if let Ok(found) = decoded.require(Map[Any]) { found } else { null }
}

proc profile_file(home: Path) -> HookFile? {
  return null unless home.exists() ?? { |_| false }
  let root = fs.open_root(home) ?? { |_| return null }
  let text = read_hook_text(root, p"hooks.json", true)
  guard let contents = text else { return null }
  guard let fields = field_map(contents) else { return null }
  let hooks_value = fields.get("hooks") ?? null
  let handlers = if hooks_value == null { [] } else { parse_events(hooks_value, "hooks") }
  HookFile(path: f"{home}/hooks.json", layer: "profile", workspace: null, hooks: handlers)
}

proc workspace_file(home: Path, workspace: Str) -> HookFile? {
  return null unless home.exists() ?? { |_| false }
  let root = fs.open_root(home) ?? { |_| return null }
  let text = read_hook_text(root, p"hooks.json", true)
  guard let contents = text else { return null }
  guard let fields = field_map(contents) else { return null }
  guard let entries = (fields.get("workspaces") ?? null).require(Map[Any]) ?? null else { return null }
  guard let entry_fields = (entries.get(workspace) ?? null).require(Map[Any]) ?? null else { return null }
  let hooks_value = entry_fields.get("hooks") ?? null
  let handlers = if hooks_value == null { [] } else { parse_events(hooks_value, f"workspaces[{workspace}]") }
  HookFile(path: f"{home}/hooks.json", layer: "workspace", workspace:, hooks: handlers)
}

proc project_file(home: Path, workspace: Str) -> HookFile? {
  return null when workspace.is_empty()
  let base = fp"{workspace}"
  return null unless base.exists() ?? { |_| false }
  let root = fs.open_root(base) ?? { |_| return null }
  return null unless root.exists(p".fx/hooks.json", follow_symlinks: false) ?? { |_| false }
  return null unless trust.trusted(home, workspace)
  let text = read_hook_text(root, p".fx/hooks.json", true)
  guard let contents = text else { return null }
  guard let fields = field_map(contents) else { return null }
  let hooks_value = fields.get("hooks") ?? null
  let handlers = if hooks_value == null { [] } else { parse_events(hooks_value, ".fx/hooks.json") }
  HookFile(path: f"{workspace}/.fx/hooks.json", layer: "project", workspace: null, hooks: handlers)
}

proc file_hash(hooks: List[Handler]) -> Str {
  let parts = collect {
    for handler in hooks {
      let id_bytes = bytes.from_text(handler.id)
      yield u64le_bytes(id_bytes.len())
      yield id_bytes
      yield bytes.from_text(handler.hash)
    }
  }
  bytes.concat(parts).hex()
}

proc approvals_of(home: Path) -> Approvals {
  let loaded = trust.read(home) ?? { |_| null }
  guard let found = loaded else { return Approvals(approved: [], disabled: []) }
  let approved = collect {
    for item in json_list(found.fields.get("approved") ?? null) {
      if let Ok(fields) = item.require(Map[Any]) { yield fields }
    }
  }
  let disabled = collect {
    for item in json_list(found.fields.get("disabled") ?? null) {
      if let Ok(fields) = item.require(Map[Any]) { yield fields }
    }
  }
  Approvals(approved:, disabled:)
}

proc file_approved(file: HookFile, approvals: Approvals) -> Bool {
  return false if file.hooks.is_empty()
  let digest = file_hash(file.hooks)
  for entry in approvals.approved {
    let path = text_of(entry.get("path") ?? null) ?? ""
    continue unless path == file.path
    let entry_workspace = text_of(entry.get("workspace") ?? null)
    continue unless entry_workspace == file.workspace
    let approved_hash = text_of(entry.get("hooks_sha256") ?? null) ?? ""
    return true when approved_hash == digest
  }
  false
}

proc hook_disabled(handler: Handler, approvals: Approvals, workspace: Str) -> Bool {
  for entry in approvals.disabled {
    let entry_workspace = text_of(entry.get("workspace") ?? null) ?? ""
    let entry_id = text_of(entry.get("id") ?? null) ?? ""
    return true when entry_workspace == workspace and entry_id == handler.id
  }
  false
}

# The profile layer and the workspace's layer share one home hooks.json: read it once.
# A missing or unreadable file contributes no layers.
proc home_files(home: Path, workspace: Str) -> List[HookFile] {
  return [] unless home.exists() ?? { |_| false }
  let root = fs.open_root(home) ?? { |_| return [] }
  guard let contents = read_hook_text(root, p"hooks.json", true) else { return [] }
  guard let fields = field_map(contents) else { return [] }
  let path = f"{home}/hooks.json"
  let hooks_value = fields.get("hooks") ?? null
  let profile_handlers = if hooks_value == null { [] } else { parse_events(hooks_value, "hooks") }
  var files: List[HookFile] = [HookFile(path:, layer: "profile", workspace: null, hooks: profile_handlers)]
  if let entries = (fields.get("workspaces") ?? null).require(Map[Any]) ?? null {
    if let entry_fields = (entries.get(workspace) ?? null).require(Map[Any]) ?? null {
      let workspace_hooks = entry_fields.get("hooks") ?? null
      let workspace_handlers = if workspace_hooks == null { [] } else { parse_events(workspace_hooks, f"workspaces[{workspace}]") }
      files += [HookFile(path:, layer: "workspace", workspace:, hooks: workspace_handlers)]
    }
  }
  files
}

proc runnable_hooks(home: Path, workspace: Str) -> List[Hook] {
  let files = collect {
    for found in home_files(home, workspace) { yield found }
    if let found = project_file(home, workspace) { yield found }
  }
  let approvals = approvals_of(home)
  collect {
    for file in files {
      continue unless file_approved(file, approvals)
      for handler in file.hooks {
        continue when hook_disabled(handler, approvals, workspace)
        yield Hook(event: handler.event, id: handler.id, matcher: handler.matcher, kind: handler.kind, command: handler.command, argv: handler.argv, timeout_ms: handler.timeout_ms, on_failure: handler.on_failure)
      }
    }
  }
}

pure surface_of(mode: Str) -> Str {
  return "acp" when mode == "acp"
  return "interactive" when mode == "interactive"
  "ask"
}

proc build_input(mode: Str, workspace: Str, session: Str, tool_name: Str, tool_input: Map[Any], tool_use_id: Str) -> Str {
  let fields: Map[Any] = {tool_name: tool_name, tool_input: tool_input, tool_use_id: tool_use_id}
  surface_of(mode) |> event_input(EVENT_NAME, _, session, workspace, fields)
}

# The JSON one hook process reads on stdin: the common fields, the event name, and the event's own fields.
proc event_input(event: Str, surface: Str, session: Str, workspace: Str, fields: Map[Any]) -> Str {
  var row: Map[Any] = {
    session_id: session,
    transcript_path: null,
    cwd: workspace,
    permission_mode: "auto",
    hook_event_name: event,
    fx_surface: surface,
  }
  for {key, value} in fields { row[key] = value }
  json.encode(row) ?? "{}"
}

proc first_line(text: Str) -> Str {
  let trimmed = text.trim()
  let newline = trimmed.find("\n")
  let line = if let cut = newline { trimmed[0..cut] } else { trimmed }
  line.trim()
}

proc output_decision(stdout: Bytes, stderr: Bytes, exit_code: Int, on_failure: Str, event: Str) -> Outcome {
  if exit_code == 2 {
    let reason = first_line(stderr.utf8() ?? "")
    return Deny(if reason.is_empty() { "blocked by a hook" } else { reason })
  }
  if exit_code == 0 {
    let out = (stdout.utf8() ?? "").trim()
    let looks_json = out.starts_with("{") and out.ends_with("}")
    if event != EVENT_NAME {
      if looks_json {
        if let Ok(decoded) = json.decode(out) {
          if let Ok(reply) = decoded.require(Map[Any]) {
            let verdict = text_of(reply.get("decision") ?? null) ?? ""
            let why = text_of(reply.get("reason") ?? null) ?? ""
            if verdict == "block" { return Deny(if why.is_empty() { "blocked by a hook" } else { why }) }
            let specific = reply.get("hookSpecificOutput") ?? null
            if let Ok(inner) = specific.require(Map[Any]) {
              let inner_event = text_of(inner.get("hookEventName") ?? null) ?? ""
              if inner_event.is_empty() or inner_event == event {
                let context = text_of(inner.get("additionalContext") ?? null) ?? ""
                if !context.is_empty() { return Context(context) }
              }
            }
          }
        }
        return Proceed
      }
      # Plain stdout text adds context for the events that accept it.
      if event == "SessionStart" or event == "UserPromptSubmit" {
        return Proceed when out.is_empty()
        return Context(out)
      }
      return Proceed
    }
    if looks_json {
      if let Ok(decoded) = json.decode(out) {
        if let Ok(reply) = decoded.require(Map[Any]) {
          let specific = reply.get("hookSpecificOutput") ?? null
          if let Ok(inner) = specific.require(Map[Any]) {
            let inner_event = text_of(inner.get("hookEventName") ?? null) ?? ""
            if inner_event.is_empty() or inner_event == EVENT_NAME {
              let decision = text_of(inner.get("permissionDecision") ?? null) ?? ""
              let reason = text_of(inner.get("permissionDecisionReason") ?? null) ?? ""
              return Deny(reason) when decision == "deny"
              return Ask(reason) when decision == "ask"
              return Allow when decision == "allow"
            }
          }
        }
      }
    }
    return Proceed
  }
  if on_failure == "block" {
    let reason = first_line(stderr.utf8() ?? "")
    return Deny(if reason.is_empty() { "hook failed" } else { reason })
  }
  Proceed
}

proc failure_outcome(handler: Hook) -> Outcome {
  return Deny("hook failed") when handler.on_failure == "block"
  Proceed
}

proc make_plan(interpreter: Str, argv: List[Str], cwd: Path, kept_env: Map[Bytes], input: Str, timeout_ms: Int) -> Result[Command, Error] {
  process.command_argv(interpreter, argv, cwd:, env: kept_env, env_clear: true, stdin: bytes.from_text(input), timeout: timeout_ms * 1ms)
}

proc run_hook(handler: Hook, input: Str, workspace: Str) -> Outcome {
  let kept_env = environment.scrubbed_env() ?? { |_| return Proceed }
  let cwd = fp"{workspace}"
  var interpreter = ""
  var argv_words = []
  if handler.kind == "argv" {
    return Proceed when handler.argv.is_empty()
    interpreter = handler.argv[0]
    argv_words = [@handler.argv]
  } else {
    interpreter = if fs.access(p"/bin/sh", execute: true) ?? false { "/bin/sh" } else { "/bin/bash" }
    argv_words = ["sh", "-c", handler.command]
  }
  let plan = make_plan(interpreter, argv_words, cwd, kept_env, input, handler.timeout_ms) ?? { |_| return Proceed }
  let captured = process.capture(plan, max_output: STDOUT_LIMIT) ?? { |_| return failure_outcome(handler) }
  return failure_outcome(handler) when captured.status.signaled()
  let code = if captured.status.exited() { captured.status.exit_code() ?? 1 } else { 1 }
  let stdout = if captured.stdout.len() > STDOUT_LIMIT { captured.stdout.slice(0, STDOUT_LIMIT) } else { captured.stdout }
  output_decision(stdout, captured.stderr, code, handler.on_failure, handler.event)
}

## Record approval of one hook file layer (profile, workspace, or project) in hooks-trust.json.
export proc approve(home: Path, layer: Str, workspace: Str) -> Result[Bool, Error] {
  let resolved = trust.workspace_path(workspace)?
  var file: HookFile? = null
  if layer == "profile" {
    file = profile_file(home)
  } else if layer == "workspace" {
    file = workspace_file(home, resolved)
  } else if layer == "project" {
    file = project_file(home, resolved)
  } else {
    fail "unknown hook layer"
  }
  guard let found = file else { fail "hook file not found" }
  fail "hook file has no hooks for this layer" if found.hooks.is_empty()
  let digest = file_hash(found.hooks)
  let existing = trust.read(home)?
  var fields: Map[Any] = if let present = existing { present.fields } else { {version: 1, folders: []} }
  let current = json_list(fields.get("approved") ?? null)
  let kept = collect {
    for item in current {
      let entry = map_of_entry(item)
      continue when text_of(entry.get("path") ?? null) == found.path and text_of(entry.get("workspace") ?? null) == found.workspace
      yield item
    }
  }
  let entry: Map[Any] = if found.workspace != null { {path: found.path, workspace: found.workspace, hooks_sha256: digest} } else { {path: found.path, hooks_sha256: digest} }
  var updated: List[Any] = kept
  updated += [entry]
  fields["approved"] = updated
  let root = fs.open_root(home)?
  root.write_atomic(p"hooks-trust.json", json.encode(fields)?, mode: 0o600, replace: "regular_or_absent")
  Ok(true)
}

proc map_of_entry(item: Any) -> Map[Any] {
  if let Ok(found) = item.require(Map[Any]) { found } else { {} }
}

## Evaluate the approved PreToolUse hooks for one tool call, as "proceed", "allow", "ask:<reason>" or "deny:<reason>".
export proc verdict(home: Path, workspace: Str, mode: Str, session: Str, tool_name: Str, tool_input: Map[Any], tool_use_id: Str) -> Str {
  match evaluate(home, workspace, mode, session, tool_name, tool_input, tool_use_id) {
    Proceed => "proceed"
    Allow => "allow"
    Ask(reason) => "ask:" + reason
    Deny(reason) => "deny:" + reason
    Context(_) => "proceed"
  }
}

## Run every approved hook of EVENT with FIELDS in its input JSON. Returns the first block reason (or "") and the
## context the hooks added. PreToolUse is decided by `verdict`, not here.
export proc run_event(home: Path, workspace: Str, mode: Str, session: Str, event: Str, fields: Map[Any]) -> EventResult {
  let resolved = trust.workspace_path(workspace) ?? { |_| return EventResult(block: "", context: "") }
  let hooks = [handler for handler in runnable_hooks(home, resolved) if handler.event == event]
  guard !hooks.is_empty() else { return EventResult(block: "", context: "") }
  let tool_name = text_of(fields.get("tool_name") ?? null) ?? ""
  let input = event_input(event, surface_of(mode), session, resolved, fields)
  var block = ""
  var contexts: List[Str] = []
  for handler in hooks {
    continue unless matcher_matches(handler.matcher, tool_name)
    match run_hook(handler, input, resolved) {
      Deny(reason) => { if block.is_empty() { block = reason } }
      Context(note) => { contexts += [note] }
      else => {}
    }
  }
  EventResult(block:, context: contexts.join("\n"))
}

proc evaluate(home: Path, workspace: Str, mode: Str, session: Str, tool_name: Str, tool_input: Map[Any], tool_use_id: Str) -> Outcome {
  let resolved = trust.workspace_path(workspace) ?? { |_| return Proceed }
  let hooks = [handler for handler in runnable_hooks(home, resolved) if handler.event == EVENT_NAME]
  return Proceed if hooks.is_empty()
  let input = build_input(mode, resolved, session, tool_name, tool_input, tool_use_id)
  var deny_reason = null
  var ask_reason = null
  var allowed = false
  for handler in hooks {
    continue unless matcher_matches(handler.matcher, tool_name)
    match run_hook(handler, input, resolved) {
      Deny(reason) => { if deny_reason == null { deny_reason = reason } }
      Ask(reason) => { if ask_reason == null { ask_reason = reason } }
      Allow => { allowed = true }
      Proceed => {}
      Context(_) => {}
    }
  }
  if let reason = deny_reason { return Deny(reason) }
  if let reason = ask_reason { return Ask(reason) }
  return Allow when allowed
  Proceed
}
