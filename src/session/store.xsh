##! Durable single-writer session storage under `sessions/v2/<id>/log.jsonl`.
##!
##! The log is newline-terminated JSONL with a 524288-byte bound. `session_created`
##! records `v:1, seq, ts, kind, id, workspace, role:"root", provider, model`.
##! Journal records carry `v:1, seq, ts, kind, turn, messages`; kinds are
##! `turn_pending`, `effect_pending`, `turn_interrupted`, and `turn_committed`.
##! Compaction records carry `v:1, seq, ts, kind:"turn_compacted", summarized,
##! through_seq, summary, model, provider, usage` and are only valid between
##! turns; they replace the summarized leading history with a synthetic context
##! message while the original committed messages remain in the log. A torn tail,
##! missing final newline, oversized file, foreign version, unknown kind, or
##! mismatched identity fails closed. `begin(..., resume: true)` still refuses a
##! pending journal for the headless CLI contract; `begin(..., resume: true,
##! recover: true)` appends one `turn_interrupted` record carrying the abandoned
##! turn and its uncommitted messages, then resumes from the committed prefix
##! without replaying effects (used by ACP resume). Every update replaces the log
##! atomically with mode 0600. `inspect` reads one log without writing or repairing
##! it and reports its lifecycle for session navigation.

## Maximum byte length of one session journal.
export const MAX_LOG = 524288

## Prefix of the synthetic context message rebuilt from a compaction summary.
export const SUMMARY_PREFIX = "Conversation summary (compacted context):\n"

enum Phase { Ready, Pending, Effect }
enum Entry { Submission, Action, Interrupted, Compaction, Commit }

proc transition(phase: Phase, kind: Entry) -> Result[Phase] {
  match kind {
    Submission => {
      fail "duplicate submission" if phase == Pending
      Ok(Pending)
    }
    Action => {
      fail "effect without submission" if phase == Ready
      Ok(Effect)
    }
    Interrupted => {
      fail "interruption without pending turn" if phase == Ready
      Ok(Ready)
    }
    Compaction => {
      fail "compaction during pending turn" unless phase == Ready
      Ok(Ready)
    }
    Commit => {
      fail "commit without submission" unless phase == Pending
      Ok(Ready)
    }
  }
}

type Snapshot = {raw: Str, committed: Str, seq: Int, turn: Int, commits: Int, phase: Phase, history: List[Any], pending_messages: List[Any], usage: List[Any], created: Int, updated: Int}

## The identity and home of one durable session log.
export type Store = {home: Path, id: Str, workspace: Str, provider: Str, model: Str}

## Committed conversation history with accumulated prompt/output token totals and log size.
export type Committed = {history: List[Any], inputs: Int, outputs: Int, bytes: Int}

## Lifecycle classification of a session log for read-only navigation.
export enum Life { Settled, Awaiting, Empty }

## Read-only summary of one session log for listing and selecting sessions.
export type Summary = {
  id: Str,
  workspace: Str,
  provider: Str,
  model: Str,
  created: Int,
  updated: Int,
  turns: Int,
  messages: Int,
  prompt: Str,
  life: Life,
}

## One durable compaction: summary text replacing the leading committed messages.
export type CompactionRecord = {summary: Str, summarized: Int, model: Str, provider: Str, usage: List[Any]}

## Build the synthetic context message that replaces summarized history.
export proc summary_message(summary: Str) -> Any {
  {role: "user", content: SUMMARY_PREFIX + summary}
}

proc as_text(value: Any) -> Str? {
  if value is Str {
    if let Ok(found) = value.require(Str) { found } else { null }
  } else { null }
}

proc as_int(value: Any) -> Int? {
  if value is Int {
    if let Ok(found) = value.require(Int) { found } else { null }
  } else { null }
}

proc as_fields(value: Any) -> Map[Any]? {
  if value is Map[Any] {
    if let Ok(found) = value.require(Map[Any]) { found } else { null }
  } else { null }
}

proc as_list(value: Any) -> List[Any]? {
  if value is List[Any] {
    if let Ok(found) = value.require(List[Any]) { found } else { null }
  } else { null }
}

proc log_path(id: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fp"sessions/v2/{id}/log.jsonl".require()?
}

