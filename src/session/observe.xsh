##! Read-only typed view of one session (session.observe/v1).

use applet
use bytes
use config.identity
use fs
use hash
use json
use process
use session.checkpoint
use session.store as log_store
use turn.step

## Top-level schema label of the observation document.
export const SCHEMA = "session.observe/v1"
## Major version of the observation document.
export const VERSION = 1
const TEXT_LIMIT = 4096

type Clip = {text: Str, truncated: Bool}

## The xd task elements embedded into one observation document.
export type XdView = {elements: List[Any], error: Str?}

proc map_of(value: Any) -> Map[Any] {
  if let Ok(found) = value.require(Map[Any]) { found } else { {} }
}

proc text_of(value: Any) -> Str? {
  if value is Str {
    if let Ok(found) = value.require(Str) { found } else { null }
  } else { null }
}

proc int_of(value: Any) -> Int? {
  if value is Int {
    if let Ok(found) = value.require(Int) { found } else { null }
  } else { null }
}

proc list_of(value: Any) -> List[Any] {
  if let Ok(found) = value.require(List[Any]) { found } else { [] }
}

proc clip(text: Str) -> Clip {
  let chars = text.count_chars()
  return Clip(text, false) when chars <= TEXT_LIMIT
  Clip(text[0..TEXT_LIMIT], true)
}

