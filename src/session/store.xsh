##! Durable single-writer session storage under `sessions/v2/<id>/`.
##!
##! A session journal is newline-terminated JSONL split into bounded segments. The active
##! segment `sessions/v2/<id>/log.jsonl` holds at most MAX_LOG bytes and every update replaces
##! it atomically with mode 0600. When a settled record does not fit, the active segment is
##! sealed: the file is renamed unchanged to `segments/NNNNNN.jsonl` (immutable afterwards)
##! and a fresh `log.jsonl` begins with the same `session_created` identity header at the
##! next global `seq`, together with the record that triggered the roll. Sealed segments are
##! numbered 1..N contiguously and replayed in order before the active segment; `seq`
##! increases by one per record across segments, so every record has one unambiguous
##! sequence. A roll happens only at a settled boundary (`phase == Ready`), never mid-turn,
##! so a turn's `turn_pending`, `effect_pending`, `turn_interrupted` and `turn_committed`
##! records stay in one segment. Roll order: rename the active segment into `segments/` and
##! fsync that directory, then publish the new active segment atomically. A crash before the
##! rename leaves the old single log; a crash after it leaves the sealed segment and no
##! active log, which reads as the settled sealed history and heals by writing the fresh
##! header with the next record. A gap in segment numbering, an unexpected entry, an
##! oversized segment, a torn tail, a missing final newline, a bad record, a foreign version,
##! an unknown kind, or a mismatched identity fails closed.
##!
##! The first record of every segment is `session_created` and records `v:1, seq, ts, kind,
##! id, workspace, role:"root", provider, model`. Journal records carry `v:1, seq, ts, kind,
##! turn, messages`; kinds are `turn_pending`, `effect_pending`, `turn_interrupted`, and
##! `turn_committed`. Compaction records carry `v:1, seq, ts, kind:"turn_compacted",
##! summarized, through_seq, summary, model, provider, usage` and are only valid between
##! turns; they replace the summarized leading history with a synthetic context message while
##! the original committed messages remain in the journal. `begin(..., resume: true)` still
##! refuses a pending journal for the headless CLI contract; `begin(..., resume: true,
##! recover: true)` appends one `turn_interrupted` record carrying the abandoned turn and its
##! uncommitted messages, then resumes from the committed prefix without replaying effects
##! (used by ACP resume). `inspect` reads a journal without writing or repairing it and
##! reports its lifecycle for session navigation.

## Maximum byte length of one session journal segment.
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

type Snapshot = {raw: Str, committed: Str, seq: Int, turn: Int, commits: Int, phase: Phase, history: List[Any], pending_messages: List[Any], usage: List[Any], created: Int, updated: Int, segment: Int, total_bytes: Int, turns: List[Any]}

## The identity and home of one durable session log.
export type Store = {home: Path, id: Str, workspace: Str, provider: Str, model: Str}

## Committed conversation history with accumulated prompt/output token totals and journal size.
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
  title: Str = "",
}

## One committed or interrupted turn as restored screens show it: the messages it
## added, its provider output tokens and its outcome (completed, cancelled or failed).
export type TurnRecord = {messages: List[Any], outputs: Int, status: Str}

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

proc segments_path(id: Str) -> Result[RelPath, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fp"sessions/v2/{id}/segments".require()?
}

proc segment_path(id: Str, segment: Int) -> Result[RelPath, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fail "invalid session segment" unless segment >= 1 and segment <= 999999
  let name = f"{segment:06}"
  fp"sessions/v2/{id}/segments/{name}.jsonl".require()?
}

proc decode_record(line: Str) -> Result[Map[Any], Error] {
  fail "empty session record" if line.is_empty()
  let decoded = json.decode(line) ?? { |_| fail "malformed session record" }
  let record = if let found = as_fields(decoded) { found } else { fail "session record is not an object" }
  let version = as_int(record.get("v") ?? null) ?? 0
  fail "foreign session version" unless version == 1
  Ok(record)
}