proc parse_state(s: Store, text: Str) -> Result[Snapshot, Error] {
  fail "torn session log" unless text.ends_with("\n")
  let parts = text.split(separator: "\n")
  var seq = 0
  var turn = 0
  var commits = 0
  var phase = Ready
  var effective = []
  var committed_end = 0
  var pending_messages = []
  var usage = []
  var first = true
  var created = 0
  var updated = 0
  for index in range(parts.len()) {
    let line = parts[index]
    continue when index == parts.len() - 1 and line.is_empty()
    fail "empty session record" if line.is_empty()
    let decoded = json.decode(line) ?? { |_| fail "malformed session record" }
    let record = if let found = as_fields(decoded) { found } else { fail "session record is not an object" }
    let version = as_int(record.get("v") ?? null) ?? 0
    fail "foreign session version" unless version == 1
    let number = as_int(record.get("seq") ?? null) ?? -1
    fail "invalid session sequence" unless number == seq + 1
    let stamp = as_int(record.get("ts") ?? null) ?? -1
    fail "invalid session timestamp" when stamp < 0
    let kind = as_text(record.get("kind") ?? null) ?? ""
    seq += 1
    if first {
      fail "expected session_created record" unless kind == "session_created"
      fail "mismatched session id" unless (as_text(record.get("id") ?? null) ?? "") == s.id
      fail "mismatched session workspace" unless (as_text(record.get("workspace") ?? null) ?? "") == s.workspace
      fail "mismatched session role" unless (as_text(record.get("role") ?? null) ?? "") == "root"
      fail "mismatched session provider" unless (as_text(record.get("provider") ?? null) ?? "") == s.provider
      fail "mismatched session model" unless (as_text(record.get("model") ?? null) ?? "") == s.model
      first = false
      created = stamp
      updated = stamp
      committed_end = index
      continue
    }
    updated = stamp
    let entry = match kind {
      "turn_pending" => Submission
      "effect_pending" => Action
      "turn_interrupted" => Interrupted
      "turn_compacted" => Compaction
      "turn_committed" => Commit
      else => { fail "unknown session record" }
    }
    if entry is Compaction {
      phase = transition(phase, entry)?
      let summary = if let found = as_text(record.get("summary") ?? null) { found } else { fail "missing compaction summary" }
      fail "empty compaction summary" when summary.trim().is_empty()
      let summarized = as_int(record.get("summarized") ?? null) ?? -1
      fail "invalid compaction count" unless summarized >= 1 and summarized <= effective.len()
      if let through = as_int(record.get("through_seq") ?? null) {
        fail "invalid compaction sequence" unless through >= 1 and through <= seq - 1
      }
      effective = [@[summary_message(summary)], @effective[summarized..effective.len()]]
      committed_end = index
      let rows = as_list(record.get("usage") ?? null) ?? []
      usage = [@usage, @rows]
      continue
    }
    let expected_turn = turn + 1
    let record_turn = as_int(record.get("turn") ?? null) ?? 0
    fail "mismatched session turn" unless record_turn == expected_turn
    let messages = if let found = as_list(record.get("messages") ?? null) { found } else { fail "missing session messages" }
    phase = transition(phase, entry)?
    if entry is Submission or entry is Action {
      pending_messages = messages
    }
    if phase == Ready {
      turn += 1
      if entry is Commit {
        commits += 1
        effective = messages
        committed_end = index
        let rows = as_list(record.get("usage") ?? null) ?? []
        usage = [@usage, @rows]
      }
    }
  }
  fail "empty session log" if seq == 0
  let committed_raw = parts[0..committed_end + 1].join("\n") + "\n"
  Ok(Snapshot(raw: text, committed: committed_raw, seq:, turn:, commits:, phase:, history: effective, pending_messages:, usage:, created:, updated:))
}

proc read_state(root: FsRoot, s: Store) -> Result[Snapshot, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(s.id)
  fail "missing workspace" if s.workspace.is_empty()
  fail "missing provider" if s.provider.is_empty()
  fail "missing model" if s.model.is_empty()
  let path = log_path(s.id)?
  let snapshot = root.read_regular(path, max_bytes: MAX_LOG)?
  let text = snapshot.data.utf8() ?? { |_| fail "session log is not UTF-8" }
  parse_state(s, text)
}

