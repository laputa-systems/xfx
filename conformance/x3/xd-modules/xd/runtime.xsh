##! The durable runtime: one SQLite file, one owner, and a loop that asks for the next turn.
##!
##! The owner calls `next`, does what the turn says outside any transaction, and answers with `commit` or
##! `settle`. Each answer is one transaction. A process that dies between two calls loses only the answer
##! it had not committed, and the next owner is handed the same turn again, or a `Reconcile` turn when an
##! effect may have happened.
##!
##! `submit`, `signal`, `cancel`, `resolve`, `prune` and `backup` need no ownership. Another process calls them through
##! `xd.gate`, which also wakes the owner. Every operation takes the wall clock as `now`, in milliseconds.

use bytes
use fs
use hash
use json
use random
use sqlite
use time
use xd.model

## Marks a file as an xd store in `PRAGMA application_id`.
export const APPLICATION = 2019836004

## Live tasks above which `submit` refuses new roots.
export const CAPACITY = 100000

## How often a task is handed out again after an unclean stop without having committed. Then it faults.
export const RESTARTS = 5

## Reconciliations of one doubt before it waits for `resolve`.
export const PROBES = 5

## The schema, one list of statements for each version. Never edit a released entry.
export const SCHEMA = [
  [
    """CREATE TABLE store (
      only INTEGER PRIMARY KEY CHECK (only = 1), identity TEXT NOT NULL, generation INTEGER NOT NULL,
      clean INTEGER NOT NULL CHECK (clean IN (0, 1)), seq INTEGER NOT NULL, suspect INTEGER NOT NULL,
      live INTEGER NOT NULL CHECK (live >= 0)
    ) STRICT""",
    """CREATE TABLE task (
      id TEXT PRIMARY KEY, owner TEXT REFERENCES task (id), name TEXT NOT NULL, kind TEXT NOT NULL,
      version INTEGER NOT NULL CHECK (version > 0), input TEXT NOT NULL,
      phase TEXT NOT NULL CHECK (phase IN ('ready', 'joining', 'sleeping', 'performing', 'closing', 'done')),
      checkpoint TEXT, parked TEXT, wake TEXT, due INTEGER, turn INTEGER NOT NULL,
      cancelled INTEGER NOT NULL DEFAULT 0 CHECK (cancelled IN (0, 1)), cancel_reason TEXT,
      verdict TEXT CHECK (verdict IN ('completed', 'failed', 'cancelled', 'faulted')), value TEXT,
      live INTEGER NOT NULL DEFAULT 0 CHECK (live >= 0), effects INTEGER NOT NULL DEFAULT 0,
      restarts INTEGER NOT NULL DEFAULT 0, marked INTEGER NOT NULL DEFAULT 0,
      revision INTEGER NOT NULL DEFAULT 1, admitted_at INTEGER NOT NULL, ended_at INTEGER,
      CHECK ((phase = 'done') = (ended_at IS NOT NULL)),
      CHECK (phase <> 'done' OR (verdict IS NOT NULL AND live = 0)),
      CHECK (verdict IS NULL OR phase IN ('closing', 'done')),
      CHECK ((verdict IS NULL) = (value IS NULL)),
      CHECK (phase <> 'ready' OR wake IS NOT NULL),
      CHECK ((phase IN ('joining', 'sleeping')) = (parked IS NOT NULL)),
      CHECK (due IS NULL OR phase IN ('sleeping', 'performing'))
    ) STRICT, WITHOUT ROWID""",
    "CREATE INDEX task_ready ON task (turn, id) WHERE phase = 'ready'",
    "CREATE INDEX task_due ON task (phase, due) WHERE due IS NOT NULL",
    "CREATE UNIQUE INDEX task_child ON task (owner, name) WHERE owner IS NOT NULL",
    """CREATE TABLE signal (
      task TEXT NOT NULL REFERENCES task (id), key TEXT NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('retained', 'consumed', 'lapsed')), value TEXT,
      PRIMARY KEY (task, key), CHECK ((state = 'lapsed') = (value IS NULL))
    ) STRICT, WITHOUT ROWID""",
    """CREATE TABLE effect (
      task TEXT NOT NULL REFERENCES task (id), number INTEGER NOT NULL, operation TEXT NOT NULL,
      payload TEXT NOT NULL, policy TEXT NOT NULL CHECK (policy IN ('once', 'keyed', 'repeatable')),
      attempts INTEGER NOT NULL CHECK (attempts > 0), delay INTEGER NOT NULL,
      state TEXT NOT NULL CHECK (state IN ('pending', 'started', 'doubt', 'unknown', 'applied', 'rejected', 'dropped', 'uncertain')),
      attempt INTEGER NOT NULL DEFAULT 0, probes INTEGER NOT NULL DEFAULT 0,
      ticket INTEGER NOT NULL DEFAULT 0, cleanup INTEGER NOT NULL CHECK (cleanup IN (0, 1)), result TEXT, note TEXT,
      PRIMARY KEY (task, number), CHECK ((state = 'applied') = (result IS NOT NULL))
    ) STRICT, WITHOUT ROWID""",
    "CREATE INDEX effect_unknown ON effect (task, number) WHERE state = 'unknown'",
  ],
  [
    "ALTER TABLE store ADD COLUMN restored INTEGER NOT NULL DEFAULT 0 CHECK (restored IN (0, 1, 2))",
    "ALTER TABLE effect ADD COLUMN digest TEXT",
  ],
]

## Where an effect stands. `InDoubt` will be retried or reconciled, `Unknown` waits for `resolve`, and
## `Uncertain` is final: its cancelled task was told that nobody knows.
export enum EffectState: Str {
  Pending = "pending", Begun = "started", InDoubt = "doubt", Unknown = "unknown",
  Performed = "applied", Refused = "rejected", Abandoned = "dropped", Uncertain = "uncertain"
}

## A task kind this owner can run, from its oldest stored version that it still understands to its current one.
export type Kind = {name: Str, oldest: Int, current: Int}

## The single owner of a store. Close it with `close`; a dead owner's lock is released by the kernel.
export type Owner = {db: SqliteDb, lock: FsLock?, generation: Int, identity: Str}

