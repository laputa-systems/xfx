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

## One opened session: the store identity and its parsed journal state. Operations on a
## cursor rewrite the journal and advance the state they carry instead of replaying the
## segments for every step of a turn; the caller holds the session writer lock.
export type Cursor = {store: Store, state: Snapshot}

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

## Where a fork is pinned: the source session it was forked from and the source journal seq of
## the fork point (FX's `forked_from` in a forked session's `session_created` line). A fork of
## a fork names the fork; a forked child names the source child.
export type ForkOrigin = {id: Str, seq: Int}

## Where a fork ends: the source line it is pinned to, and that line's timestamp, the cut a
## forked session copies its children at.
export type Forked = {origin: ForkOrigin, cut_ts: Int}

proc identity_line(s: Store, seq: Int, stamp: Int, forked_from: ForkOrigin? = null) -> Result[Str, Error] {
  var record: Map[Any] = {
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
  var order = ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"]
  if let origin = forked_from {
    record["forked_from"] = {id: origin.id, seq: origin.seq}
    order += ["forked_from"]
  }
  json.encode(record, field_order: order)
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

# Whether a record settles the committed prefix of the active segment.
pure settles(kind: Str) -> Bool {
  kind == "turn_committed" or kind == "turn_compacted"
}

# Fold one decoded non-header record into a snapshot; the caller owns raw, committed and
# total_bytes (replay tracks them per chunk, live writes set them from what they wrote).
proc apply_record(previous: Snapshot, record: Map[Any], seq: Int) -> Result[Snapshot, Error] {
  let stamp = as_int(record.get("ts") ?? null) ?? -1
  fail "invalid session timestamp" when stamp < 0
  let kind = as_text(record.get("kind") ?? null) ?? ""
  let entry = match kind {
    "turn_pending" => Submission
    "effect_pending" => Action
    "turn_interrupted" => Interrupted
    "turn_compacted" => Compaction
    "turn_committed" => Commit
    else => { fail "unknown session record" }
  }
  var state = previous
  state.seq = seq
  # A fork's first line is stamped now and its copied lines keep their source times, so the
  # newest stamp is its update time (FX's `updated_ms`).
  if stamp > state.updated { state.updated = stamp }
  if entry is Compaction {
    state.phase = transition(state.phase, entry)?
    let summary = if let found = as_text(record.get("summary") ?? null) { found } else { fail "missing compaction summary" }
    fail "empty compaction summary" when summary.trim().is_empty()
    let summarized = as_int(record.get("summarized") ?? null) ?? -1
    fail "invalid compaction count" unless summarized >= 1 and summarized <= state.history.len()
    if let through = as_int(record.get("through_seq") ?? null) {
      fail "invalid compaction sequence" unless through >= 1 and through <= seq - 1
    }
    state.history = [@[summary_message(summary)], @state.history[summarized..state.history.len()]]
    let rows = as_list(record.get("usage") ?? null) ?? []
    state.usage = [@state.usage, @rows]
    return Ok(state)
  }
  let expected_turn = state.turn + 1
  let record_turn = as_int(record.get("turn") ?? null) ?? 0
  fail "mismatched session turn" unless record_turn == expected_turn
  let messages = if let found = as_list(record.get("messages") ?? null) { found } else { fail "missing session messages" }
  state.phase = transition(state.phase, entry)?
  if entry is Submission or entry is Action {
    state.pending_messages = messages
  }
  if state.phase == Ready {
    state.turn = state.turn + 1
    if entry is Commit {
      state.commits = state.commits + 1
      let rows = as_list(record.get("usage") ?? null) ?? []
      var outputs = 0
      for row in rows {
        if let Ok(fields) = row.require(Map[Any]) {
          outputs += as_int(fields.get("output_tokens") ?? null) ?? 0
        }
      }
      let base = if state.history.len() < messages.len() { state.history.len() } else { messages.len() }
      state.turns = [@state.turns, {messages: messages[base..messages.len()], outputs: outputs, status: "completed"}]
      state.history = messages
      state.usage = [@state.usage, @rows]
    } else if entry is Interrupted {
      let reason = as_text(record.get("reason") ?? null) ?? ""
      let outcome_status = if reason == "cancelled" { "cancelled" } else { "failed" }
      let held = state.pending_messages
      let base = if state.history.len() < held.len() { state.history.len() } else { held.len() }
      state.turns = [@state.turns, {messages: held[base..held.len()], outputs: 0, status: outcome_status}]
    }
  }
  Ok(state)
}

proc parse_state(s: Store, sealed: List[Str], active: Str?) -> Result[Snapshot, Error] {
  var chunks: List[Str] = [@sealed]
  if let text = active { chunks += [text] }
  let chunk_count = chunks.len()
  var state = Snapshot(raw: "", committed: "", seq: 0, turn: 0, commits: 0, phase: Ready, history: [], pending_messages: [], usage: [], created: -1, updated: 0, segment: sealed.len() + 1, total_bytes: 0, turns: [])
  for chunk_index in range(chunk_count) {
    let text = chunks[chunk_index]
    state.total_bytes = state.total_bytes + text.byte_len()
    fail "torn session log" unless text.ends_with("\n")
    let parts = text.split(separator: "\n")
    let last_chunk = active != null and chunk_index == chunk_count - 1
    var committed_bytes = 0
    var offset = 0
    for index in range(parts.len()) {
      let line = parts[index]
      continue when index == parts.len() - 1 and line.is_empty()
      let record = decode_record(line)?
      let number = as_int(record.get("seq") ?? null) ?? -1
      fail "invalid session sequence" unless number == state.seq + 1
      if index == 0 {
        let stamp = as_int(record.get("ts") ?? null) ?? -1
        fail "invalid session timestamp" when stamp < 0
        let kind = as_text(record.get("kind") ?? null) ?? ""
        fail "expected session_created record" unless kind == "session_created"
        fail "mismatched session id" unless (as_text(record.get("id") ?? null) ?? "") == s.id
        fail "mismatched session workspace" unless (as_text(record.get("workspace") ?? null) ?? "") == s.workspace
        fail "mismatched session role" unless (as_text(record.get("role") ?? null) ?? "") == "root"
        fail "mismatched session provider" unless (as_text(record.get("provider") ?? null) ?? "") == s.provider
        fail "mismatched session model" unless (as_text(record.get("model") ?? null) ?? "") == s.model
        state.seq = state.seq + 1
        if state.created < 0 { state.created = stamp }
        if stamp > state.updated { state.updated = stamp }
      } else {
        let next_seq = state.seq + 1
        state = apply_record(state, record, next_seq)?
      }
      offset += line.byte_len() + 1
      if last_chunk and (index == 0 or settles(as_text(record.get("kind") ?? null) ?? "")) {
        committed_bytes = offset
      }
    }
    if last_chunk {
      state.raw = text
      state.committed = text.byte_slice(0, committed_bytes)
    } else {
      fail "pending session segment" unless state.phase == Ready
    }
  }
  if active == null {
    let line = identity_line(s, state.seq + 1, state.updated)?
    let text = line + "\n"
    state.seq = state.seq + 1
    state.raw = text
    state.committed = text
  }
  fail "empty session log" if state.seq == 0
  Ok(state)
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

# Append one entry record to the active segment (rolling first when it would exceed MAX_LOG)
# and fold the record into the snapshot the cursor carries.
proc append_cursor(s: Store, root: FsRoot, state: Snapshot, kind: Entry, messages: List[Any], usage: List[Any]) -> Result[Snapshot, Error] {
  let settled = state.phase == Ready
  let _ = transition(state.phase, kind)?
  var line = entry_line(state, kind, state.seq + 1, messages, usage)?
  var seq = state.seq + 1
  var text = ""
  var rolled = false
  var committed_text = state.committed
  let record = line.byte_len() + 1
  let reserve = if kind is Submission and settled { record } else { 0 }
  if state.raw.byte_len() + record + reserve <= MAX_LOG {
    text = state.raw + line + "\n"
    write_active(root, s, text)
  } else {
    fail "session log exceeds limit" unless settled
    let header = identity_line(s, state.seq + 1, time.now())?
    seq = state.seq + 2
    line = entry_line(state, kind, seq, messages, usage)?
    let fresh_record = line.byte_len() + 1
    let fresh_reserve = if kind is Submission { fresh_record } else { 0 }
    fail "session log exceeds limit" if header.byte_len() + 1 + fresh_record + fresh_reserve > MAX_LOG
    roll_write(root, s, state, header, line)
    text = header + "\n" + line + "\n"
    rolled = true
    committed_text = header + "\n"
  }
  var staged = state
  staged.raw = text
  if rolled {
    staged.total_bytes = state.total_bytes + text.byte_len()
    staged.segment = state.segment + 1
  } else {
    staged.total_bytes = state.total_bytes + text.byte_len() - state.raw.byte_len()
  }
  let record_map = decode_record(line)?
  var next = apply_record(staged, record_map, seq)?
  if kind is Commit {
    next.committed = text
  } else if rolled {
    next.committed = committed_text
  }
  Ok(next)
}

proc append_state(s: Store, kind: Entry, messages: List[Any], usage: List[Any] = []) {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  let next = append_cursor(s, root, state, kind, messages, usage)?
  let _ = next
  Ok(())
}

## Project the active segment byte length after a submission record with these messages.
## Fails when the session is not settled, so a caller can decide to compact first.
export proc project_submit(s: Store, messages: List[Any]) -> Result[Int, Error] {
  let c = cursor_of(s)?
  cursor_project_submit(c, messages)
}

## Project the active segment byte length after a submission record from a cursor's state.
export proc cursor_project_submit(c: Cursor, messages: List[Any]) -> Result[Int, Error] {
  let state = c.state
  fail "cannot project a pending session" unless state.phase == Ready
  let line = submission_line(state, state.seq + 1, messages)?
  Ok(state.raw.byte_len() + line.byte_len() + 1)
}

## Project the bytes a fresh active segment needs for one settled turn with these submission
## messages: the continuation header, the turn_pending record and room for a turn_committed
## record at least as large as the submission. A turn fails closed with `session log exceeds
## limit` only when this exceeds MAX_LOG, because a full active segment rolls first.
export proc project_turn(s: Store, messages: List[Any]) -> Result[Int, Error] {
  let c = cursor_of(s)?
  cursor_project_turn(c, messages)
}

## Project the fresh-segment bytes for one settled turn from a cursor's state.
export proc cursor_project_turn(c: Cursor, messages: List[Any]) -> Result[Int, Error] {
  let state = c.state
  fail "cannot project a pending session" unless state.phase == Ready
  let header = identity_line(c.store, state.seq + 1, time.now())?
  let line = submission_line(state, state.seq + 2, messages)?
  Ok(header.byte_len() + 1 + (line.byte_len() + 1) * 2)
}

## Open a new session log or resume a committed root session bound to its identity.
export proc begin(home: Path, workspace: Str, id: Str, provider: Str, model: Str, resume: Bool, recover = false) -> Result[Store, Error] {
  let opened = begin_cursor(home, workspace, id, provider, model, resume, recover)?
  Ok(opened.store)
}

## Open a new session log or resume one, returning a cursor carrying the parsed journal.
export proc begin_cursor(home: Path, workspace: Str, id: Str, provider: Str, model: Str, resume: Bool, recover = false) -> Result[Cursor, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  let root = fs.open_root(home)?
  let path = log_path(id)?
  let store = Store(home:, id:, workspace:, provider:, model:)
  if resume {
    var state = read_state(root, store)?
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
      state = read_state(root, store)?
    }
    return Ok(Cursor(store: store, state: state))
  }
  fail "session already exists" if root.exists(path)
  fail "session already exists" unless read_sealed(root, id)?.is_empty()
  let directory = fp"sessions/v2/{id}".require(RelPath)?
  root.mkdir(p"sessions/v2", mode: 0o700, parents: true)
  root.mkdir(directory, mode: 0o700, parents: true)
  let stamp = time.now()
  let line = identity_line(store, 1, stamp)?
  let text = line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  let state = Snapshot(raw: text, committed: text, seq: 1, turn: 0, commits: 0, phase: Ready, history: [], pending_messages: [], usage: [], created: stamp, updated: stamp, segment: 1, total_bytes: text.byte_len(), turns: [])
  Ok(Cursor(store: store, state: state))
}

## Read a store's journal once and return a cursor carrying the parsed state.
export proc cursor_of(s: Store) -> Result[Cursor, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  Ok(Cursor(store: s, state: state))
}

## The cursor for a store, or the one the caller already holds.
export proc cursor_for(s: Store, held: Cursor?) -> Result[Cursor, Error] {
  if let open = held { return Ok(open) }
  cursor_of(s)
}

## The committed conversation history carried by a cursor, without reading the journal again.
export proc cursor_history(c: Cursor) -> List[Any] {
  c.state.history
}

# Sum the prompt/output usage rows of a snapshot, optionally skipping compaction rows.
type Sum = {inputs: Int, outputs: Int}

proc sum_usage(state: Snapshot, skip_compaction: Bool) -> Sum {
  var inputs = 0
  var outputs = 0
  for row in state.usage {
    let fields = as_fields(row) ?? {}
    if skip_compaction and (as_text(fields.get("purpose") ?? null) ?? "") == "compaction" { continue }
    inputs += as_int(fields.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(fields.get("output_tokens") ?? null) ?? 0
  }
  Sum(inputs: inputs, outputs: outputs)
}

## The committed history and summed prompt/output token totals carried by a cursor.
export proc cursor_committed(c: Cursor) -> Result[Committed, Error] {
  fail "pending session state" unless c.state.phase == Ready
  let summed = sum_usage(c.state, false)
  var inputs = summed.inputs
  var outputs = summed.outputs
  if let extra = title_record(c.store.home, c.store.id) {
    inputs += as_int(extra.get("prompt_tokens") ?? null) ?? 0
    outputs += as_int(extra.get("output_tokens") ?? null) ?? 0
  }
  Ok(Committed(history: c.state.history, inputs:, outputs:, bytes: c.state.total_bytes))
}

## Read a settled session's committed history and summed prompt/output token totals.
export proc committed(s: Store) -> Result[Committed, Error] {
  let c = cursor_of(s)?
  cursor_committed(c)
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
  let c = cursor_of(s)?
  cursor_totals(c)
}

## Sum one session's turn and title usage carried by a cursor, leaving compaction requests out.
export proc cursor_totals(c: Cursor) -> Result[Totals, Error] {
  let summed = sum_usage(c.state, true)
  var inputs = summed.inputs
  var outputs = summed.outputs
  if let extra = title_record(c.store.home, c.store.id) {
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
  let c = cursor_of(s)?
  let next = cursor_pending(c, messages)?
  let _ = next
  Ok(())
}

## Journal a submission from a cursor, advancing the state it carries.
export proc cursor_pending(c: Cursor, messages: List[Any]) -> Result[Cursor, Error] {
  let root = fs.open_root(c.store.home)?
  var state = c.state
  if state.phase == Pending {
    state = append_cursor(c.store, root, state, Action, messages, [])?
  }
  state = append_cursor(c.store, root, state, Submission, messages, [])?
  Ok(Cursor(store: c.store, state: state))
}

## Journal the conversation before a read-only tool effect.
export proc effect(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  append_state(s, Action, messages)
}

## Journal a read-only tool effect from a cursor, advancing the state it carries.
export proc cursor_effect(c: Cursor, messages: List[Any]) -> Result[Cursor, Error] {
  let root = fs.open_root(c.store.home)?
  let state = append_cursor(c.store, root, c.state, Action, messages, [])?
  Ok(Cursor(store: c.store, state: state))
}

## Commit the conversation as a durable turn and clear pending state.
export proc finish(s: Store, messages: List[Any], usage: List[Any] = []) -> Result[Unit, Error] {
  append_state(s, Commit, messages, usage)
}

## Commit a turn from a cursor, advancing the state it carries.
export proc cursor_finish(c: Cursor, messages: List[Any], usage: List[Any] = []) -> Result[Cursor, Error] {
  let root = fs.open_root(c.store.home)?
  let state = append_cursor(c.store, root, c.state, Commit, messages, usage)?
  Ok(Cursor(store: c.store, state: state))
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

# Write one compaction record to the active segment (rolling first when it would exceed
# MAX_LOG) and fold it into the snapshot the cursor carries.
proc compact_cursor_state(s: Store, root: FsRoot, state: Snapshot, record: CompactionRecord) -> Result[Snapshot, Error] {
  fail "cannot compact a pending session" unless state.phase == Ready
  fail "nothing to compact" when state.history.is_empty()
  fail "invalid compaction count" unless record.summarized >= 1 and record.summarized <= state.history.len()
  fail "empty compaction summary" when record.summary.trim().is_empty()
  var line = compact_line(state, record, state.seq + 1)?
  var seq = state.seq + 1
  var text = ""
  var rolled = false
  if state.raw.byte_len() + line.byte_len() + 1 <= MAX_LOG {
    text = state.raw + line + "\n"
    write_active(root, s, text)
  } else {
    let header = identity_line(s, state.seq + 1, time.now())?
    seq = state.seq + 2
    line = compact_line(state, record, seq)?
    fail "session log exceeds limit" if header.byte_len() + 1 + line.byte_len() + 1 > MAX_LOG
    roll_write(root, s, state, header, line)
    text = header + "\n" + line + "\n"
    rolled = true
  }
  var staged = state
  staged.raw = text
  if rolled {
    staged.total_bytes = state.total_bytes + text.byte_len()
    staged.segment = state.segment + 1
  } else {
    staged.total_bytes = state.total_bytes + text.byte_len() - state.raw.byte_len()
  }
  let record_map = decode_record(line)?
  var next = apply_record(staged, record_map, seq)?
  next.committed = text
  Ok(next)
}

## Append a durable compaction record between committed turns. The effective history
## becomes the summary context plus the messages after the summarized prefix; the
## original committed records stay in the journal for audit.
export proc compact(s: Store, record: CompactionRecord) -> Result[Unit, Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  let next = compact_cursor_state(s, root, state, record)?
  let _ = next
  Ok(())
}

## Append a durable compaction record from a cursor, advancing the state it carries.
export proc cursor_compact(c: Cursor, record: CompactionRecord) -> Result[Cursor, Error] {
  let root = fs.open_root(c.store.home)?
  let state = compact_cursor_state(c.store, root, c.state, record)?
  Ok(Cursor(store: c.store, state: state))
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

## Drop an uncommitted turn using the state the cursor carries.
export proc cursor_abort(c: Cursor) -> Result[Unit, Error] {
  return Ok(()) when c.state.phase == Ready
  let root = fs.open_root(c.store.home)?
  root.write_atomic(log_path(c.store.id)?, c.state.committed, mode: 0o600, replace: "regular_or_absent")
}

# Every record of a session's journal in order: its sealed segments then its active segment.
proc journal_records(root: FsRoot, id: Str) -> Result[List[Map[Any]], Error] {
  var out: List[Map[Any]] = []
  for text in read_sealed(root, id)? {
    for line in text.split("\n") {
      continue when line.is_empty()
      out += [decode_record(line)?]
    }
  }
  let path = log_path(id)?
  if root.exists(path) ?? { |_| false } {
    for line in read_segment(root, path)?.split("\n") {
      continue when line.is_empty()
      out += [decode_record(line)?]
    }
  }
  Ok(out)
}

## The title a fork is stored under: the source's title marked ` (fork)`, once (FX's
## `forkTitle`).
export pure fork_title(title: Str) -> Str {
  let mark = " (fork)"
  return title when title.ends_with(mark)
  title + mark
}

## Every prompt that opened a turn of one stored session, oldest first, for the `/fork`
## menu: each turn's user message, with a compaction summary and child turns skipped.
export proc fork_prompts(home: Path, id: Str) -> Result[List[Str], Error] {
  let turns = turns_of(home, id)?
  var out: List[Str] = []
  for turn in turns {
    var prompt = ""
    var found = false
    for value in turn.messages {
      continue when found
      if let Ok(fields) = value.require(Map[Any]) {
        if (as_text(fields.get("role") ?? null) ?? "") == "user" {
          let text = as_text(fields.get("content") ?? null) ?? ""
          continue when text.starts_with(SUMMARY_PREFIX)
          if !text.trim().is_empty() {
            prompt = text
            found = true
          }
        }
      }
    }
    out += [prompt]
  }
  Ok(out)
}

# Where a fork of `source` before turn `keep_turns` ends, with the records it copies:
# `keep_turns` turns of the committed journal (an interrupted turn counts), the prompt text
# kept whole. A pending turn at the source's end stays out of the fork, as does a compaction
# record after the fork point.
type ForkSelection = {point: Forked, picked: List[Map[Any]]}

proc fork_selection(root: FsRoot, source: Store, keep_turns: Int) -> Result[ForkSelection, Error] {
  let header = first_header(root, source.id)?
  let created = as_int(header.get("ts") ?? null) ?? time.now()
  let records = journal_records(root, source.id)?
  var cutoff = -1
  for index in range(records.len()) {
    let record = records[index]
    let kind = as_text(record.get("kind") ?? null) ?? ""
    let settled = kind == "turn_committed" or kind == "turn_interrupted"
    continue unless settled
    let number = as_int(record.get("turn") ?? null) ?? 0
    if number <= keep_turns { cutoff = index }
  }
  var picked: List[Map[Any]] = []
  var origin_seq = 1
  var cut_ts = created
  for index in range(records.len()) {
    continue when index > cutoff
    let record = records[index]
    let kind = as_text(record.get("kind") ?? null) ?? ""
    continue when kind == "session_created"
    picked += [record]
    origin_seq = as_int(record.get("seq") ?? null) ?? origin_seq
    cut_ts = as_int(record.get("ts") ?? null) ?? cut_ts
  }
  Ok(ForkSelection(point: Forked(origin: ForkOrigin(id: source.id, seq: origin_seq), cut_ts: cut_ts), picked: picked))
}

## Where a fork of `source` before turn `keep_turns` ends: its origin and the cut timestamp its
## children are copied at. Read-only, so `/fork` can ask about the source's subagents before
## committing the fork.
export proc fork_point(home: Path, source: Store, keep_turns: Int) -> Result[Forked, Error] {
  fail "invalid fork point" when keep_turns < 0
  let root = fs.open_root(home)?
  let found = fork_selection(root, source, keep_turns)?
  Ok(found.point)
}

## The fork origin recorded in a session's first journal line, or null for a session that is
## not a fork (FX's `forked_from`). Fails closed when the recorded origin is malformed.
export proc fork_origin(home: Path, id: Str) -> Result[ForkOrigin?, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  let root = fs.open_root(home)?
  let record = first_header(root, id)?
  if "forked_from" in record {
    let raw = record.get("forked_from") ?? null
    let fields = if let found = as_fields(raw) { found } else { fail "invalid fork origin" }
    let origin_id = as_text(fields.get("id") ?? null) ?? ""
    let seq = as_int(fields.get("seq") ?? null) ?? 0
    fail "invalid fork origin" if origin_id.is_empty() or seq < 1
    return Ok(ForkOrigin(id: origin_id, seq: seq))
  }
  Ok(null)
}

# The fresh journal a forked copy is written into: records renumbered from seq 1, split into
# sealed segments of at most MAX_LOG bytes like any session, and the source seq to new seq map
# compaction `through_seq` fields are remapped through.
type SegmentBuild = {seq: Int, mapped: Map[Int], segments: List[Str], current: Str, current_bytes: Int}

# Append one source record to the copy under the next seq and the source's field order: the
# copy's first line records `origin`, continuation headers carry none (only line 1 names the
# fork point, as FX's fold reads it). A compaction record's `through_seq` is remapped to the
# copied seq, and dropped when the summarized record came before the fork point.
proc copy_record(target: Store, created: Int, origin: ForkOrigin, build: SegmentBuild, record: Map[Any]) -> Result[SegmentBuild, Error] {
  let kind = as_text(record.get("kind") ?? null) ?? ""
  fail "unknown session record" unless kind in ["turn_pending", "effect_pending", "turn_interrupted", "turn_compacted", "turn_committed"]
  let old_seq = as_int(record.get("seq") ?? null) ?? -1
  let stamp = as_int(record.get("ts") ?? null) ?? time.now()
  var fields: Map[Any] = {v: 1, ts: stamp, kind: kind}
  var order = ["v", "seq", "ts", "kind"]
  if "turn" in record {
    fields["turn"] = as_int(record.get("turn") ?? null) ?? 0
    order += ["turn"]
  }
  if "messages" in record {
    fields["messages"] = as_list(record.get("messages") ?? null) ?? []
    order += ["messages"]
  }
  if "usage" in record {
    fields["usage"] = as_list(record.get("usage") ?? null) ?? []
    order += ["usage"]
  }
  if "reason" in record {
    fields["reason"] = as_text(record.get("reason") ?? null) ?? "interrupted"
    order += ["reason"]
  }
  if kind == "turn_compacted" {
    fields["summarized"] = as_int(record.get("summarized") ?? null) ?? 0
    fields["summary"] = as_text(record.get("summary") ?? null) ?? ""
    fields["model"] = as_text(record.get("model") ?? null) ?? target.model
    fields["provider"] = as_text(record.get("provider") ?? null) ?? target.provider
    order += ["summarized"]
    if let through = as_int(record.get("through_seq") ?? null) {
      let key = f"{through}"
      if key in build.mapped {
        fields["through_seq"] = build.mapped[key]
        order += ["through_seq"]
      }
    }
    order += ["summary", "model", "provider"]
  }
  var next = build
  if next.current.is_empty() {
    next.seq += 1
    next.current = identity_line(target, next.seq, created, origin)? + "\n"
    next.current_bytes = next.current.byte_len()
  }
  fields["seq"] = next.seq + 1
  var line = json.encode(fields, field_order: order)? + "\n"
  if next.current_bytes + line.byte_len() > MAX_LOG {
    next.segments += [next.current]
    next.seq += 1
    next.current = identity_line(target, next.seq, time.now())? + "\n"
    next.current_bytes = next.current.byte_len()
    fields["seq"] = next.seq + 1
    line = json.encode(fields, field_order: order)? + "\n"
  }
  fail "session log exceeds limit" if next.current_bytes + line.byte_len() > MAX_LOG
  next.seq += 1
  if old_seq >= 0 { next.mapped[f"{old_seq}"] = next.seq }
  next.current += line
  next.current_bytes += line.byte_len()
  Ok(next)
}

# Write `picked` source records into a fresh journal under `target`, starting with an identity
# line that records `origin`. A turn still open at the cut ends `turn_interrupted` with
# `reason: cancelled` when `interrupt_open` (a forked child's copy, FX's `openChildCopy`).
proc write_fork_journal(root: FsRoot, target: Store, created: Int, origin: ForkOrigin, picked: List[Map[Any]], cut_ts: Int, interrupt_open: Bool) -> Result[Unit, Error] {
  let directory = fp"sessions/v2/{target.id}".require(RelPath)?
  root.mkdir(p"sessions/v2", mode: 0o700, parents: true)
  root.mkdir(directory, mode: 0o700, parents: true)
  var mapped: Map[Int] = {}
  var build = SegmentBuild(seq: 0, mapped:, segments: [], current: "", current_bytes: 0)
  var pending_open = false
  var pending_turn = 0
  var pending_messages: List[Any] = []
  for record in picked {
    let kind = as_text(record.get("kind") ?? null) ?? ""
    build = copy_record(target, created, origin, build, record)?
    if kind == "turn_pending" {
      pending_open = true
      pending_turn = as_int(record.get("turn") ?? null) ?? 0
      pending_messages = as_list(record.get("messages") ?? null) ?? []
    } else if kind == "turn_committed" or kind == "turn_interrupted" or kind == "turn_compacted" {
      pending_open = false
    }
  }
  if interrupt_open and pending_open {
    let tail: Map[Any] = {v: 1, ts: cut_ts, kind: "turn_interrupted", turn: pending_turn, messages: pending_messages, reason: "cancelled"}
    build = copy_record(target, created, origin, build, tail)?
  }
  if build.current.is_empty() {
    build.seq += 1
    build.current = identity_line(target, build.seq, created, origin)? + "\n"
    build.current_bytes = build.current.byte_len()
  }
  if !build.segments.is_empty() {
    let seg = segments_path(target.id)?
    root.mkdir(seg, mode: 0o700, parents: true)
    for number in range(build.segments.len()) {
      root.write_atomic(segment_path(target.id, number + 1)?, build.segments[number], mode: 0o600, replace: "regular_or_absent")
    }
    root.fsync(seg)?
  }
  root.write_atomic(log_path(target.id)?, build.current, mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

## Copy a stored session into a new session id up to a fork point (FX's `/fork`,
## `session_adapter.fork`): `keep_turns` turns of its committed journal, the prompt text
## kept whole, with the source's usage, model and provider and a title marked ` (fork)`.
## The new journal holds the source's records under fresh sequence numbers, split into
## sealed segments of at most MAX_LOG bytes like any other session, and leaves the source
## untouched. The first line records the origin the fork is pinned to (source id and its
## journal seq at the fork point); the returned `cut_ts` is that line's timestamp, the cut
## its children are copied at.
export proc fork(home: Path, source: Store, keep_turns: Int, new_id: Str, title: Str, model: Str = "") -> Result[Forked, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(new_id)
  fail "invalid fork point" when keep_turns < 0
  fail "missing model" if model.is_empty()
  let root = fs.open_root(home)?
  let target = Store(home:, id: new_id, workspace: source.workspace, provider: source.provider, model:)
  let target_path = log_path(new_id)?
  let exists = root.exists(target_path) ?? { |_| false }
  fail "session already exists" if exists
  let found = fork_selection(root, source, keep_turns)?
  # The fork's own first line is stamped now, as FX's fork is: its newest time starts at the
  # fork while its copied lines keep the source's times (`parse_state` keeps the newest stamp).
  write_fork_journal(root, target, time.now(), found.point.origin, found.picked, found.point.cut_ts, false)?
  var prompt_in = 0
  var output_out = 0
  if let extra = title_record(home, source.id) {
    prompt_in = as_int(extra.get("prompt_tokens") ?? null) ?? 0
    output_out = as_int(extra.get("output_tokens") ?? null) ?? 0
  }
  let title_row: Map[Any] = {title: fork_title(title), prompt_tokens: prompt_in, output_tokens: output_out}
  let title_path = fp"sessions/v2/{new_id}/title.json".require(RelPath)?
  root.write_atomic(title_path, json.encode(title_row)?, mode: 0o600, replace: "regular_or_absent")
  Ok(found.point)
}

## Copy the journal of child session `source_id` into a new child session `new_id` up to
## `cut_ts` (FX's `openChildCopy`): the source child's records written at or before the fork
## point's line timestamp, renumbered and split like any session, with the copy's first line
## recording the source child and its line at the cut as `forked_from`. A turn still open at
## the cut ends `cancelled`, as FX ends an open child turn interrupted. Null when the source
## child has no session journal to copy.
export proc fork_child_journal(home: Path, source_id: Str, new_id: Str, cut_ts: Int) -> Result[ForkOrigin?, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(source_id)
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(new_id)
  let root = fs.open_root(home)?
  return Ok(null) if journal_texts(home, source_id)?.is_empty()
  let header = first_header(root, source_id)?
  let workspace = as_text(header.get("workspace") ?? null) ?? ""
  let provider = as_text(header.get("provider") ?? null) ?? ""
  let model = as_text(header.get("model") ?? null) ?? ""
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  var picked: List[Map[Any]] = []
  var origin_seq = 1
  for record in journal_records(root, source_id)? {
    let kind = as_text(record.get("kind") ?? null) ?? ""
    continue when kind == "session_created"
    let stamp = as_int(record.get("ts") ?? null) ?? 0
    continue when stamp > cut_ts
    picked += [record]
    origin_seq = as_int(record.get("seq") ?? null) ?? origin_seq
  }
  let origin = ForkOrigin(id: source_id, seq: origin_seq)
  let target = Store(home:, id: new_id, workspace:, provider:, model:)
  write_fork_journal(root, target, time.now(), origin, picked, cut_ts, true)?
  Ok(origin)
}