proc identity_line(s: Store, seq: Int, stamp: Int) -> Result[Str, Error] {
  let record: Map[Any] = {
    v: 1,
    seq: seq,
    ts: stamp,
    kind: "session_created",
    id: s.id,
    workspace: s.workspace,
    role: "root",
    provider: s.provider,
    model: s.model,
  }
  json.encode(record, field_order: ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"])
}

proc read_segment(root: FsRoot, rel: RelPath) -> Result[Str, Error] {
  let attempt = root.read_regular(rel, max_bytes: MAX_LOG)
  if let Err(cause) = attempt {
    if let Ok(info) = root.metadata(rel) {
      fail "session log exceeds limit" when info.size > MAX_LOG
    }
    return Err(cause)
  }
  let snapshot = attempt?
  snapshot.data.utf8() ?? { |_| fail "session log is not UTF-8" }
}

proc read_sealed(root: FsRoot, id: Str) -> Result[List[Str], Error] {
  let directory = segments_path(id)?
  return Ok([]) unless root.exists(directory)
  fail "invalid session segments" unless root.metadata(directory)?.kind == "dir"
  let listing = root.children(directory, ordered: true)?
  fail "invalid session segments" unless listing.enumeration_succeeded
  var expected = 1
  let texts: List[Str] = collect {
    for child in listing.children {
      let name = child.name()
      fail "invalid session segment" unless rx"^[0-9]{6}\.jsonl$".matches(name)
      guard let number = name[0..6].parse_int() else { fail "invalid session segment" }
      fail "missing session segment" unless number == expected
      expected += 1
      yield read_segment(root, segment_path(id, number)?)?
    }
  }
  Ok(texts)
}

proc parse_state(s: Store, sealed: List[Str], active: Str?) -> Result[Snapshot, Error] {
  var chunks: List[Str] = [@sealed]
  if let text = active { chunks += [text] }
  let chunk_count = chunks.len()
  let segment = sealed.len() + 1
  var seq = 0
  var turn = 0
  var commits = 0
  var phase = Ready
  var effective = []
  var pending_messages = []
  var usage = []
  var created = -1
  var updated = 0
  var total_bytes = 0
  var raw = ""
  var committed_text = ""
  var turns: List[Any] = []
  var effective_count = 0
  for chunk_index in range(chunk_count) {
    let text = chunks[chunk_index]
    total_bytes += text.byte_len()
    fail "torn session log" unless text.ends_with("\n")
    let parts = text.split(separator: "\n")
    var first = true
    var committed_end = 0
    for index in range(parts.len()) {
      let line = parts[index]
      continue when index == parts.len() - 1 and line.is_empty()
      let record = decode_record(line)?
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
        if created < 0 { created = stamp }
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
        effective_count = effective.len()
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
          let rows = as_list(record.get("usage") ?? null) ?? []
          var outputs = 0
          for row in rows {
            if let Ok(fields) = row.require(Map[Any]) {
              outputs += as_int(fields.get("output_tokens") ?? null) ?? 0
            }
          }
          let base = if effective_count < messages.len() { effective_count } else { messages.len() }
          turns += [{messages: messages[base..messages.len()], outputs: outputs, status: "completed"}]
          effective = messages
          effective_count = effective.len()
          committed_end = index
          usage = [@usage, @rows]
        } else if entry is Interrupted {
          let reason = as_text(record.get("reason") ?? null) ?? ""
          let outcome_status = if reason == "cancelled" { "cancelled" } else { "failed" }
          let base = if effective_count < pending_messages.len() { effective_count } else { pending_messages.len() }
          turns += [{messages: pending_messages[base..pending_messages.len()], outputs: 0, status: outcome_status}]
        }
      }
    }
    if active != null and chunk_index == chunk_count - 1 {
      raw = text
      committed_text = parts[0..committed_end + 1].join("\n") + "\n"
    } else {
      fail "pending session segment" unless phase == Ready
    }
  }
  if active == null {
    let line = identity_line(s, seq + 1, updated)?
    let text = line + "\n"
    seq += 1
    raw = text
    committed_text = text
  }
  fail "empty session log" if seq == 0
  Ok(Snapshot(raw:, committed: committed_text, seq:, turn:, commits:, phase:, history: effective, pending_messages:, usage:, created:, updated:, segment:, total_bytes:, turns:))
}