## What a task's code sees. `checkpoint` is null until its first commit.
export type View = {
  id: Str, kind: Str, version: Int, input: Any, checkpoint: Any, wake: model.Wake, cancel_reason: Str?,
  live: Int, revision: Int,
}

## An effect to perform or to reconcile. `key` never changes across attempts and never repeats in or
## between stores; `fence` grows with each owner. `note` records what the last attempt or decision said, and
## `ticket` names this turn alone.
export type Effect = {
  task: Str, number: Int, key: Str, operation: Str, payload: Any, attempt: Int, probe: Int, fence: Int, ticket: Int,
  note: Str?,
}

## What the owner has to do now. `Idle` carries the next deadline, or null when only an outside call can
## make work.
export enum Turn { Advance(View), Cancel(View), Perform(Effect), Reconcile(Effect), Idle(Int?) }

## What a commit did. `Broke` means that the step was refused and the task faulted.
export enum Receipt { Committed(Int), Broke(Int, Str) }

## Answer to `submit`.
export enum Admission: Str { Admitted = "admitted", Duplicate = "duplicate", Conflict = "conflict", Full = "full" }

## Answer to `signal`. `Delivered` means durably accepted, not used.
export enum Delivery: Str {
  Delivered = "delivered", Repeated = "duplicate", Differs = "conflict", Shut = "closed", Missing = "not-found",
  Crowded = "full"
}

## Answer to `cancel`.
export enum Cancellation: Str { Marked = "marked", Already = "already", Over = "ended", Nowhere = "not-found" }

## A stored task, as `inspect` and `children` return it. JSON columns stay text.
export type Row = {
  id: Str, owner: Str?, name: Str, kind: Str, version: Int, input: Str, phase: model.Phase, checkpoint: Str?,
  parked: Str?, wake: Str?, due: Int?, turn: Int, cancelled: Int, cancel_reason: Str?, verdict: model.Verdict?,
  value: Str?, live: Int, effects: Int, restarts: Int, marked: Int, revision: Int, admitted_at: Int, ended_at: Int?,
}

## A stored effect. An open effect has a `ticket` from the start of a turn until its answer
## or the next owner. `digest` belongs to its key and is null in effects older than the second schema. `cleanup` marks one that a cancelled task asked for; the cancellation does not revoke it.
export type EffectRow = {
  task: Str, number: Int, operation: Str, payload: Str, policy: model.Policy, attempts: Int, delay: Int,
  state: EffectState, attempt: Int, probes: Int, ticket: Int, cleanup: Int, result: Str?, note: Str?,
  digest: Str?,
}

type Cell = Union[Int, Float, Str, Bytes, Bool]?
# `restored` is 1 in a backup that nobody has opened and 2 in a store that began as one.
type StoreRow = {identity: Str, generation: Int, clean: Int, seq: Int, suspect: Int, live: Int, restored: Int}
type SignalRow = {key: Str, state: model.SignalState, value: Str?}
type KeyRow = {key: Str, state: model.SignalState}
type ChildRow = {name: Str, phase: model.Phase, verdict: model.Verdict?}
type EffectName = {task: Str, number: Int}
type Candidate = {id: Str, turn: Int}

const LIVE_BELOW = "id > ?1 || '/' AND id < ?1 || '0' AND phase <> 'done'"

const RESTORED = "the store was restored and may have done this before"

const RUNNABLE = "JOIN temp.kind AS k ON k.name = task.kind AND task.version BETWEEN k.oldest AND k.current"

# --- Transactions -----------------------------------------------------------------------------------------

proc begin(db: SqliteDb, live = 0) -> Result[Int, Error] {
  db.begin(mode: .Immediate)
  Ok(db.query("UPDATE store SET seq = seq + 1, live = live + ? RETURNING seq", [live])?.rows[0][0].require()?)
}

proc begin_owned(owner: Owner) -> Result[Int, Error] {
  owner.db.begin(mode: .Immediate)
  let rows = owner.db.query("UPDATE store SET seq = seq + 1 WHERE generation = ? RETURNING seq", [owner.generation])?.rows
  if rows.is_empty() {
    owner.db.rollback()
    return Err(model.XdError.Fenced("another owner has taken this store"))
  }
  Ok(rows[0][0].require()?)
}

proc undo(db: SqliteDb) {
  if db.in_transaction() { db.rollback() }
}

proc change(db: SqliteDb, sql: Str, params: List[Cell]) -> Result[Int, Error] {
  Ok(db.execute(sql, params)?)
}

# A `Str?` or `Int?` is not accepted where a cell is expected, so optional values pass through these.
pure text_cell(value: Str?) -> Cell { if value == null { null } else { value } }

pure int_cell(value: Int?) -> Cell { if value == null { null } else { value } }

# --- Reading ----------------------------------------------------------------------------------------------

