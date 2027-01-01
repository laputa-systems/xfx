##! Compact durable checkpoints referencing immutable transcript entries.

use fs
use hash
use json
use turn.step

## Upper bound for one serialized checkpoint, matching xd's checkpoint limit.
export const MAX_CHECKPOINT = 65536

## Compact checkpoint record: conversation messages live in the transcript chain.
export type Checkpoint = {
  v: Int,
  session: Str,
  config_digest: Str,
  committed_count: Int,
  committed_head: Str,
  count: Int,
  head: Str,
  phase: Str,
  pending: Str,
  step: Int,
  steps: Int,
  inputs: Int,
  outputs: Int,
  pending_start: Int,
  seen: List[Str],
  stop: Str?,
  cancelled: Bool,
  inflight: Str?,
  permission_id: Str?,
  permission_decision: Str?,
  text_digest: Str?,
  call_status: Str,
  cache_epoch: Str? = null,
  request_id: Str? = null,
  committed_request_id: Str? = null,
  usage: List[Any] = [],
  aborted_usage: List[Any] = [],
  pending_usage: List[Any] = [],
}

## Loaded session: checkpoint, config blob and reconstructed messages.
export type Saved = {home: Path, checkpoint: Checkpoint, config: step.Config, messages: List[Any], committed: List[Any]}

## Result of writing one checkpoint update and its new transcript entries.
export type SaveResult = {checkpoint: Checkpoint, bytes_written: Int, entries_written: Int}

type BlobWrite = {digest: Str, bytes_written: Int}
type ChainWrite = {head: Str, count: Int, bytes_written: Int, entries_written: Int}
type Entry = {prev: Str, message: Any}

proc root_of(home: Path) -> Result[FsRoot, Error] {
  fs.open_root(home)
}

proc valid_session(session: Str) -> Bool {
  rx"^[A-Za-z0-9_-]{1,128}$".matches(session)
}

proc checkpoint_rel(session: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fp"sessions/v2/{session}/checkpoint.json".require()?
}

proc blob_rel(session: Str, digest: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fail "invalid blob digest" unless rx"^[0-9a-f]{64}$".matches(digest)
  fp"sessions/v2/{session}/blobs/{digest}".require()?
}

proc entry_rel(session: Str, digest: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless valid_session(session)
  fail "invalid transcript digest" unless rx"^[0-9a-f]{64}$".matches(digest)
  fp"sessions/v2/{session}/transcript/{digest}.json".require()?
}

pure stop_text(value: step.Stop) -> Str {
  match value {
    step.EndTurn => "end_turn"
    step.Cancelled => "cancelled"
    step.Refused => "refused"
    step.MaxTurnRequests => "max_turn_requests"
    step.MaxTokens => "max_tokens"
    step.StoppedOn => "stopped_on"
  }
}

pure parse_stop(text: Str) -> step.Stop? {
  match text {
    "end_turn" => step.EndTurn
    "cancelled" => step.Cancelled
    "refused" => step.Refused
    "max_turn_requests" => step.MaxTurnRequests
    "max_tokens" => step.MaxTokens
    "stopped_on" => step.StoppedOn
    else => null
  }
}

pure phase_text(value: step.Phase) -> Str {
  match value {
    step.NeedSubmit => "submit"
    step.NeedTool => "tool"
    step.NeedCommit => "commit"
  }
}

proc parse_phase(text: Str) -> Result[step.Phase, Error] {
  match text {
    "submit" => Ok(step.NeedSubmit)
    "tool" => Ok(step.NeedTool)
    "commit" => Ok(step.NeedCommit)
    else => Err(error.failure("invalid checkpoint phase"))
  }
}

proc write_blob(root: FsRoot, session: Str, content: Str) -> Result[BlobWrite, Error] {
  let digest = hash.sha256(bytes.from_text(content)).hex()
  let rel = blob_rel(session, digest)?
  if root.exists(rel) ?? false {
    let existing = root.read_regular(rel, max_bytes: 4194304)?
    let text = existing.data as Str
    fail "corrupt blob" unless hash.sha256(bytes.from_text(text)).hex() == digest
    return Ok(BlobWrite(digest:, bytes_written: 0))
  }
  root.write_atomic(rel, content, mode: 0o600, replace: "regular_or_absent")
  Ok(BlobWrite(digest:, bytes_written: content.byte_len()))
}