proc digest(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

proc entry(role: Str?, kind: Str, text: Str?, truncated: Bool, digest_value: Str?, timestamp: Int?, tool: Str?, call_id: Str?, status: Str?, origin: Str?, committed: Bool) -> Map[Any] {
  {
    role: role,
    kind: kind,
    text: text,
    text_digest: digest_value,
    truncated: truncated,
    timestamp: timestamp,
    tool: tool,
    call_id: call_id,
    status: status,
    origin: origin,
    committed: committed,
    turn_id: null,
  }
}

proc entries_of(messages: List[Any], committed_count: Int, timestamp: Int?) -> List[Any] {
  var index = 0
  collect {
    for value in messages {
      let fields = map_of(value)
      let role = text_of(fields.get("role") ?? null) ?? "unknown"
      let committed = index < committed_count
      let origin = if role == "assistant" { "model" } else if role == "system" { "system" } else { null }
      let content = text_of(fields.get("content") ?? null) ?? ""
      if !content.is_empty() or role != "assistant" {
        let bounded = clip(content)
        let kind = if role == "tool" { "tool_result" } else if role == "system" { "system" } else { "message" }
        let call_id = if role == "tool" { text_of(fields.get("tool_call_id") ?? null) } else { null }
        yield entry(role, kind, bounded.text, bounded.truncated, digest(content), timestamp, null, call_id, null, origin, committed)
      }
      for item in list_of(fields.get("tool_calls") ?? null) {
        let call = map_of(item)
        let call_id = text_of(call.get("id") ?? null) ?? "unknown"
        let function = map_of(call.get("function") ?? null)
        let name = text_of(function.get("name") ?? null)
        let arguments = text_of(function.get("arguments") ?? null) ?? ""
        let bounded = clip(arguments)
        yield entry("assistant", "tool_call", bounded.text, bounded.truncated, digest(arguments), timestamp, name, call_id, null, "model", committed)
      }
      index += 1
    }
  }
}

proc tool_call_row(call_id: Str, tool: Str?, committed: Bool, arguments_digest: Str?, arguments_text: Str?, result_digest: Str?, result_text: Str?, result_truncated: Bool, result_status: Str?) -> Map[Any] {
  {
    call_id: call_id,
    tool: tool,
    turn_id: null,
    committed: committed,
    arguments_digest: arguments_digest,
    arguments_text: arguments_text,
    result_digest: result_digest,
    result_text: result_text,
    result_truncated: result_truncated,
    result_status: result_status,
    duration_ms: null,
    permission: {decision: null, resolution: null, outcome: null, guard: null, timeout: false},
  }
}

proc tool_calls_of(messages: List[Any], committed_count: Int, status_by_id: Map[Any]) -> List[Any] {
  var pending_names: Map[Any] = {}
  var pending_arguments: Map[Any] = {}
  var index = 0
  collect {
    for value in messages {
      let fields = map_of(value)
      let role = text_of(fields.get("role") ?? null) ?? ""
      let committed = index < committed_count
      if role == "assistant" {
        for item in list_of(fields.get("tool_calls") ?? null) {
          let call = map_of(item)
          let id = text_of(call.get("id") ?? null) ?? "unknown"
          let function = map_of(call.get("function") ?? null)
          pending_names[id] = text_of(function.get("name") ?? null) ?? "unknown"
          pending_arguments[id] = text_of(function.get("arguments") ?? null) ?? ""
        }
      } else if role == "tool" {
        let id = text_of(fields.get("tool_call_id") ?? null) ?? "unknown"
        let name = if id in pending_names { text_of(pending_names.get(id) ?? null) } else { null }
        let arguments = if id in pending_arguments { text_of(pending_arguments.get(id) ?? null) ?? "" } else { "" }
        let result_text = text_of(fields.get("content") ?? null) ?? ""
        let status = if id in status_by_id { text_of(status_by_id.get(id) ?? null) } else { null }
        let bounded = clip(result_text)
        let arguments_digest = if id in pending_arguments { digest(arguments) } else { null }
        yield tool_call_row(id, name, committed, arguments_digest, null, digest(result_text), bounded.text, bounded.truncated, status)
      }
      index += 1
    }
  }
}

proc read_json_file(path: Path) -> Any {
  let text = path.read_text() ?? { |_| return null }
  json.decode(text) ?? { |_| return null }
}

proc lineage_of(home: Path, session: Str) -> Map[Any] {
  let missing: Map[Any] = {parent_id: null, relation: null, resumed_from: null}
  let text = (home / f"sessions/v2/{session}/child.json").read_text() ?? { |_| "" }
  return missing when text.is_empty()
  let decoded = json.decode(text) ?? { |_| null }
  guard let fields = decoded.require(Map[Any]) else { return missing }
  let parent = (fields.get("parent") ?? null).require(Str) ?? ""
  return missing if parent.is_empty()
  let row: Map[Any] = {parent_id: parent, relation: "subagent", resumed_from: null}
  row
}

proc session_properties(home: Path, session: Str, provenance: Str, cwd: Str, created_at: Int?, updated_at: Int?) -> Map[Any] {
  {
    id: session,
    store_root: f"{home.resolve() ?? { |_| home }}",
    provenance: provenance,
    workspace: {cwd: cwd, worktree: null},
    lineage: lineage_of(home, session),
    producer: {harness: "xfx", version: identity.VERSION},
    created_at: created_at,
    updated_at: updated_at,
  }
}

proc document(home: Path, session: Str, provenance: Str, cwd: Str, created_at: Int?, updated_at: Int?, entries: List[Any], usage: List[Any], tool_calls: List[Any], lifecycle: List[Any], xd: List[Any], xd_error: Str?) -> Map[Any] {
  {
    schema: SCHEMA,
    version: VERSION,
    session: session_properties(home, session, provenance, cwd, created_at, updated_at),
    entries: entries,
    usage: usage,
    tool_calls: tool_calls,
    skills: [],
    lifecycle: lifecycle,
    xd: xd,
    xd_error: xd_error,
  }
}

proc stop_status(stop: Str?) -> Str {
  match stop {
    "cancelled" => "aborted"
    "refused" => "failed"
    else => "completed"
  }
}

proc stop_lifecycle(stop: Str?) -> List[Any] {
  match stop {
    null => []
    "end_turn" => []
    "cancelled" => [{kind: "cancelled", turn_id: null, timestamp: null, class: null, detail: null}]
    "refused" => [{kind: "stop", turn_id: null, timestamp: null, class: "permission", detail: "refused"}]
    else => [{kind: "stop", turn_id: null, timestamp: null, class: null, detail: stop ?? ""}]
  }
}

proc observe_compact(home: Path, session: Str, xd: List[Any], xd_error: Str?) -> Result[Map[Any]?, Error] {
  return Ok(null) unless home.exists() ?? { |_| false }
  let saved = match checkpoint.load(home, session, true) {
    Ok(found) => found
    Err(problem) => {
      return Ok(null) when problem.message == "session does not exist" or "fs-root-read-regular" in problem.message or "missing" in problem.message
      return Err(problem)
    }
  }
  let committed_count = saved.checkpoint.committed_count
  var status_by_id: Map[Any] = {}
  let extra_calls = collect {
    if saved.checkpoint.pending != "none" {
      if let Ok(state) = checkpoint.restore(saved) {
        for call in state.calls {
          let fields = map_of(call)
          let id = text_of(fields.get("call_id") ?? null) ?? ""
          let status = text_of(fields.get("status") ?? null)
          if !id.is_empty() and status != null { status_by_id[id] = status }
          continue when id.is_empty()
          yield fields
        }
      }
    }
  }
  let entries = entries_of(saved.messages, committed_count, null)
  var tool_calls = tool_calls_of(saved.messages, committed_count, status_by_id)
  let covered = [map_of(row).get("call_id") ?? null for row in tool_calls]
  if saved.checkpoint.pending != "none" {
    if let Ok(state) = checkpoint.restore(saved) {
      for call in state.pending {
        continue when call.id in covered
        tool_calls += [tool_call_row(call.id, call.name, false, digest(call.arguments), null, null, null, false, null)]
      }
    }
  }
  for fields in extra_calls {
    let id = text_of(fields.get("call_id") ?? null) ?? ""
    continue when id in covered
    let arguments = map_of(fields.get("arguments") ?? null)
    let result = map_of(fields.get("result") ?? null)
    let result_text = text_of(result.get("text") ?? null) ?? ""
    let bounded = clip(result_text)
    tool_calls += [tool_call_row(id, text_of(fields.get("name") ?? null), false, digest(json.encode(arguments)?), null, digest(result_text), bounded.text, bounded.truncated, text_of(fields.get("status") ?? null))]
  }
  var stop = saved.checkpoint.stop
  var total_inputs = saved.checkpoint.inputs
  var total_outputs = saved.checkpoint.outputs
  if saved.checkpoint.pending == "none" {
    let outcome = read_json_file(home / f"sessions/v2/{session}/outcome.json")
    if outcome != null {
      let fields = map_of(outcome)
      let value = map_of(fields.get("outcome") ?? null)
      if int_of(value.get("inputs") ?? null) != null { total_inputs = int_of(value.get("inputs") ?? null) ?? 0 }
      if int_of(value.get("outputs") ?? null) != null { total_outputs = int_of(value.get("outputs") ?? null) ?? 0 }
      if stop == null { stop = text_of(value.get("stop") ?? null) }
    }
  }
  let pending_extra: List[Any] = if saved.checkpoint.pending != "none" { [{kind: "interrupted", turn_id: null, timestamp: null, class: null, detail: f"pending {saved.checkpoint.pending}"}] } else { [] }
  let lifecycle = [@stop_lifecycle(stop), @pending_extra]
  let pending_rows: List[Any] = if saved.checkpoint.pending != "none" { checkpoint.tag_usage(saved.checkpoint.pending_usage, "interrupted") } else { [] }
  let usage_rows = [@saved.checkpoint.usage, @saved.checkpoint.aborted_usage, @pending_rows]
  let usage: List[Any] = if !usage_rows.is_empty() {
    usage_rows
  } else if total_inputs > 0 or total_outputs > 0 or !tool_calls.is_empty() {
    [{
      request_id: null,
      model: saved.config.model,
      model_observed: null,
      effort: saved.config.effort,
      effort_observed: null,
      purpose: if saved.checkpoint.pending != "none" { "interrupted" } else { "primary" },
      turn_id: null,
      timestamp: null,
      input_tokens: total_inputs,
      prompt_tokens: total_inputs,
      output_tokens: total_outputs,
      reasoning_tokens: null,
      cache_read_tokens: null,
      cache_write_tokens: null,
      cache_epoch: null,
      prefix_hash: null,
      status: stop_status(stop),
      unknown: ["reasoning_tokens", "cache_read_tokens", "cache_write_tokens", "request_id", "model_observed", "effort_observed"],
    }]
  } else { [] }
  var modified = null
  if let Ok(info) = (home / f"sessions/v2/{session}").metadata() { modified = info.modified * 1000 }
  Ok(document(home, session, "xfx", saved.config.workspace, null, modified, entries, usage, tool_calls, lifecycle, xd, xd_error))
}

proc observe_legacy(home: Path, session: Str, xd: List[Any], xd_error: Str?) -> Result[Map[Any]?, Error] {
  let texts = log_store.journal_texts(home, session)?
  return Ok(null) when texts.is_empty()
  let text = texts.join("")
  var cwd = ""
  var created_at = null
  var committed = []
  var last_messages = []
  var last_pending = false
  var last_stamp = null
  var turn = 0
  var usage_rows = []
  var interrupted_turns: List[Any] = []
  var interrupted_entries: List[Any] = []
  var interrupted_calls: List[Any] = []
  var interrupted_lifecycle = []
  var saw_compaction = false
  var audit_entries = []
  var audit_calls = []
  for line in text.split(separator: "\n") {
    continue when line.is_empty()
    let decoded = json.decode(line) ?? { |_| return Err(error.failure("malformed session log record")) }
    let record = map_of(decoded)
    let kind = text_of(record.get("kind") ?? null) ?? ""
    let stamp = int_of(record.get("ts") ?? null)
    if kind == "session_created" {
      cwd = text_of(record.get("workspace") ?? null) ?? ""
      if created_at == null { created_at = stamp }
      last_stamp = stamp
      continue
    }
    last_stamp = stamp
    let messages = list_of(record.get("messages") ?? null)
    let number = int_of(record.get("turn") ?? null) ?? 0
    last_messages = messages
    if kind == "turn_committed" {
      let previous_len = committed.len()
      let start = if messages.len() >= previous_len { previous_len } else { 0 }
      let delta = messages[start..messages.len()]
      audit_entries = [@audit_entries, @entries_of(delta, delta.len(), stamp)]
      audit_calls = [@audit_calls, @tool_calls_of(delta, delta.len(), {})]
      committed = messages
      let turn_rows = list_of(record.get("usage") ?? null)
      usage_rows = [@usage_rows, @turn_rows]
      last_pending = false
    } else if kind == "turn_compacted" {
      saw_compaction = true
      let summary_text = text_of(record.get("summary") ?? null) ?? ""
      let summarized = int_of(record.get("summarized") ?? null) ?? 0
      let cut = if summarized < 0 { 0 } else if summarized > committed.len() { committed.len() } else { summarized }
      let marker_text = if summarized == 1 { "compacted 1 message into a summary" } else { f"compacted {summarized} messages into a summary" }
      let marker_bounded = clip(marker_text)
      let marker_entry = entry(null, "compaction", marker_bounded.text, marker_bounded.truncated, digest(marker_text), stamp, null, null, null, "system", true)
      let bounded = clip(summary_text)
      let summary_entry = entry(null, "summary", bounded.text, bounded.truncated, digest(summary_text), stamp, null, null, null, "model", true)
      audit_entries = [@audit_entries, @[marker_entry, summary_entry]]
      committed = [@[log_store.summary_message(summary_text)], @committed[cut..committed.len()]]
      let compact_rows = collect {
        for value in list_of(record.get("usage") ?? null) {
          var row = map_of(value)
          row["purpose"] = "compaction"
          yield row
        }
      }
      usage_rows = [@usage_rows, @compact_rows]
      last_pending = false
    } else if kind == "turn_pending" or kind == "effect_pending" {
      turn = number
      last_pending = true
    } else if kind == "turn_interrupted" {
      interrupted_turns += [messages]
      let cut = if messages.len() >= committed.len() { committed.len() } else { messages.len() }
      let tail = messages[cut..]
      interrupted_entries = [@interrupted_entries, @entries_of(tail, 0, stamp)]
      let rows = tool_calls_of(messages, cut, {})
      interrupted_calls = [@interrupted_calls, @[row for row in rows if map_of(row).get("committed")? == false]]
      interrupted_lifecycle += [{kind: "interrupted", turn_id: number, timestamp: stamp, class: null, detail: "turn interrupted by a hard kill"}]
      last_pending = false
    }
  }
  var entries = []
  var tool_calls = []
  if saw_compaction {
    var tail_entries = []
    var tail_calls = []
    if last_pending and last_messages.len() >= committed.len() {
      let tail = last_messages[committed.len()..last_messages.len()]
      tail_entries = entries_of(tail, 0, last_stamp)
      tail_calls = tool_calls_of(tail, 0, {})
    }
    entries = [@audit_entries, @tail_entries, @interrupted_entries]
    tool_calls = [@audit_calls, @tail_calls, @interrupted_calls]
  } else {
    let whole = if last_pending and last_messages.len() >= committed.len() { last_messages } else { committed }
    entries = [@entries_of(whole, committed.len(), last_stamp), @interrupted_entries]
    let committed_calls = tool_calls_of(whole, committed.len(), {})
    tool_calls = [@committed_calls, @interrupted_calls]
  }
  var lifecycle: List[Any] = [@interrupted_lifecycle]
  if last_pending {
    lifecycle += [{kind: "interrupted", turn_id: turn, timestamp: last_stamp, class: null, detail: "pending turn in session log"}]
  }
  let _ = interrupted_turns
  Ok(document(home, session, "legacy", cwd, created_at, last_stamp, entries, usage_rows, tool_calls, lifecycle, xd, xd_error))
}

## Read the xd task view from an xd store through xd's own observer command.
export proc xd_view(store: Str) -> Result[XdView, Error] {
  let root = e"XFX_XD_DIR" ?? ""
  return Ok({elements: [], error: "xd observation unavailable: XFX_XD_DIR is not set"}) when root.is_empty()
  let script = fp"{root}/xd.xsh"
  return Ok({elements: [], error: "xd observation unavailable: xd.xsh is missing"}) unless script.exists() ?? { |_| false }
  let runtime = applet.current_exe() ?? { |_| return Ok({elements: [], error: "xd observation unavailable: no runtime path"}) }
  let xsh = runtime.parent() / "xsh"
  let existing = e"XSH_MODULE_PATH" ?? ""
  let modules = if existing.is_empty() { root } else { f"{root}:{existing}" }
  let plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{script}", "observe", store, "--jsonl"], env: {XSH_MODULE_PATH: modules, XSH_PREPARED_CACHE: "off"}) ?? { |_| return Ok({elements: [], error: "xd observation unavailable: invalid runtime command"}) }
  let ran = process.capture(plan, max_output: 8388608) ?? { return Ok({elements: [], error: f"xd observation failed: {.message}"}) }
  if !ran.status.ok {
    return Ok({elements: [], error: "xd observation failed: xd.xsh observe exited non-zero"})
  }
  let output = ran.stdout.utf8() ?? { |_| "" }
  var elements = []
  for line in output.split(separator: "\n") {
    continue when line.trim().is_empty()
    if let Ok(value) = json.decode(line) {
      elements += [value]
    } else {
      return Ok({elements: [], error: "xd observation failed: invalid JSON lines"})
    }
  }
  Ok({elements: elements, error: null})
}

## Observe one session; null when neither store has it.
export proc observe_session(home: Path, session: Str, xd_store: Str?) -> Result[Map[Any]?, Error] {
  var elements = []
  var xd_error = null
  if let store = xd_store {
    let found = xd_view(store)?
    elements = found.elements
    xd_error = found.error
  }
  let compact = observe_compact(home, session, elements, xd_error)?
  return Ok(compact) when compact != null
  observe_legacy(home, session, elements, xd_error)
}

## Session ids present under one home's sessions/v2 directory.
export proc sessions(home: Path) -> Result[List[Str], Error] {
  let directory = home / "sessions/v2"
  return Ok([]) unless directory.is_dir() ?? { |_| false }
  let entries = fs.children(directory, ordered: true) ?? { |_| return Ok([]) }
  Ok([item.name for item in entries if !item.name.starts_with(".")])
}

## The most recently modified session id, or null when there is none.
export proc latest(home: Path) -> Result[Str?, Error] {
  var best = null
  var best_time = -1
  for id in sessions(home)? {
    for name in ["checkpoint.json", "log.jsonl"] {
      let info = (home / f"sessions/v2/{id}/{name}").metadata() ?? { |_| continue }
      if info.modified > best_time or (info.modified == best_time and id > (best ?? "")) {
        best_time = info.modified
        best = id
      }
    }
  }
  Ok(best)
}

## Render one observation document as JSON text.
export proc render(home: Path, wanted: Str?, xd_store: Str?) -> Result[Str, Error] {
  var target = ""
  if let id = wanted {
    target = id
  } else {
    guard let newest = latest(home)? else { fail "no session to observe" }
    target = newest
  }
  guard let observed = observe_session(home, target, xd_store)? else { fail f"session not found: {target}" }
  json.encode(observed)
}