## The stored row of one task, or null.
export proc inspect(db: SqliteDb, id: Str) -> Result[Row?, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM task WHERE id = ?", [id])?.require(List[Row])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

## Up to `limit` tasks after `after` in identity order, live ones only unless `finished`.
export proc list(db: SqliteDb, after = "", limit = 100, finished = false) -> Result[List[Row], Error] {
  let ids = db.query("SELECT id FROM task WHERE id > ? AND (? OR phase <> 'done') ORDER BY id LIMIT ?", [after, finished, limit])?.rows
  let found: List[Row] = collect {
    for cells in ids {
      let row = inspect(db, cells[0].require()?)?
      yield row when row != null
    }
  }
  Ok(found)
}

## Every effect of a task, oldest first.
export proc effects(db: SqliteDb, task: Str) -> Result[List[EffectRow], Error] {
  effect_rows(db, "SELECT task, number FROM effect WHERE task = ? ORDER BY number", [task])
}

## Effects whose outcome only `resolve` can settle.
export proc unresolved(db: SqliteDb) -> Result[List[EffectRow], Error] {
  effect_rows(db, "SELECT task, number FROM effect WHERE state = 'unknown' ORDER BY task, number", [])
}

# SQLite results are limited to 16 MiB, so rows that hold values are read one at a time.
proc effect_rows(db: SqliteDb, names: Str, params: List[Cell]) -> Result[List[EffectRow], Error] {
  let found: List[EffectRow] = collect {
    for name in sqlite.rows(db, names, params)?.require(List[EffectName])? {
      let row = effect_row(db, name.task, name.number)?
      yield row when row != null
    }
  }
  Ok(found)
}

proc must(db: SqliteDb, id: Str) -> Result[Row, Error] {
  let row = inspect(db, id)?
  return Err(model.XdError.Corrupt(f"task {id} is missing")) when row == null
  Ok(row)
}

proc effect_row(db: SqliteDb, task: Str, number: Int) -> Result[EffectRow?, Error] {
  let rows = sqlite.rows(db, "SELECT * FROM effect WHERE task = ? AND number = ?", [task, number])?.require(List[EffectRow])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

proc children_of(db: SqliteDb, id: Str) -> Result[List[ChildRow], Error] {
  sqlite.rows(db, "SELECT name, phase, verdict FROM task WHERE owner = ? ORDER BY name", [id])?.require()
}

pure outcome_of(verdict: model.Verdict?, value: Str?) -> Result[model.Outcome, Error] {
  if verdict == null or value == null { return Err(model.XdError.Corrupt("a finished task has no outcome")) }
  Ok(model.Outcome(verdict:, value: json.decode(value)?))
}

pure finding_of(row: EffectRow) -> Result[model.Finding, Error] {
  match row.state {
    Performed => Ok(.Applied(json.decode(row.result ?? "null")?))
    Refused => Ok(.Rejected(row.note ?? ""))
    else => Ok(.Doubt(row.note ?? ""))
  }
}

proc wake_of(db: SqliteDb, row: Row) -> Result[model.Wake, Error] {
  let stored = json.decode(row.wake ?? "null")?.require(model.Reason)?
  match stored.cause {
    model.Began => Ok(model.Started)
    model.Progress => Ok(model.Advanced)
    model.Time => Ok(model.Elapsed)
    model.Deadline => Ok(model.Expired)
    model.EffectDropped => Ok(model.Dropped)
    model.CancelAsked => Ok(model.CancelRequested)
    model.Given => {
      let key = stored.names[0]
      let found = sqlite.rows(db, "SELECT key, state, value FROM signal WHERE task = ? AND key = ?", [row.id, key])?.require(List[SignalRow])?
      Ok(.Signalled(key, json.decode(found[0].value ?? "null")?))
    }
    model.Children => {
      let ended: List[model.Ended] = collect {
        for name in stored.names {
          let child = must(db, f"{row.id}/{name}")?
          if child.phase == .Done { yield model.Ended(name:, outcome: outcome_of(child.verdict, child.value)?) }
        }
      }
      Ok(.Joined(ended))
    }
    model.Effect => {
      let effect = effect_row(db, row.id, row.effects)?
      if effect == null { return Err(model.XdError.Corrupt(f"effect {row.id}#{row.effects} is missing")) }
      Ok(.Settled(finding_of(effect)?))
    }
  }
}

proc view_of(db: SqliteDb, row: Row) -> Result[View, Error] {
  Ok(View(
    id: row.id, kind: row.kind, version: row.version, input: json.decode(row.input)?,
    checkpoint: json.decode(row.checkpoint ?? "null")?, wake: wake_of(db, row)?, cancel_reason: row.cancel_reason,
    live: row.live, revision: row.revision,
  ))
}

# --- Opening ----------------------------------------------------------------------------------------------

## Open the database of a store with the durability settings every writer needs. The file is private to its user.
export proc connect(path: Path, create = false) -> Result[SqliteDb, Error] {
  if !path.exists() {
    guard create else { return Err(model.XdError.Invalid(f"{path} does not exist")) }
    path.write("", mode: 0o600)
    fs.fsync(path.parent())
  }
  let mode = fs.stat(path)?.mode
  if mode % 64 != 0 { return Err(model.XdError.Invalid(f"{path} is readable by others; use mode 0600")) }
  let db = sqlite.open(path, mode: .ReadWrite)?
  match prepare(db, create) {
    Ok(_) => Ok(db)
    Err(failure) => {
      let _ = db.close()
      Err(failure)
    }
  }
}

proc prepare(db: SqliteDb, create: Bool) {
  let application = db.query("PRAGMA application_id")?.rows[0][0].require(Int)?
  let version = db.query("PRAGMA user_version")?.rows[0][0].require(Int)?
  if application != APPLICATION {
    let tables = db.query("SELECT count(*) FROM sqlite_schema")?.rows[0][0].require(Int)?
    if !create or application != 0 or version != 0 or tables != 0 {
      return Err(model.XdError.Invalid("the file is not an xd store"))
    }
  }
  if version > SCHEMA.len() {
    return Err(model.XdError.Invalid(f"the store has version {version}; this code knows {SCHEMA.len()}"))
  }
  if version < SCHEMA.len() and !create {
    return Err(model.XdError.Invalid(f"the store has version {version}; its owner has to migrate it"))
  }
  if application == APPLICATION and create and version >= 1 and version < SCHEMA.len() {
    let clean = db.query("SELECT clean FROM store")?.rows[0][0].require(Int)?
    if clean == 0 {
      let damage = db.query("PRAGMA quick_check(1)")?.rows[0][0].require(Str)?
      checked(damage)
    }
  }
  let journal = db.query("PRAGMA journal_mode = WAL")?.rows[0][0].require(Str)?
  if journal != "wal" { return Err(model.XdError.Invalid(f"the filesystem cannot keep a write-ahead log, got {journal}")) }
  let _ = db.execute("PRAGMA synchronous = FULL")?
  let _ = db.execute("PRAGMA fullfsync = ON")?
  let _ = db.execute("PRAGMA checkpoint_fullfsync = ON")?
  if version < SCHEMA.len() {
    db.begin(mode: .Immediate)
    defer undo(db)
    sqlite.migrate(db, SCHEMA)
    if application != APPLICATION {
      let _ = db.execute(f"PRAGMA application_id = {APPLICATION}")?
      let _ = change(db, "INSERT INTO store VALUES (1, ?, 0, 1, 0, 0, 0, 0)", [random.secure_bytes(16)?.hex()])?
    }
    db.commit()
  }
  Ok(())
}

## Take a store, creating or migrating it if needed. Fails with `Held` while another process owns it.
export proc open(path: Path, kinds: List[Kind]) -> Result[Owner, Error] {
  check_kinds(kinds)
  let lock = fs.lock(fp"{path}.owner", nonblocking: true, mode: 0o600) ?? { |failure|
    return Err(model.XdError.Held(f"{path} has an owner")) when failure is WouldBlock
    return Err(failure)
  }
  match possess(path, kinds, lock) {
    Ok(owner) => Ok(owner)
    Err(failure) => {
      fs.unlock(lock)
      Err(failure)
    }
  }
}

proc possess(path: Path, kinds: List[Kind], lock: FsLock) -> Result[Owner, Error] {
  let db = connect(path, create: true)?
  match take(db, kinds) {
    Ok(store) => Ok(Owner(db:, lock:, generation: store.generation, identity: store.identity))
    Err(failure) => {
      let _ = db.close()
      Err(failure)
    }
  }
}

pure checked(damage: Str) -> Result[Unit, Error] {
  return Err(model.XdError.Corrupt(damage)) when damage != "ok"
  Ok(())
}

pure check_kinds(kinds: List[Kind]) -> Result[Unit, Error] {
  for kind in kinds {
    if !model.name_ok(kind.name) or kind.oldest < 1 or kind.current < kind.oldest {
      return Err(model.XdError.Invalid(f"kind {kind.name} is not valid"))
    }
  }
  Ok(())
}

proc take(db: SqliteDb, kinds: List[Kind]) -> Result[StoreRow, Error] {
  check_kinds(kinds)
  let _ = db.execute("CREATE TEMP TABLE kind (name TEXT PRIMARY KEY, oldest INTEGER NOT NULL, current INTEGER NOT NULL) STRICT")?
  for kind in kinds {
    let _ = change(db, "INSERT INTO kind VALUES (?, ?, ?)", [kind.name, kind.oldest, kind.current])?
  }
  db.begin(mode: .Immediate)
  defer undo(db)
  let before = sqlite.rows(db, "SELECT identity, generation, clean, seq, suspect, live, restored FROM store")?.require(List[StoreRow])?[0]
  if before.clean == 0 {
    let damage = db.query("PRAGMA quick_check(1)")?.rows[0][0].require(Str)?
    checked(damage)
  }
  if before.clean == 1 {
    let _ = change(db, "UPDATE task SET restarts = 0 WHERE phase <> 'done' AND restarts > 0", [])?
  }
  let after = sqlite.rows(db, """UPDATE store SET clean = 0, seq = seq + 1,
    generation = CASE restored WHEN 1 THEN max(generation + 1, ?) ELSE generation + 1 END,
    restored = CASE restored WHEN 0 THEN 0 ELSE 2 END,
    suspect = CASE clean WHEN 1 THEN 0 ELSE seq END
    RETURNING identity, generation, clean, seq, suspect, live, restored""", [time.now()])?.require(List[StoreRow])?[0]
  let _ = change(db, """UPDATE task SET due = 0 WHERE phase = 'performing' AND EXISTS (
    SELECT 1 FROM effect WHERE effect.task = task.id AND number = effects AND state IN ('started', 'doubt') AND ticket > 0)""", [])?
  let _ = change(db, """UPDATE effect SET state = 'doubt', ticket = 0,
    note = CASE state WHEN 'started' THEN 'the owner stopped during the attempt' ELSE note END
    WHERE state IN ('started', 'doubt') AND ticket > 0""", [])?
  if before.restored == 1 {
    let _ = change(db, "UPDATE effect SET state = 'doubt', note = ? WHERE state = 'pending'", [RESTORED])?
  }
  db.commit()
  Ok(after)
}

## Release a store. Effects still in flight are in doubt for the next owner.
export proc close(owner: Owner) -> Result[Unit, Error] {
  let _ = change(owner.db, "UPDATE store SET clean = 1 WHERE generation = ?", [owner.generation])?
  owner.db.close()
  let lock = owner.lock
  if lock != null { fs.unlock(lock) }
}

## A private store in memory with the same schema and rules, for tests. It has no lock and leaves nothing.
export proc ephemeral(kinds: List[Kind]) -> Result[Owner, Error] {
  let db = sqlite.memory()?
  sqlite.migrate(db, SCHEMA)
  let _ = change(db, "INSERT INTO store VALUES (1, ?, 0, 1, 0, 0, 0, 0)", [random.secure_bytes(16)?.hex()])?
  let store = take(db, kinds)?
  Ok(Owner(db:, lock: null, generation: store.generation, identity: store.identity))
}

## Copy a store, live or not, into a new private file. Whoever opens the copy restores it: effects that the
## original may have done since are in doubt there, and its fence is above those of the original.
export proc backup(db: SqliteDb, target: Path) -> Result[Unit, Error] {
  return Err(model.XdError.Invalid(f"{target} exists")) when target.exists()
  let partial = fp"{target}.partial"
  return Err(model.XdError.Invalid(f"{partial} exists")) when partial.exists()
  partial.write("", mode: 0o600)
  if let Err(failure) = copy(db, partial) {
    partial.remove()
    return Err(failure)
  }
  fs.fsync(partial)
  partial.rename(to: target)
  fs.fsync(target.parent())
}

proc copy(db: SqliteDb, target: Path) {
  let _ = change(db, "VACUUM INTO ?", [target.display()])?
  let made = sqlite.open(target, mode: .ReadWrite)?
  let _ = change(made, "UPDATE store SET restored = 1", [])?
  made.close()
}

pure revoked(row: Row, effect: EffectRow) -> Bool { row.cancelled == 1 and effect.cleanup == 0 }

# --- Settling the consequences of a change -----------------------------------------------------------------

pure reason(cause: model.Cause, names: List[Str] = []) -> Result[Str, Error] {
  json.encode(model.Reason(cause:, names:))
}

# Mark the live tasks below `id`, and `id` itself when `whole`, as cancelled. An effect that has not
# started never will, except in a backup that nobody has opened: the original may have started it. One in doubt is reconciled before its task hears of the cancellation.
proc cancel_tree(db: SqliteDb, id: Str, whole: Bool, why: Str, seq: Int) {
  let scope = if whole { f"(id = ?1 AND phase <> 'done' OR {LIVE_BELOW})" } else { f"({LIVE_BELOW})" }
  let mine = f"SELECT id FROM task WHERE {scope} AND cancelled = 0 AND phase = 'performing'"
  let _ = change(db, f"""UPDATE effect SET state = CASE restored WHEN 1 THEN 'doubt' ELSE 'dropped' END, note = 'cancelled'
    FROM store WHERE state = 'pending' AND task IN ({mine})""", [id])?
  let _ = change(db, f"UPDATE effect SET state = 'doubt', probes = 0 WHERE state = 'unknown' AND task IN ({mine})", [id])?
  let current_state = "(SELECT state FROM effect WHERE effect.task = task.id AND number = task.effects)"
  let ticket = "(SELECT ticket FROM effect WHERE effect.task = task.id AND number = task.effects)"
  let _ = change(db, f"""UPDATE task SET cancelled = 1, cancel_reason = ?2, revision = revision + 1, turn = ?3,
    parked = NULL,
    due = CASE WHEN phase = 'performing' AND {current_state} = 'doubt' AND {ticket} = 0 THEN 0 END,
    wake = CASE
      WHEN phase = 'ready' THEN wake
      WHEN phase = 'closing' AND verdict IS NOT NULL THEN NULL
      WHEN phase = 'performing' THEN CASE {current_state} WHEN 'dropped' THEN ?4 END
      ELSE ?5 END,
    phase = CASE
      WHEN phase = 'closing' THEN 'closing'
      WHEN phase = 'performing' AND {current_state} IN ('doubt', 'started') THEN 'performing'
      WHEN live > 0 THEN 'closing' ELSE 'ready' END
    WHERE {scope} AND cancelled = 0""", [id, why, seq, reason(.EffectDropped)?, reason(.CancelAsked)?])?
}

proc cancel_siblings(db: SqliteDb, owner: Str, names: List[Str], failed: Str, seq: Int) {
  for name in names {
    if name != failed { cancel_tree(db, f"{owner}/{name}", true, "a sibling did not complete", seq) }
  }
}

# A child of `owner` was decided or ended. Returns true when that ends the owner as well.
proc child_changed(db: SqliteDb, owner: Row, child: Str, verdict: model.Verdict, ended: Bool, seq: Int) -> Result[Bool, Error] {
  if owner.phase == .Joining {
    let parked = json.decode(owner.parked ?? "null")?.require(model.Wait)?
    if parked.gather == .FailFast and verdict != .Completed and child in parked.children {
      cancel_siblings(db, owner.id, parked.children, child, seq)
    }
    if ended {
      let children = children_of(db, owner.id)?
      let listed = [if c.phase == .Done { c.verdict } else { null } for c in children if c.name in parked.children]
      if model.gathered(parked.gather, listed) {
        let _ = change(db, "UPDATE task SET phase = 'ready', parked = NULL, wake = ?, turn = ?, revision = revision + 1 WHERE id = ?",
          [reason(.Children, parked.children)?, seq, owner.id])?
      }
    }
  }
  if owner.phase == .Closing and owner.live == 0 {
    guard owner.verdict == null else { return Ok(true) }
    let _ = change(db, "UPDATE task SET phase = 'ready', wake = coalesce(wake, ?), turn = ?, revision = revision + 1 WHERE id = ?",
      [reason(.CancelAsked)?, seq, owner.id])?
  }
  Ok(false)
}

# End `id`, whose outcome is stored and whose children have ended, and every owner that waited only for it.
proc finish(db: SqliteDb, id: Str, now: Int, seq: Int) {
  var current: Str? = id
  while current != null {
    let ending = current
    let _ = change(db, """UPDATE task SET phase = 'done', checkpoint = NULL, parked = NULL, wake = NULL, due = NULL,
      ended_at = ?, revision = revision + 1 WHERE id = ?""", [now, ending])?
    let _ = change(db, "DELETE FROM signal WHERE task = ?", [ending])?
    let _ = change(db, "UPDATE store SET live = live - 1", [])?
    let row = must(db, ending)?
    current = null
    let {owner: above, verdict, ..} = row
    if above != null and verdict != null {
      let _ = change(db, "UPDATE task SET live = live - 1 WHERE id = ?", [above])?
      if child_changed(db, must(db, above)?, row.name, verdict, true, seq) { current = above }
    }
  }
}

proc insert_task(db: SqliteDb, id: Str, above: Str?, child: model.Child, now: Int, seq: Int) {
  let _ = change(db, """INSERT INTO task (id, owner, name, kind, version, input, phase, wake, turn, admitted_at)
    VALUES (?, ?, ?, ?, ?, ?, 'ready', ?, ?, ?)""",
    [id, text_cell(above), child.name, child.kind, child.version, model.encode(child.input)?, reason(.Began)?, seq, now])?
}

# --- Calls from anywhere ----------------------------------------------------------------------------------

## Admit a root task once. The same identity with the same kind and input is a `Duplicate`, whatever
## became of the first; with others it is a `Conflict` and changes nothing.
export proc submit(db: SqliteDb, root: model.Child, now: Int) -> Result[Admission, Error] {
  if !model.name_ok(root.name) or !model.name_ok(root.kind) or root.version < 1 {
    return Err(model.XdError.Invalid("a task needs a valid name, kind and version"))
  }
  let input = model.encode(root.input)?
  let seq = begin(db, live: 1)?
  defer undo(db)
  let existing = inspect(db, root.name)?
  if existing != null {
    return Ok(if existing.kind == root.kind and existing.input == input { .Duplicate } else { .Conflict })
  }
  let live = db.query("SELECT live FROM store")?.rows[0][0].require(Int)?
  return Ok(.Full) when live > CAPACITY
  insert_task(db, root.name, null, root, now, seq)
  db.commit()
  Ok(.Admitted)
}

## Deliver one value under one key of a live task. A key takes one value and ends at most one wait, so a
## repeated delivery is harmless and the order between keys does not matter. A second wait for the same
## kind of event uses a new key.
export proc signal(db: SqliteDb, task: Str, key: Str, value: Any, now: Int) -> Result[Delivery, Error] {
  guard model.name_ok(key) else { return Err(model.XdError.Invalid("the signal key is not valid")) }
  let text = model.encode(value)?
  let seq = begin(db)?
  defer undo(db)
  let row = inspect(db, task)?
  return Ok(.Missing) when row == null
  return Ok(.Shut) when row.cancelled == 1 or row.phase == .Closing or row.phase == .Done
  let known = sqlite.rows(db, "SELECT key, state, value FROM signal WHERE task = ? AND key = ?", [task, key])?.require(List[SignalRow])?
  if !known.is_empty() {
    return Ok(.Shut) when known[0].state == .Lapsed
    return Ok(if known[0].value == text { .Repeated } else { .Differs })
  }
  let parked = if row.phase == .Sleeping { json.decode(row.parked ?? "null")?.require(model.Wait)?.signals } else { [] }
  let awaited = key in parked
  let due = row.due
  if awaited and due != null and due <= now {
    lapse(db, row, seq)
    db.commit()
    return Ok(.Shut)
  }
  let unused = db.query("SELECT count(*) FROM signal WHERE task = ? AND state = 'retained'", [task])?.rows[0][0].require(Int)?
  return Ok(.Crowded) when !awaited and unused >= model.SIGNALS
  let _ = change(db, "INSERT INTO signal VALUES (?, ?, ?, ?)", [task, key, if awaited { "consumed" } else { "retained" }, text])?
  if awaited { rouse(db, task, reason(.Given, [key])?, seq) }
  db.commit()
  Ok(.Delivered)
}

proc rouse(db: SqliteDb, task: Str, wake: Str, seq: Int) {
  let _ = change(db, "UPDATE task SET phase = 'ready', parked = NULL, due = NULL, wake = ?, turn = ?, revision = revision + 1 WHERE id = ?",
    [wake, seq, task])?
}

# End a sleep whose deadline came: every key it listed is closed for good.
proc lapse(db: SqliteDb, row: Row, seq: Int) {
  let keys = json.decode(row.parked ?? "null")?.require(model.Wait)?.signals
  for key in keys { let _ = change(db, "INSERT INTO signal VALUES (?, ?, 'lapsed', NULL)", [row.id, key])? }
  rouse(db, row.id, reason(if keys.is_empty() { .Time } else { .Deadline })?, seq)
}

## Ask a live task and everything below it to stop. Children stop before their owner.
export proc cancel(db: SqliteDb, task: Str, why: Str) -> Result[Cancellation, Error] {
  let _ = model.encode(why)?
  let seq = begin(db)?
  defer undo(db)
  let row = inspect(db, task)?
  return Ok(.Nowhere) when row == null
  return Ok(.Over) when row.phase == .Done
  return Ok(.Already) when row.cancelled == 1
  cancel_tree(db, task, true, why, seq)
  db.commit()
  Ok(.Marked)
}

## Settle an effect that waits for a decision. `NotApplied` allows one more attempt; `Doubt` is refused.
export proc resolve(db: SqliteDb, task: Str, number: Int, finding: model.Finding, now: Int) -> Result[Unit, Error] {
  let _ = fits(finding)?
  let seq = begin(db)?
  defer undo(db)
  let effect = effect_row(db, task, number)?
  if effect == null or effect.state != .Unknown { return Err(model.XdError.Stale(f"effect {task}#{number} does not wait for a decision")) }
  match finding {
    model.Doubt(_) => { return Err(model.XdError.Invalid("a decision cannot be another doubt")) }
    model.NotApplied(note) => {
      let _ = change(db, "UPDATE effect SET state = 'pending', probes = 0, note = ?, attempts = max(attempts, attempt + 1) WHERE task = ? AND number = ?",
        [note, task, number])?
      let _ = change(db, "UPDATE task SET due = ?, turn = ?, revision = revision + 1 WHERE id = ?", [now, seq, task])?
    }
    else => { conclude(db, effect, finding, seq) }
  }
  db.commit()
}

## Delete the descendants of a finished root and their effects. The root and its own effects stay, so its identity is
## never reused and its effect numbers keep their meaning.
export proc prune(db: SqliteDb, root: Str) -> Result[Int, Error] {
  let _ = begin(db)?
  defer undo(db)
  let row = inspect(db, root)?
  if row == null or row.owner != null or row.phase != .Done { return Err(model.XdError.Invalid("only a finished root can be pruned")) }
  let below = "id > ?1 || '/' AND id < ?1 || '0'"
  let _ = change(db, f"DELETE FROM effect WHERE task IN (SELECT id FROM task WHERE {below})", [root])?
  let _ = db.execute("PRAGMA defer_foreign_keys = ON")?
  let removed = change(db, f"DELETE FROM task WHERE {below}", [root])?
  db.commit()
  Ok(removed)
}

# --- The owner's loop -------------------------------------------------------------------------------------

pure fits(finding: model.Finding) -> Result[Str, Error] {
  match finding {
    model.Applied(value) => model.encode(value)
    model.Rejected(note) => model.encode(note)
    model.NotApplied(note) => model.encode(note)
    model.Doubt(note) => model.encode(note)
  }
}

# Record what became of an effect and let its task run.
proc conclude(db: SqliteDb, effect: EffectRow, finding: model.Finding, seq: Int) {
  let {task, number, ..} = effect
  match finding {
    model.Applied(value) => {
      let _ = change(db, "UPDATE effect SET state = 'applied', result = ?, note = NULL WHERE task = ? AND number = ?", [model.encode(value)?, task, number])?
    }
    model.Rejected(note) => {
      let _ = change(db, "UPDATE effect SET state = 'rejected', note = ? WHERE task = ? AND number = ?", [note, task, number])?
    }
    model.NotApplied(note) => {
      let _ = change(db, "UPDATE effect SET state = 'dropped', note = ? WHERE task = ? AND number = ?", [note, task, number])?
    }
    model.Doubt(note) => {
      let _ = change(db, "UPDATE effect SET state = 'uncertain', note = ? WHERE task = ? AND number = ?", [note, task, number])?
    }
  }
  let cause: model.Cause = if finding is .NotApplied(_) { .EffectDropped } else { .Effect }
  let _ = change(db, """UPDATE task SET due = NULL, wake = ?, turn = ?, revision = revision + 1,
    phase = CASE WHEN cancelled = 1 AND live > 0 THEN 'closing' ELSE 'ready' END WHERE id = ?""", [reason(cause)?, seq, task])?
}

proc expire(owner: Owner, now: Int) -> Result[Bool, Error] {
  let db = owner.db
  let sql = "SELECT * FROM task WHERE due <= ? AND phase = 'sleeping' ORDER BY due, id LIMIT 64"
  return Ok(false) when db.query(sql, [now])?.rows.is_empty()
  let seq = begin_owned(owner)?
  defer undo(db)
  for row in sqlite.rows(db, sql, [now])?.require(List[Row])? { lapse(db, row, seq) }
  db.commit()
  Ok(true)
}

proc candidate(db: SqliteDb, filter: Str, params: List[Cell]) -> Result[Candidate?, Error] {
  let rows = sqlite.rows(db, f"SELECT task.id, task.turn FROM task {RUNNABLE} WHERE {filter} ORDER BY task.turn, task.id LIMIT 1", params)?.require(List[Candidate])?
  Ok(if rows.is_empty() { null } else { rows[0] })
}

## The next thing to do at time `now`. Ready tasks and due effects take turns in the order in which they
## became ready, so neither starves the other. An `Advance` or `Cancel` turn comes back until it is
## committed. A `Perform` turn is recorded before it is returned and never comes back as itself.
export proc next(owner: Owner, now: Int) -> Result[Turn, Error] {
  let db = owner.db
  while true {
    while expire(owner, now) { () }
    let step = candidate(db, "task.phase = 'ready'", [])?
    let effect = candidate(db, "task.phase = 'performing' AND task.due <= ?", [now])?
    if effect != null and (step == null or effect.turn < step.turn) {
      let turn = start(owner, effect.id, now)?
      return Ok(turn) when turn != null
      continue
    }
    if step == null {
      let deadline: Int? = db.query(f"""SELECT min(due) FROM (
        SELECT min(due) AS due FROM task WHERE due IS NOT NULL AND phase = 'sleeping' UNION ALL
        SELECT min(due) FROM task {RUNNABLE} WHERE due IS NOT NULL AND phase = 'performing')""")?.rows[0][0].require()?
      return Ok(Idle(deadline))
    }
    # A visitor may have changed the task since it was chosen.
    let row = must(db, step.id)?
    continue when row.phase != .Ready or suspicious(owner, row, now)
    let view = view_of(db, row)?
    return Ok(if row.cancelled == 1 { Cancel(view) } else { Advance(view) })
  }
}

# After a crash, count the restart of each task that was ready then before handing it out again.
# Returns true when the task was cut off too often and has faulted.
proc suspicious(owner: Owner, row: Row, now: Int) -> Result[Bool, Error] {
  let db = owner.db
  return Ok(false) when row.marked == owner.generation
  let suspect = db.query("SELECT suspect FROM store")?.rows[0][0].require(Int)?
  return Ok(false) when row.turn > suspect
  let seq = begin_owned(owner)?
  defer undo(db)
  if row.restarts >= RESTARTS {
    decide(db, row, model.Outcome(verdict: .Faulted, value: {reason: "restart-limit"}), now, seq)
    db.commit()
    return Ok(true)
  }
  let _ = change(db, "UPDATE task SET restarts = restarts + 1, marked = ? WHERE id = ?", [owner.generation, row.id])?
  db.commit()
  Ok(false)
}

proc start(owner: Owner, task: Str, now: Int) -> Result[Turn?, Error] {
  let db = owner.db
  let seq = begin_owned(owner)?
  defer undo(db)
  let row = must(db, task)?
  let due = row.due
  return Ok(null) when row.phase != .Performing or due == null or due > now
  let effect = effect_row(db, task, row.effects)?
  if effect == null { return Err(model.XdError.Corrupt(f"effect {task}#{row.effects} is missing")) }
  let reconcile = effect.state == .InDoubt and (revoked(row, effect) or effect.policy == .Once or effect.attempt >= effect.attempts)
  if reconcile and effect.probes >= PROBES {
    doubtful(db, row, effect, "reconciliation did not finish", seq)
    db.commit()
    return Ok(null)
  }
  let updated = sqlite.rows(db, if reconcile {
    "UPDATE effect SET probes = probes + 1, ticket = ? WHERE task = ? AND number = ? RETURNING *"
  } else {
    "UPDATE effect SET state = 'started', attempt = attempt + 1, probes = 0, ticket = ? WHERE task = ? AND number = ? RETURNING *"
  }, [seq, task, effect.number])?.require(List[EffectRow])?[0]
  let _ = change(db, "UPDATE task SET due = NULL, turn = ? WHERE id = ?", [seq, task])?
  db.commit()
  let digest = updated.digest
  let suffix = if digest == null { "" } else { f".{digest}" }
  let shown = Effect(
    task:, number: updated.number, key: f"{owner.identity}/{task}#{updated.number}{suffix}", operation: updated.operation,
    payload: json.decode(updated.payload)?, attempt: updated.attempt, probe: updated.probes, fence: owner.generation,
    ticket: updated.ticket, note: updated.note,
  )
  Ok(if reconcile { Reconcile(shown) } else { Perform(shown) })
}

# Nobody knows whether the effect happened. A task whose cancellation revoked it is told so; any other waits for `resolve`.
proc doubtful(db: SqliteDb, row: Row, effect: EffectRow, note: Str, seq: Int) {
  if revoked(row, effect) {
    conclude(db, effect, .Doubt(note), seq)
    return
  }
  let _ = change(db, "UPDATE effect SET state = 'unknown', ticket = 0, note = ? WHERE task = ? AND number = ?", [note, effect.task, effect.number])?
  let _ = change(db, "UPDATE task SET due = NULL, revision = revision + 1 WHERE id = ?", [effect.task])?
}

# Store an outcome. The task ends now, or once its children have.
proc decide(db: SqliteDb, row: Row, outcome: model.Outcome, now: Int, seq: Int) {
  let _ = change(db, """UPDATE task SET phase = 'closing', verdict = ?, value = ?, checkpoint = NULL, parked = NULL,
    wake = NULL, due = NULL, revision = revision + 1 WHERE id = ?""",
    [f"{outcome.verdict}", model.encode(outcome.value)?, row.id])?
  let live = must(db, row.id)?.live
  if live == 0 {
    finish(db, row.id, now, seq)
    return
  }
  if outcome.verdict != .Completed { cancel_tree(db, row.id, false, "the owner did not complete", seq) }
  let above = row.owner
  if above != null { let _ = child_changed(db, must(db, above)?, row.name, outcome.verdict, false, seq)? }
}

## Commit a step decided on `view`. Fails with `Stale` when the task has changed since, for instance
## because it was cancelled; ask `next` again. A step that breaks the rules faults its task instead.
export proc commit(owner: Owner, view: View, step: model.Step, now: Int) -> Result[Receipt, Error] {
  let db = owner.db
  let seq = begin_owned(owner)?
  defer undo(db)
  let row = inspect(db, view.id)?
  if row == null or row.revision != view.revision or row.phase != .Ready {
    return Err(model.XdError.Stale(f"task {view.id} has changed"))
  }
  let children = children_of(db, view.id)?
  let wanted: List[Str] = if let .Await(_, keys, _) = step.move { keys } else { [] }
  let signals = sqlite.rows(db, "SELECT key, state FROM signal WHERE task = ? AND key IN (SELECT value FROM json_each(?))",
    [view.id, json.encode(wanted)?])?.require(List[KeyRow])?
  let facts = model.Facts(
    id: row.id, cancelled: row.cancelled == 1, checkpoint: row.checkpoint, live: row.live,
    children: {[c.name]: if c.phase == .Done { c.verdict } else { null } for c in children},
    signals: {[s.key]: s.state for s in signals},
  )
  match model.transition(facts, step) {
    Err(refusal) => {
      decide(db, row, model.Outcome(verdict: .Faulted, value: {reason: "refused", detail: refusal.message}), now, seq)
      db.commit()
      Ok(Broke(seq, refusal.message))
    }
    Ok(planned) => {
      apply(db, row, planned, step.children, now, seq)
      db.commit()
      Ok(Committed(seq))
    }
  }
}

proc apply(db: SqliteDb, row: Row, planned: model.Next, added: List[model.Child], now: Int, seq: Int) {
  for child in added { insert_task(db, f"{row.id}/{child.name}", row.id, child, now, seq) }
  if !added.is_empty() {
    let _ = change(db, "UPDATE task SET live = live + ? WHERE id = ?", [added.len(), row.id])?
    let _ = change(db, "UPDATE store SET live = live + ?", [added.len()])?
  }
  let outcome = planned.outcome
  if outcome != null {
    decide(db, row, outcome, now, seq)
    return
  }
  let used = planned.consumed
  if used != null { let _ = change(db, "UPDATE signal SET state = 'consumed' WHERE task = ? AND key = ?", [row.id, used])? }
  let request = planned.request
  if request != null {
    let payload = model.encode(request.payload)?
    let digest = hash.sha256(bytes.from_text(f"{request.operation}\n{payload}")).hex()
    let _ = change(db, """INSERT INTO effect (task, number, operation, payload, policy, attempts, delay, cleanup, digest, state, note)
      SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, CASE restored WHEN 0 THEN 'pending' ELSE 'doubt' END, CASE restored WHEN 0 THEN NULL ELSE ? END FROM store""",
      [row.id, row.effects + 1, request.operation, payload, f"{request.policy}", request.attempts, request.delay, row.cancelled, digest, RESTORED])?
  }
  let _ = change(db, """UPDATE task SET phase = ?, checkpoint = ?, parked = ?, wake = ?, due = ?, turn = ?,
    version = (SELECT current FROM temp.kind WHERE name = task.kind), effects = effects + ?, restarts = 0,
    revision = revision + 1 WHERE id = ?""",
    [f"{planned.phase}", text_cell(planned.checkpoint), if planned.parked == null { null } else { json.encode(planned.parked)? },
     if planned.wake == null { null } else { json.encode(planned.wake)? }, if request != null { now } else { int_cell(planned.due) }, seq,
     if request != null { 1 } else { 0 }, row.id])?
  let parked = planned.parked
  if parked != null and parked.gather == .FailFast {
    for child in children_of(db, row.id)? {
      let verdict = child.verdict
      if child.name in parked.children and verdict != null and verdict != .Completed {
        cancel_siblings(db, row.id, parked.children, child.name, seq)
      }
    }
  }
}

## Record what a `Perform` or `Reconcile` turn found out. Fails with `Stale` when the attempt is no
## longer the current one, so a late answer can never overwrite a newer one. Fails with `Invalid` when the
## value or note is too large, and the turn stays open: settle it again with a reference to the value.
export proc settle(owner: Owner, turn: Effect, finding: model.Finding, now: Int) -> Result[Int, Error] {
  let _ = fits(finding)?
  let db = owner.db
  let seq = begin_owned(owner)?
  defer undo(db)
  let effect = effect_row(db, turn.task, turn.number)?
  let probing = turn.probe > 0
  let expected: EffectState = if probing { .InDoubt } else { .Begun }
  if effect == null or effect.state != expected or effect.ticket != turn.ticket {
    return Err(model.XdError.Stale(f"attempt {turn.attempt} of {turn.key} is over"))
  }
  let row = must(db, turn.task)?
  match finding {
    model.NotApplied(note) => {
      if revoked(row, effect) {
        conclude(db, effect, finding, seq)
      } else if effect.attempt >= effect.attempts {
        let refusal = f"gave up after {effect.attempt} attempts: {note}"
        let _ = fits(.Rejected(refusal))?
        conclude(db, effect, .Rejected(refusal), seq)
      } else {
        let _ = change(db, "UPDATE effect SET state = 'pending', probes = 0, ticket = 0, note = ? WHERE task = ? AND number = ?", [note, turn.task, turn.number])?
        let _ = change(db, "UPDATE task SET due = ? WHERE id = ?", [now + model.retry_delay(effect.delay, effect.attempt), turn.task])?
      }
    }
    model.Doubt(note) => {
      if probing {
        doubtful(db, row, effect, note, seq)
      } else {
        let _ = change(db, "UPDATE effect SET state = 'doubt', ticket = 0, note = ? WHERE task = ? AND number = ?", [note, turn.task, turn.number])?
        let _ = change(db, "UPDATE task SET due = ? WHERE id = ?", [now + model.retry_delay(effect.delay, effect.attempt), turn.task])?
      }
    }
    else => { conclude(db, effect, finding, seq) }
  }
  db.commit()
  Ok(seq)
}