proc read_blob(root: FsRoot, session: Str, digest: Str) -> Result[Str, Error] {
  let rel = blob_rel(session, digest)?
  let existing = root.read_regular(rel, max_bytes: 4194304)?
  let text = existing.data as Str
  fail "corrupt blob" unless hash.sha256(bytes.from_text(text)).hex() == digest
  Ok(text)
}

proc encode_config(config: step.Config) -> Result[Str, Error] {
  json.encode(config)?
}

## Copy usage rows with a new purpose and status, keeping every other field.
export proc tag_usage(rows: List[Any], label: Str) -> List[Any] {
  collect {
    for value in rows {
      if let Ok(found) = value.require(Map[Any]) {
        var row = found
        row["purpose"] = label
        row["status"] = label
        yield row
      }
    }
  }
}

proc encode_checkpoint(checkpoint: Checkpoint) -> Result[Str, Error] {
  let text = json.encode(checkpoint)?
  fail "checkpoint exceeds 64 KiB" when text.byte_len() > MAX_CHECKPOINT
  Ok(text)
}

proc write_checkpoint(root: FsRoot, session: Str, checkpoint: Checkpoint) -> Result[Int, Error] {
  let text = encode_checkpoint(checkpoint)?
  root.write_atomic(checkpoint_rel(session)?, text, mode: 0o600, replace: "regular_or_absent")
  Ok(text.byte_len())
}

proc read_checkpoint(root: FsRoot, session: Str) -> Result[Checkpoint, Error] {
  let rel = checkpoint_rel(session)?
  fail "missing session checkpoint" unless root.exists(rel) ?? false
  let snapshot = root.read_regular(rel, max_bytes: MAX_CHECKPOINT)?
  let text = snapshot.data as Str
  let checkpoint = json.decode(text)?.require(Checkpoint)?
  fail "unsupported checkpoint version" unless checkpoint.v == 1
  fail "mismatched checkpoint session" unless checkpoint.session == session
  fail "invalid checkpoint counts" unless checkpoint.count >= 0 and checkpoint.committed_count >= 0 and checkpoint.committed_count <= checkpoint.count
  fail "invalid checkpoint head" when checkpoint.count == 0 and checkpoint.head != ""
  fail "invalid committed head" when checkpoint.committed_count == 0 and checkpoint.committed_head != ""
  fail "invalid checkpoint steps" unless checkpoint.steps >= 1 and checkpoint.step >= 0 and checkpoint.step <= checkpoint.steps
  Ok(checkpoint)
}

proc read_entry(root: FsRoot, session: Str, digest: Str, seq: Int) -> Result[Entry, Error] {
  let rel = entry_rel(session, digest)?
  let snapshot = root.read_regular(rel, max_bytes: 4194304)?
  let text = snapshot.data as Str
  fail "corrupt transcript entry" unless hash.sha256(bytes.from_text(text)).hex() == digest
  let fields = json.decode(text)?.require(Map[Any])?
  fail "foreign transcript version" unless (fields.get("v") ?? 0) == 1
  fail "mismatched transcript sequence" unless (fields.get("seq") ?? 0) == seq
  let prev = fields.get("prev")?.require(Str)?
  let message = fields.get("message") ?? null
  Ok(Entry(prev:, message:))
}

proc append_message(root: FsRoot, session: Str, message: Any, seq: Int, prev: Str) -> Result[ChainWrite, Error] {
  let content = json.encode({v: 1, seq: seq, prev: prev, message: message}, field_order: ["v", "seq", "prev", "message"])?
  let digest = hash.sha256(bytes.from_text(content)).hex()
  let rel = entry_rel(session, digest)?
  var written = 0
  var entries = 0
  if root.exists(rel) ?? false {
    let snapshot = root.read_regular(rel, max_bytes: 4194304)?
    let text = snapshot.data as Str
    fail "corrupt transcript entry" unless text == content
  } else {
    root.write_atomic(rel, content, mode: 0o600, replace: "regular_or_absent")
    written = content.byte_len()
    entries = 1
  }
  Ok(ChainWrite(head: digest, count: seq, bytes_written: written, entries_written: entries))
}

