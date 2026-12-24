##! Durable single-writer session storage under `sessions/v2/<id>/log.jsonl`.
##!
##! The log is newline-terminated JSONL with a 524288-byte bound. `session_created`
##! records `v:1, seq, ts, kind, id, workspace, role:"root", provider, model`.
##! Journal records carry `v:1, seq, ts, kind, turn, messages`; kinds are
##! `turn_pending`, `effect_pending`, and `turn_committed`. A torn tail, missing
##! final newline, oversized file, foreign version, unknown kind, mismatched
##! identity, or trailing pending/effect journal fails closed. Every update replaces
##! the log atomically with mode 0600.

const MAX_LOG = 524288

type Snapshot = {raw: Str, seq: Int, turn: Int, phase: Str, history: List[Any]}

## The identity and home of one durable session log.
export type Store = {home: Path, id: Str, workspace: Str, provider: Str, model: Str}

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

proc read_state(root: FsRoot, s: Store) -> Result[Snapshot, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(s.id)
  fail "missing workspace" if s.workspace.is_empty()
  fail "missing provider" if s.provider.is_empty()
  fail "missing model" if s.model.is_empty()
  let path = log_path(s.id)?
  let snapshot = root.read_regular(path, max_bytes: MAX_LOG) ?? { |error| fail f"cannot read session log: {error.message}" }
  let text = snapshot.data.utf8() ?? { |_| fail "session log is not UTF-8" }
  fail "torn session log" unless text.ends_with("\n")
  let parts = text.split(separator: "\n")
  var seq = 0
  var turn = 0
  var phase = "ready"
  var committed = []
  var first = true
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
      continue
    }
    fail "unexpected session_created record" if kind == "session_created"
    fail "unknown session record" unless kind in ["turn_pending", "effect_pending", "turn_committed"]
    let expected_turn = turn + 1
    let record_turn = as_int(record.get("turn") ?? null) ?? 0
    fail "mismatched session turn" unless record_turn == expected_turn
    let messages = if let found = as_list(record.get("messages") ?? null) { found } else { fail "missing session messages" }
    if kind == "turn_pending" {
      fail "invalid session transition" if phase == "pending"
      phase = "pending"
    } else if kind == "effect_pending" {
      fail "invalid session transition" unless phase in ["pending", "effect"]
      phase = "effect"
    } else {
      fail "commit without submission" unless phase == "pending"
      phase = "ready"
      turn += 1
      committed = messages
    }
  }
  fail "empty session log" if seq == 0
  Ok(Snapshot(raw: text, seq:, turn:, phase:, history: committed))
}

proc append_state(s: Store, kind: Str, messages: List[Any]) {
  let root = fs.open_root(s.home)?
  let path = log_path(s.id)?
  let state = read_state(root, s)?
  if kind == "turn_pending" {
    fail "duplicate pending submission" if state.phase == "pending"
  } else if kind == "effect_pending" {
    fail "effect before pending submission" unless state.phase in ["pending", "effect"]
  }
  if kind == "turn_committed" { fail "commit without submission" unless state.phase == "pending" }
  let record: Map[Any] = {
    v: 1,
    seq: state.seq + 1,
    ts: time.now(),
    kind: kind,
    turn: state.turn + 1,
    messages: messages,
  }
  let line = json.encode(record, field_order: ["v", "seq", "ts", "kind", "turn", "messages"]) ?? { |error| fail f"cannot encode session record: {error.message}" }
  let text = state.raw + line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

## Open a new session log or resume a committed root session bound to its identity.
export proc begin(home: Path, workspace: Str, id: Str, provider: Str, model: Str, resume: Bool) -> Result[Store, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{1,128}$".matches(id)
  fail "missing workspace" if workspace.is_empty()
  fail "missing provider" if provider.is_empty()
  fail "missing model" if model.is_empty()
  let root = fs.open_root(home)?
  let path = log_path(id)?
  let store = Store(home:, id:, workspace:, provider:, model:)
  if resume {
    let state = read_state(root, store)?
    fail "pending session state" unless state.phase == "ready"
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
  let line = json.encode(record, field_order: ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"]) ?? { |error| fail f"cannot encode session record: {error.message}" }
  let text = line + "\n"
  fail "session log exceeds limit" if bytes.from_text(text).len() > MAX_LOG
  root.write_atomic(path, text, mode: 0o600, replace: "regular_or_absent")
  Ok(store)
}

## Return the committed conversation history of a settled session.
export proc history(s: Store) -> Result[List[Any], Error] {
  let root = fs.open_root(s.home)?
  let state = read_state(root, s)?
  fail "pending session state" unless state.phase == "ready"
  Ok(state.history)
}

## Journal the conversation before a provider submission.
export proc pending(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  append_state(s, "turn_pending", messages)
}

## Journal the conversation before a read-only tool effect.
export proc effect(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  append_state(s, "effect_pending", messages)
}

## Commit the conversation as a durable turn and clear pending state.
export proc finish(s: Store, messages: List[Any]) -> Result[Unit, Error] {
  append_state(s, "turn_committed", messages)
}
