##! A read-only view of the tasks and effects in a store, for session observation tools.
##!
##! `tasks` reads through an ordinary connection and runs only SELECTs. It takes no gate lock and does not
##! wake an owner. It reports no payloads, checkpoints or results, only their presence as a digest.

use bytes
use hash
use json
use sqlite
use xd.model
use xd.runtime

type Stamp = {identity: Str, generation: Int}

## One effect as seen from outside: its stable key, its mapped state and the note on its last attempt or decision.
export type ObservedEffect = {key: Str, operation: Str, state: Str, note: Str?, resolution: Str?}

## What a parked task waits for. `deadline` is the task's due time in milliseconds, when it has one.
export type ObservedWait = {signals: List[Str], children: List[Str], deadline: Int?, parked: Bool}

## Counters visible at the store's current generation. `generation` and `fence` are both the store's current generation;
## xd does not keep the generation an effect started under.
export type ObservedRecovery = {attempts: Int, restarts: Int, generation: Int, fence: Int}

## One task in the `session.observe/v1` xd element shape.
export type ObservedTask = {
  task_id: Str, kind: Str, version: Int, phase: Str, verdict: Str?, wake_reason: model.Reason?,
  waiting: ObservedWait, recovery: ObservedRecovery, effects: List[ObservedEffect], revision: Int,
  checkpoint_digest: Str?,
}

pure effect_key(identity: Str, task: Str, number: Int, digest: Str?) -> Str {
  let suffix = if digest == null { "" } else { f".{digest}" }
  f"{identity}/{task}#{number}{suffix}"
}

pure effect_state(state: runtime.EffectState) -> Str {
  match state {
    runtime.Pending => "pending"
    runtime.Begun => "pending"
    runtime.InDoubt => "doubt"
    runtime.Unknown => "unknown"
    runtime.Performed => "applied"
    runtime.Refused => "rejected"
    runtime.Abandoned => "not_applied"
    runtime.Uncertain => "resolved"
  }
}

pure effect_of(identity: Str, task: Str, effect: runtime.EffectRow) -> ObservedEffect {
  let resolution = if effect.state == .Uncertain { effect.note } else { null }
  ObservedEffect(
    key: effect_key(identity, task, effect.number, effect.digest), operation: effect.operation,
    state: effect_state(effect.state), note: effect.note, resolution:,
  )
}

pure wait_of(row: runtime.Row) -> Result[ObservedWait, Error] {
  guard row.parked != null else {
    return Ok(ObservedWait(signals: [], children: [], deadline: row.due, parked: false))
  }
  let parked = json.decode(row.parked)?.require(model.Wait)?
  Ok(ObservedWait(signals: parked.signals, children: parked.children, deadline: row.due, parked: true))
}

proc stamp(db: SqliteDb) -> Result[Stamp, Error] {
  Ok(sqlite.rows(db, "SELECT identity, generation FROM store")?.require(List[Stamp])?[0])
}

proc observed(db: SqliteDb, row: runtime.Row, identity: Str, generation: Int) -> Result[ObservedTask, Error] {
  let effects = runtime.effects(db, row.id)?
  let attempts = if effects.is_empty() { 0 } else { effects[-1].attempt }
  let wake: model.Reason? = if row.wake == null { null } else { json.decode(row.wake)?.require(model.Reason)? }
  let checkpoint_digest: Str? = if row.checkpoint == null {
    null
  } else {
    hash.sha256(bytes.from_text(row.checkpoint)).hex()
  }
  Ok(ObservedTask(
    task_id: row.id, kind: row.kind, version: row.version, phase: f"{row.phase}",
    verdict: if row.verdict == null { null } else { f"{row.verdict}" }, wake_reason: wake,
    waiting: wait_of(row)?,
    recovery: ObservedRecovery(attempts:, restarts: row.restarts, generation:, fence: generation),
    effects: [effect_of(identity, row.id, effect) for effect in effects], revision: row.revision,
    checkpoint_digest:,
  ))
}

## Every task of the store in identity order, live and finished, one element each. Read-only.
export proc tasks(db: SqliteDb) -> Result[List[Any], Error] {
  let {identity, generation} = stamp(db)?
  let found: List[Any] = collect {
    var rows = runtime.list(db, finished: true)?
    while !rows.is_empty() {
      for row in rows { yield observed(db, row, identity, generation)? }
      rows = runtime.list(db, after: rows[-1].id, finished: true)?
    }
  }
  Ok(found)
}