proc append_messages(root: FsRoot, session: Str, messages: List[Any], start: Int, head: Str, count: Int) -> Result[ChainWrite, Error] {
  fail "message list shrank" when messages.len() < start
  var current_head = head
  var current_count = count
  var written = 0
  var entries = 0
  for index in range(start, messages.len()) {
    let message = messages[index]
    let appended = append_message(root, session, message, current_count + 1, current_head)?
    current_head = appended.head
    current_count = appended.count
    written += appended.bytes_written
    entries += appended.entries_written
  }
  Ok(ChainWrite(head: current_head, count: current_count, bytes_written: written, entries_written: entries))
}

proc walk_messages(root: FsRoot, checkpoint: Checkpoint, session: Str) -> Result[List[Any], Error] {
  var digest = checkpoint.head
  var seq = checkpoint.count
  var saw_committed = checkpoint.committed_count == 0
  let reversed: List[Any] = collect {
    while seq > 0 {
      let entry = read_entry(root, session, digest, seq)?
      if seq == checkpoint.committed_count {
        fail "committed head mismatch" unless digest == checkpoint.committed_head
        saw_committed = true
      }
      yield entry.message
      digest = entry.prev
      seq -= 1
    }
  }
  fail "missing committed transcript prefix" unless saw_committed
  fail "broken transcript genesis" unless digest == ""
  let total = reversed.len()
  Ok([reversed[total - 1 - index] for index in range(total)])
}

proc calls_from_messages(messages: List[Any], statuses: Str) -> Result[List[Any], Error] {
  var pending_names: Map[Any] = {}
  var pending_arguments: Map[Any] = {}
  var index = 0
  let calls: List[Any] = collect {
    for value in messages {
      let message = value.require(Map[Any])?
      let role = message.get("role")?.require(Str)?
      if role == "assistant" {
        let calls_value = message.get("tool_calls") ?? null
        if let Ok(items) = calls_value.require(List[Any]) {
          for item in items {
            let fields = item.require(Map[Any])?
            let fn_value = fields.get("function")?.require(Map[Any])?
            let id = fields.get("id")?.require(Str)?
            pending_names[id] = fn_value.get("name")?.require(Str)?
            pending_arguments[id] = fn_value.get("arguments")?.require(Str)?
          }
        }
      } else if role == "tool" {
        let id = message.get("tool_call_id")?.require(Str)?
        fail "tool result without assistant call" unless id in pending_names
        let text = message.get("content")?.require(Str)?
        let raw_arguments = pending_arguments.get(id)?.require(Str)?
        var arguments: Map[Any] = {}
        let decoded = json.decode(raw_arguments) ?? { |_| null }
        if let Ok(found) = decoded.require(Map[Any]) { arguments = found }
        fail "missing call status" when index >= statuses.count_chars()
        let flag = statuses.byte_slice(index, 1)
        let record: Map[Any] = {
          name: pending_names.get(id)?.require(Str)?,
          call_id: id,
          arguments: arguments,
          result: {text: text, bytes: text.byte_len(), truncated: false},
          status: if flag == "1" { "success" } else { "error" },
        }
        yield record
        index += 1
      }
    }
  }
  fail "call status count mismatch" unless index == statuses.count_chars()
  Ok(calls)
}

proc pending_from_messages(messages: List[Any], start: Int) -> Result[List[step.ToolCall], Error] {
  let found: List[step.ToolCall] = collect {
    for value in messages {
      let message = value.require(Map[Any])?
      if message.get("role")?.require(Str)? == "assistant" {
        let calls_value = message.get("tool_calls") ?? null
        if let Ok(items) = calls_value.require(List[Any]) {
          for item in items {
            let fields = item.require(Map[Any])?
            let fn_value = fields.get("function")?.require(Map[Any])?
            let call_id = fields.get("id")?.require(Str)?
            let call_name = fn_value.get("name")?.require(Str)?
            let call_arguments = fn_value.get("arguments")?.require(Str)?
            yield step.ToolCall(id: call_id, name: call_name, arguments: call_arguments)
          }
        }
      }
    }
  }
  fail "pending tools without an assistant call" when found.is_empty()
  fail "invalid pending start" when start < 0 or start > found.len()
  Ok(found[start..found.len()])
}