proc submission_line(state: Snapshot, messages: List[Any]) -> Result[Str, Error] {
  let record: Map[Any] = {
    v: 1,
    seq: state.seq + 1,
    ts: time.now(),
    kind: "turn_pending",
    turn: state.turn + 1,
    messages: messages,
  }
  json.encode(record, field_order: ["v", "seq", "ts", "kind", "turn", "messages"])
}

proc append_state(s: Store, kind: Entry, messages: List[Any], usage: List[Any] = []) {
  let root = fs.open_root(s.home)?
  let path = log_path(s.id)?
  let state = read_state(root, s)?
  let _ = transition(state.phase, kind)?
  let line = if kind is Submission {
    submission_line(state, messages)?
  } else {
    let label = match kind {
      Submission => "turn_pending"
      Action => "effect_pending"
      Interrupted => "turn_interrupted"
      Compaction => { fail "compaction record requires store.compact" }
      Commit => "turn_committed"
    }
    var record: Map[Any] = {
      v: 1,
      seq: state.seq + 1,
      ts: time.now(),
      kind: label,
      turn: state.turn + 1,
      messages: messages,
    }
    var order = ["v", "seq", "ts", "kind", "turn", "messages"]
    if kind is Commit {
      record["usage"] = usage
      order += ["usage"]
    }
    json.encode(record, field_order: order)?
  }
  let text = state.raw + line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

## Project the session log byte length after a submission record with these messages.
## Fails when the session is not settled, so a caller can decide to compact first.
export proc project_submit(s: Store, messages: List[Any]) -> Result[Int, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "cannot project a pending session" unless state.phase == Ready
  let line = submission_line(state, messages)?
  Ok(state.raw.byte_len() + line.byte_len() + 1)
}

## Open a new session log or resume a committed root session bound to its identity.
export proc begin(home: Path, workspace: Str, id: Str, provider: Str, model: Str, resume: Bool, recover = false) -> Result[Store, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  let root = fs.open_root(home)?
  let path = log_path(id)?
  let store = Store(home:, id:, workspace:, provider:, model:)
  if resume {
    let state = read_state(root, store)?
    fail "pending session state" when state.phase != Ready and !recover
    if state.phase != Ready {
      let record: Map[Any] = {
        v: 1,
        seq: state.seq + 1,
        ts: time.now(),
        kind: "turn_interrupted",
        turn: state.turn + 1,
        messages: state.pending_messages,
        reason: "interrupted",
      }
      let line = json.encode(record, field_order: ["v", "seq", "ts", "kind", "turn", "messages", "reason"])?
      let text = state.raw + line + "\n"
      fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
      root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
    }
    return Ok(store)
  }
  fail "session already exists" if root.exists(path)
  let directory = fp"sessions/v2/{id}".require(RelPath)?
  root.mkdir(p"sessions/v2", mode: 0o700, parents: true)
  root.mkdir(directory, mode: 0o700, parents: true)
  let record: Map[Any] = {
    v: 1,
    seq: 1,
    ts: time.now(),
    kind: "session_created",
    id: id,
    workspace: workspace,
    role: "root",
    provider: provider,
    model: model,
  }
  let line = json.encode(record, field_order: ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"])?
  let text = line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  Ok(store)
}

## Read a settled session's committed history and summed prompt/output token totals.
export proc committed(s: Store) -> Result[Committed, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "pending session state" unless state.phase == Ready
  var inputs = 0
  var outputs = 0
  for row in state.usage {
    let fields = as_fields(row) ?? {}
    inputs += as_int(fields.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(fields.get("output_tokens") ?? null) ?? 0
  }
  Ok(Committed(history: state.history, inputs:, outputs:, bytes: state.raw.byte_len()))
}

proc first_prompt(messages: List[Any]) -> Str {
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      if (as_text(fields.get("role") ?? null) ?? "") == "user" {
        return as_text(fields.get("content") ?? null) ?? ""
      }
    }
  }
  ""
}

## Read one session log without modifying it and classify its committed content.
export proc inspect(home: Path, id: Str) -> Result[Summary, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let path = log_path(id)?
  let snapshot = root.read_regular(path, max_bytes: MAX_LOG)?
  let text = snapshot.data.utf8() ?? { |_| fail "session log is not UTF-8" }
  fail "torn session log" unless text.ends_with("\n")
  let head_line = text.split(separator: "\n")[0]
  let decoded = json.decode(head_line) ?? { |_| fail "malformed session record" }
  let record = if let found = as_fields(decoded) { found } else { fail "session record is not an object" }
  guard let workspace = as_text(record.get("workspace") ?? null) else { fail "missing workspace" }
  guard let provider = as_text(record.get("provider") ?? null) else { fail "missing provider" }
  guard let model = as_text(record.get("model") ?? null) else { fail "missing model" }
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  let s = Store(home:, id:, workspace:, provider:, model:)
  let state = parse_state(s, text)?
  let life = if state.phase != Ready { Awaiting } else if state.commits == 0 { Empty } else { Settled }
  Ok(Summary(id:, workspace:, provider:, model:, created: state.created, updated: state.updated, turns: state.commits, messages: state.history.len(), prompt: first_prompt(state.history), life:))
}

## Return the committed conversation history of a settled session.
export proc history(s: Store) -> Result[List[Any], Error] {
  let found = committed(s)?
  Ok(found.history)
}

## Journal the conversation before a provider submission. A turn already pending a
## submission (Stop-hook re-ask after a final reply) records the re-ask as an effect
## first, so the journal keeps alternating pending and effect records to its commit.
export proc pending(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  if state.phase == Pending {
    append_state(s, Action, messages)
  }
  append_state(s, Submission, messages)
}

## Journal the conversation before a read-only tool effect.
export proc effect(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  append_state(s, Action, messages)
}

## Commit the conversation as a durable turn and clear pending state.
export proc finish(s: Store, messages: List[Any], usage: List[Any] = []) -> Result[Unit, Error] {
  append_state(s, Commit, messages, usage)
}

## Append a durable compaction record between committed turns. The effective history
## becomes the summary context plus the messages after the summarized prefix; the
## original committed records stay in the log for audit.
export proc compact(s: Store, record: CompactionRecord) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let path = log_path(s.id)?
  let state = read_state(root, s)?
  fail "cannot compact a pending session" unless state.phase == Ready
  fail "nothing to compact" when state.history.is_empty()
  fail "invalid compaction count" unless record.summarized >= 1 and record.summarized <= state.history.len()
  fail "empty compaction summary" when record.summary.trim().is_empty()
  let row: Map[Any] = {
    v: 1,
    seq: state.seq + 1,
    ts: time.now(),
    kind: "turn_compacted",
    summarized: record.summarized,
    through_seq: state.seq,
    summary: record.summary,
    model: record.model,
    provider: record.provider,
    usage: record.usage,
  }
  let order = ["v", "seq", "ts", "kind", "summarized", "through_seq", "summary", "model", "provider", "usage"]
  let line = json.encode(row, field_order: order)?
  let text = state.raw + line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

## Abort an uncommitted turn for one session id from its own journal header.
export proc abort_id(home: Path, id: Str) -> Result[Unit, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let path = log_path(id)?
  let snapshot = root.read_regular(path, max_bytes: MAX_LOG)?
  let text = snapshot.data.utf8() ?? { |_| fail "session log is not UTF-8" }
  fail "torn session log" unless text.ends_with("\n")
  let header = text.split("\n")[0]
  let decoded = json.decode(header) ?? { |_| fail "malformed session record" }
  let record = if let found = as_fields(decoded) { found } else { fail "session record is not an object" }
  let workspace = as_text(record.get("workspace") ?? null) ?? ""
  let provider = as_text(record.get("provider") ?? null) ?? ""
  let model = as_text(record.get("model") ?? null) ?? ""
  let store = Store(home:, id:, workspace:, provider:, model:)
  abort(store)
}

## Drop an uncommitted turn so a cancelled or refused request can resume from the last commit.
export proc abort(s: Store) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let path = log_path(s.id)?
  let snapshot = read_state(root, s)?
  return Ok(()) when snapshot.phase == Ready
  root.write_atomic(path, snapshot.committed, mode: 0o600, replace: "regular_or_absent")
}