proc read_state(root: FsRoot, s: Store) -> Result[Snapshot, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(s.id)
  fail "missing workspace" if s.workspace.is_empty()
  fail "missing provider" if s.provider.is_empty()
  fail "missing model" if s.model.is_empty()
  let path = log_path(s.id)?
  let sealed = read_sealed(root, s.id)?
  if !root.exists(path) {
    if sealed.is_empty() {
      let _ = root.read_regular(path, max_bytes: MAX_LOG)?
    }
    return parse_state(s, sealed, null)
  }
  let active = read_segment(root, path)?
  return parse_state(s, sealed, null) when !sealed.is_empty() and active == sealed[-1]
  parse_state(s, sealed, active)
}

proc submission_line(state: Snapshot, seq: Int, messages: List[Any]) -> Result[Str, Error] {
  let record: Map[Any] = {
    v: 1,
    seq: seq,
    ts: time.now(),
    kind: "turn_pending",
    turn: state.turn + 1,
    messages: messages,
  }
  json.encode(record, field_order: ["v", "seq", "ts", "kind", "turn", "messages"])
}

proc entry_line(state: Snapshot, kind: Entry, seq: Int, messages: List[Any], usage: List[Any]) -> Result[Str, Error] {
  return submission_line(state, seq, messages) when kind is Submission
  let label = match kind {
    Submission => "turn_pending"
    Action => "effect_pending"
    Interrupted => "turn_interrupted"
    Compaction => { fail "compaction record requires store.compact" }
    Commit => "turn_committed"
  }
  var record: Map[Any] = {
    v: 1,
    seq: seq,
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
  if kind is Interrupted {
    record["reason"] = "interrupted"
    order += ["reason"]
  }
  json.encode(record, field_order: order)
}

proc write_active(root: FsRoot, s: Store, text: Str) {
  root.write_atomic(log_path(s.id)?, text, mode: 0o600, replace: "regular_or_absent")
}

proc roll_write(root: FsRoot, s: Store, state: Snapshot, header: Str, line: Str) {
  let path = log_path(s.id)?
  fail "session log exceeds limit" unless root.exists(path)
  let directory = segments_path(s.id)?
  let sealed = segment_path(s.id, state.segment)?
  root.mkdir(directory, mode: 0o700, parents: true)
  fail "session segment already exists" if root.exists(sealed)
  root.rename(from: path, to: sealed)
  root.fsync(directory)
  root.write_atomic(path, header + "\n" + line + "\n", mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

proc append_state(s: Store, kind: Entry, messages: List[Any], usage: List[Any] = []) {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  let settled = state.phase == Ready
  let _ = transition(state.phase, kind)?
  let line = entry_line(state, kind, state.seq + 1, messages, usage)?
  let record = line.byte_len() + 1
  let reserve = if kind is Submission and settled { record } else { 0 }
  if state.raw.byte_len() + record + reserve <= MAX_LOG {
    return write_active(root, s, state.raw + line + "\n")
  }
  fail "session log exceeds limit" unless settled
  let header = identity_line(s, state.seq + 1, time.now())?
  let fresh = entry_line(state, kind, state.seq + 2, messages, usage)?
  let fresh_record = fresh.byte_len() + 1
  let fresh_reserve = if kind is Submission { fresh_record } else { 0 }
  fail "session log exceeds limit" if header.byte_len() + 1 + fresh_record + fresh_reserve > MAX_LOG
  roll_write(root, s, state, header, fresh)
}

## Project the active segment byte length after a submission record with these messages.
## Fails when the session is not settled, so a caller can decide to compact first.
export proc project_submit(s: Store, messages: List[Any]) -> Result[Int, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "cannot project a pending session" unless state.phase == Ready
  let line = submission_line(state, state.seq + 1, messages)?
  Ok(state.raw.byte_len() + line.byte_len() + 1)
}

## Project the bytes a fresh active segment needs for one settled turn with these submission
## messages: the continuation header, the turn_pending record and room for a turn_committed
## record at least as large as the submission. A turn fails closed with `session log exceeds
## limit` only when this exceeds MAX_LOG, because a full active segment rolls first.
export proc project_turn(s: Store, messages: List[Any]) -> Result[Int, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "cannot project a pending session" unless state.phase == Ready
  let header = identity_line(s, state.seq + 1, time.now())?
  let line = submission_line(state, state.seq + 2, messages)?
  Ok(header.byte_len() + 1 + (line.byte_len() + 1) * 2)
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
      write_active(root, store, text)
    }
    return Ok(store)
  }
  fail "session already exists" if root.exists(path)
  fail "session already exists" unless read_sealed(root, id)?.is_empty()
  let directory = fp"sessions/v2/{id}".require(RelPath)?
  root.mkdir(p"sessions/v2", mode: 0o700, parents: true)
  root.mkdir(directory, mode: 0o700, parents: true)
  let line = identity_line(store, 1, time.now())?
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
  if let extra = title_record(s.home, s.id) {
    inputs += as_int(extra.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(extra.get("output_tokens") ?? null) ?? 0
  }
  Ok(Committed(history: state.history, inputs:, outputs:, bytes: state.total_bytes))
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

proc first_header(root: FsRoot, id: Str) -> Result[Map[Any], Error] {
  let opening = segment_path(id, 1)?
  let rel = if root.exists(opening) { opening } else { log_path(id)? }
  let text = read_segment(root, rel)?
  fail "torn session log" unless text.ends_with("\n")
  decode_record(text.split(separator: "\n")[0])?
}

# The stored title sidecar of one session (`title.json`), or null when it has none.
proc title_record(home: Path, id: Str) -> Map[Any]? {
  guard rx"^[0-9a-f]{32}$".matches(id) else { return null }
  let root = fs.open_root(home) ?? { |_| return null }
  let rel = fp"sessions/v2/{id}/title.json".require(RelPath) ?? { |_| return null }
  let snapshot = root.read_regular(rel, max_bytes: 4096) ?? { |_| return null }
  let text = snapshot.data.utf8() ?? { |_| return null }
  let decoded = json.decode(text) ?? { |_| return null }
  as_fields(decoded)
}

## One session's displayed token totals: its turns and title request, leaving the
## tokens of compaction requests out, as FX's statusline reports them.
export type Totals = {inputs: Int, outputs: Int}

## Sum one session's turn and title usage, leaving compaction requests out.
export proc totals(s: Store) -> Result[Totals, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  var inputs = 0
  var outputs = 0
  for row in state.usage {
    let fields = as_fields(row) ?? {}
    continue when (as_text(fields.get("purpose") ?? null) ?? "") == "compaction"
    inputs += as_int(fields.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(fields.get("output_tokens") ?? null) ?? 0
  }
  if let extra = title_record(s.home, s.id) {
    inputs += as_int(extra.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(extra.get("output_tokens") ?? null) ?? 0
  }
  Ok(Totals(inputs:, outputs:))
}

## The stored title of one session, or null when none was recorded.
export proc title_of(home: Path, id: Str) -> Str? {
  if let record = title_record(home, id) {
    return as_text(record.get("title") ?? null)
  }
  null
}

## The turns of one settled session as restored screens show them, in order.
export proc turns_of(home: Path, id: Str) -> Result[List[TurnRecord], Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let record = first_header(root, id)?
  let workspace = as_text(record.get("workspace") ?? null) ?? ""
  let provider = as_text(record.get("provider") ?? null) ?? ""
  let model = as_text(record.get("model") ?? null) ?? ""
  let s = Store(home:, id:, workspace:, provider:, model:)
  let state = read_state(root, s)?
  fail "pending session state" unless state.phase == Ready
  let records: List[TurnRecord] = collect {
    for row in state.turns {
      let fields = as_fields(row) ?? {}
      yield TurnRecord(messages: as_list(fields.get("messages") ?? null) ?? [], outputs: as_int(fields.get("outputs") ?? null) ?? 0, status: as_text(fields.get("status") ?? null) ?? "completed")
    }
  }
  Ok(records)
}

## Read one session log without modifying it and classify its committed content.
export proc inspect(home: Path, id: Str) -> Result[Summary, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let record = first_header(root, id)?
  guard let workspace = as_text(record.get("workspace") ?? null) else { fail "missing workspace" }
  guard let provider = as_text(record.get("provider") ?? null) else { fail "missing provider" }
  guard let model = as_text(record.get("model") ?? null) else { fail "missing model" }
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  let s = Store(home:, id:, workspace:, provider:, model:)
  let state = read_state(root, s)?
  let life = if state.phase != Ready { Awaiting } else if state.commits == 0 { Empty } else { Settled }
  let title = title_of(home, id) ?? ""
  Ok(Summary(id:, workspace:, provider:, model:, created: state.created, updated: state.updated, turns: state.commits, messages: state.history.len(), prompt: first_prompt(state.history), life:, title:))
}

## Journal texts of one session from oldest to newest: sealed segments followed by the active
## segment. Empty when the session has no journal. A missing active segment is tolerated when
## sealed segments exist (the roll window heals on the next write); a gap, an unexpected
## entry, an oversized or torn segment fails closed.
export proc journal_texts(home: Path, id: Str) -> Result[List[Str], Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  return Ok([]) unless home.exists() ?? { |_| false }
  let root = fs.open_root(home)?
  let sealed = read_sealed(root, id)?
  let path = log_path(id)?
  var texts = sealed
  if root.exists(path) {
    let active = read_segment(root, path)?
    texts += [active]
  }
  for text in texts {
    fail "torn session log" unless text.ends_with("\n")
  }
  Ok(texts)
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

proc compact_line(state: Snapshot, record: CompactionRecord, seq: Int) -> Result[Str, Error] {
  let row: Map[Any] = {
    v: 1,
    seq: seq,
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
  json.encode(row, field_order: order)
}

## Append a durable compaction record between committed turns. The effective history
## becomes the summary context plus the messages after the summarized prefix; the
## original committed records stay in the journal for audit.
export proc compact(s: Store, record: CompactionRecord) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "cannot compact a pending session" unless state.phase == Ready
  fail "nothing to compact" when state.history.is_empty()
  fail "invalid compaction count" unless record.summarized >= 1 and record.summarized <= state.history.len()
  fail "empty compaction summary" when record.summary.trim().is_empty()
  let line = compact_line(state, record, state.seq + 1)?
  if state.raw.byte_len() + line.byte_len() + 1 <= MAX_LOG {
    return write_active(root, s, state.raw + line + "\n")
  }
  let header = identity_line(s, state.seq + 1, time.now())?
  let fresh = compact_line(state, record, state.seq + 2)?
  fail "session log exceeds limit" if header.byte_len() + 1 + fresh.byte_len() + 1 > MAX_LOG
  roll_write(root, s, state, header, fresh)
}

## Abort an uncommitted turn for one session id from its own journal header.
export proc abort_id(home: Path, id: Str) -> Result[Unit, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let record = first_header(root, id)?
  let workspace = as_text(record.get("workspace") ?? null) ?? ""
  let provider = as_text(record.get("provider") ?? null) ?? ""
  let model = as_text(record.get("model") ?? null) ?? ""
  let store = Store(home:, id:, workspace:, provider:, model:)
  abort(store)
}

## Close a pending turn as interrupted with its outcome, keeping the effective history unchanged.
export proc interrupt(s: Store, messages: List[Any], reason: Str) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "interruption without pending turn" if state.phase == Ready
  let record: Map[Any] = {
    v: 1,
    seq: state.seq + 1,
    ts: time.now(),
    kind: "turn_interrupted",
    turn: state.turn + 1,
    messages: messages,
    reason: reason,
  }
  let line = json.encode(record, field_order: ["v", "seq", "ts", "kind", "turn", "messages", "reason"])?
  let text = state.raw + line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  write_active(root, s, text)
}

## Drop an uncommitted turn so a cancelled or refused request can resume from the last commit.
export proc abort(s: Store) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let path = log_path(s.id)?
  let snapshot = read_state(root, s)?
  return Ok(()) when snapshot.phase == Ready
  root.write_atomic(path, snapshot.committed, mode: 0o600, replace: "regular_or_absent")
}