## Create a new compact-checkpoint session with no transcript entries.
export proc create(home: Path, session: Str, config: step.Config) -> Result[Unit, Error] {
  fail "invalid session id" unless valid_session(session)
  let root = root_of(home)?
  let checkpoint_path = checkpoint_rel(session)?
  fail "session already exists" when root.exists(checkpoint_path) ?? false
  let directory = fp"sessions/v2/{session}".require(RelPath)?
  let blobs = fp"sessions/v2/{session}/blobs".require(RelPath)?
  let transcripts = fp"sessions/v2/{session}/transcript".require(RelPath)?
  root.mkdir(p"sessions/v2", mode: 0o700, parents: true)
  root.mkdir(directory, mode: 0o700, parents: true)
  root.mkdir(blobs, mode: 0o700, parents: true)
  root.mkdir(transcripts, mode: 0o700, parents: true)
  let config_text = encode_config(config)?
  let config_blob = write_blob(root, session, config_text)?
  let checkpoint = Checkpoint(v: 1, session:, config_digest: config_blob.digest, committed_count: 0, committed_head: "", count: 0, head: "",
    phase: "submit", pending: "none", step: 0, steps: config.steps, inputs: 0, outputs: 0, pending_start: 0, seen: [], stop: null,
    cancelled: false, inflight: null, permission_id: null, permission_decision: null, text_digest: null, call_status: "",
    cache_epoch: step.cache_epoch(config), request_id: null, committed_request_id: null, usage: [], aborted_usage: [], pending_usage: [])
  let _ = write_checkpoint(root, session, checkpoint)?
  Ok(())
}

## Load a session's checkpoint, config and transcript-derived messages.
export proc load(home: Path, session: Str, allow_pending: Bool) -> Result[Saved, Error] {
  let root = root_of(home)?
  let checkpoint = read_checkpoint(root, session)?
  fail "pending session state" when !allow_pending and checkpoint.pending != "none"
  let config_text = read_blob(root, session, checkpoint.config_digest)?
  let config = json.decode(config_text)?.require(step.Config)?
  let messages = walk_messages(root, checkpoint, session)?
  let committed_count = checkpoint.committed_count
  let committed = messages[0..committed_count]
  Ok(Saved(home:, checkpoint:, config:, messages:, committed:))
}

## Rebuild the serializable reducer state from a pending checkpoint.
export proc restore(saved: Saved) -> Result[step.State, Error] {
  let checkpoint = saved.checkpoint
  fail "checkpoint has no pending turn" when checkpoint.pending == "none"
  let phase = parse_phase(checkpoint.phase)?
  let stop = if let value = checkpoint.stop { parse_stop(value) } else { null }
  var text = ""
  if let digest = checkpoint.text_digest {
    let root = root_of(saved.home)?
    text = read_blob(root, saved.checkpoint.session, digest)?
  }
  let uncommitted = saved.messages[checkpoint.committed_count..saved.messages.len()]
  let calls = calls_from_messages(uncommitted, checkpoint.call_status)?
  let pending = if phase == .NeedTool { pending_from_messages(uncommitted, checkpoint.pending_start)? } else { [] }
  fail "pending phase without calls" when phase == .NeedTool and pending.is_empty()
  Ok(step.State(version: 1, config: saved.config, messages: saved.messages, calls:, seen: checkpoint.seen, pending:,
    step: checkpoint.step, inputs: checkpoint.inputs, outputs: checkpoint.outputs, phase:, stop:, text:,
    cancelled: checkpoint.cancelled, inflight: checkpoint.inflight, permission_id: checkpoint.permission_id, permission_decision: checkpoint.permission_decision,
    request_id: checkpoint.request_id, usage: checkpoint.pending_usage))
}

proc call_flag(record: Any) -> Str {
  if record is Map[Any] {
    let raw = record.get("status") ?? null
    if raw is Str {
      if let Ok(status) = raw.require(Str) {
        return "1" when status == "success"
      }
    }
  }
  "0"
}

proc statuses_of(calls: List[Any]) -> Result[Str, Error] {
  Ok([call_flag(record) for record in calls].join(""))
}

proc pending_start_of(state: step.State) -> Int {
  return 0 when state.phase != .NeedTool
  state.calls.len()
}

## Persist a boundary state: append new transcript entries, then the compact checkpoint.
export proc save(home: Path, session: Str, state: step.State, pending: Str) -> Result[SaveResult, Error] {
  fail "invalid pending marker" unless pending == "turn_pending" or pending == "effect_pending"
  let root = root_of(home)?
  let checkpoint = read_checkpoint(root, session)?
  let config_text = encode_config(state.config)?
  fail "checkpoint config mismatch" unless hash.sha256(bytes.from_text(config_text)).hex() == checkpoint.config_digest
  fail "message list shrank" when state.messages.len() < checkpoint.count
  let appended = append_messages(root, session, state.messages, checkpoint.count, checkpoint.head, checkpoint.count)?
  let text_blob = if state.text.is_empty() { BlobWrite("", 0) } else { write_blob(root, session, state.text)? }
  let text_digest = if state.text.is_empty() { null } else { text_blob.digest }
  let statuses = statuses_of(state.calls)?
  let stop_value = if let value = state.stop { stop_text(value) } else { null }
  let next = Checkpoint(v: 1, session:, config_digest: checkpoint.config_digest, committed_count: checkpoint.committed_count,
    committed_head: checkpoint.committed_head, count: appended.count, head: appended.head, phase: phase_text(state.phase), pending:,
    step: state.step, steps: state.config.steps, inputs: state.inputs, outputs: state.outputs, pending_start: pending_start_of(state),
    seen: state.seen, stop: stop_value, cancelled: state.cancelled, inflight: state.inflight, permission_id: state.permission_id,
    permission_decision: state.permission_decision, text_digest:, call_status: statuses,
    cache_epoch: checkpoint.cache_epoch ?? step.cache_epoch(state.config), request_id: state.request_id, committed_request_id: checkpoint.committed_request_id,
    usage: checkpoint.usage, aborted_usage: checkpoint.aborted_usage, pending_usage: state.usage)
  let written = write_checkpoint(root, session, next)?
  Ok(SaveResult(checkpoint: next, bytes_written: appended.bytes_written + text_blob.bytes_written + written, entries_written: appended.entries_written))
}

## Commit the current turn as the new durable transcript prefix.
export proc commit(home: Path, session: Str, state: step.State) -> Result[SaveResult, Error] {
  let root = root_of(home)?
  let checkpoint = read_checkpoint(root, session)?
  let config_text = encode_config(state.config)?
  fail "checkpoint config mismatch" unless hash.sha256(bytes.from_text(config_text)).hex() == checkpoint.config_digest
  fail "message list shrank" when state.messages.len() < checkpoint.count
  let appended = append_messages(root, session, state.messages, checkpoint.count, checkpoint.head, checkpoint.count)?
  let next = Checkpoint(v: 1, session:, config_digest: checkpoint.config_digest, committed_count: appended.count,
    committed_head: appended.head, count: appended.count, head: appended.head, phase: "submit", pending: "none", step: 0,
    steps: state.config.steps, inputs: 0, outputs: 0, pending_start: 0, seen: [], stop: null, cancelled: false, inflight: null,
    permission_id: null, permission_decision: null, text_digest: null, call_status: "",
    cache_epoch: checkpoint.cache_epoch ?? step.cache_epoch(state.config), request_id: state.request_id, committed_request_id: state.request_id,
    usage: [@checkpoint.usage, @state.usage], aborted_usage: checkpoint.aborted_usage, pending_usage: [])
  let written = write_checkpoint(root, session, next)?
  Ok(SaveResult(checkpoint: next, bytes_written: appended.bytes_written + written, entries_written: appended.entries_written))
}

## Drop an uncommitted turn back to the committed transcript prefix.
export proc abort(home: Path, session: Str) -> Result[SaveResult, Error] {
  let root = root_of(home)?
  let checkpoint = read_checkpoint(root, session)?
  return Ok(SaveResult(checkpoint:, bytes_written: 0, entries_written: 0)) when checkpoint.pending == "none"
  let next = Checkpoint(v: 1, session:, config_digest: checkpoint.config_digest, committed_count: checkpoint.committed_count,
    committed_head: checkpoint.committed_head, count: checkpoint.committed_count, head: checkpoint.committed_head, phase: "submit",
    pending: "none", step: 0, steps: checkpoint.steps, inputs: 0, outputs: 0, pending_start: 0, seen: [], stop: null, cancelled: false, inflight: null,
    permission_id: null, permission_decision: null, text_digest: null, call_status: "",
    cache_epoch: checkpoint.cache_epoch, request_id: checkpoint.committed_request_id, committed_request_id: checkpoint.committed_request_id,
    usage: checkpoint.usage, aborted_usage: [@checkpoint.aborted_usage, @tag_usage(checkpoint.pending_usage, "aborted")], pending_usage: [])
  let written = write_checkpoint(root, session, next)?
  Ok(SaveResult(checkpoint: next, bytes_written: written, entries_written: 0))
}
