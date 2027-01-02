#!/usr/bin/env xsh
##! Inspect and steer an xd store from a terminal. Output is JSON, one value for each line; `path` prints
##! the path alone.

use json
use xd.gate
use xd.model
use xd.observe
use xd.runtime
use xd.state

const USAGE = """usage: xd.xsh COMMAND STORE [ARGUMENT...]
       xd.xsh path NAME
       xd.xsh adopt NAME LEGACY

STORE is a path, or the name of a canonical store: interactive or fleet. Canonical stores live under
XD_STATE_HOME, else XDG_STATE_HOME/xd, else HOME/.local/state/xd.

  list STORE [--all]                     live tasks, or finished ones too
  show STORE TASK                        one task with its effects
  unresolved STORE                       effects that wait for resolve
  submit STORE NAME KIND VERSION JSON    admit a root task once
  signal STORE TASK KEY JSON             deliver a value under a key
  cancel STORE TASK REASON               stop a task and everything below it
  resolve STORE TASK NUMBER applied JSON
  resolve STORE TASK NUMBER rejected|not-applied NOTE
  prune STORE TASK                       delete what a finished root left below it
  check STORE                            verify the database file
  backup STORE FILE                      copy the store into a new file
  observe STORE [--jsonl]                read-only task and effect elements, one JSON per line
  path NAME                              print the canonical path of a named store
  adopt NAME LEGACY                      copy a legacy store into the canonical path, leaving LEGACY untouched
"""

proc store_path(word: Str) -> Result[Path, Error] {
  return state.named(state.home()?, word) when word == "interactive" or word == "fleet"
  Ok(fp"{word}")
}

proc finding(kind: Str, text: Str) -> Result[model.Finding] {
  match kind {
    "applied" => Ok(.Applied(json.decode(text)?))
    "rejected" => Ok(.Rejected(text))
    "not-applied" => Ok(.NotApplied(text))
    else => fail f"unknown finding {kind}"
  }
}

proc print_tasks(db: SqliteDb, finished: Bool) {
  var rows = runtime.list(db, finished:)?
  while !rows.is_empty() {
    for row in rows { print (json.encode(row)?) }
    rows = runtime.list(db, after: rows[-1].id, finished:)?
  }
}

proc perform(db: SqliteDb, words: List[Str]) -> Result[Int] {
  let now = time.now()
  match words {
    ["list"] => { print_tasks(db, false) }
    ["list", "--all"] => { print_tasks(db, true) }
    ["show", task] => {
      let row = runtime.inspect(db, task)?
      if row == null {
        eprint f"no task {task}"
        return Ok(1)
      }
      print (json.encode({task: row, effects: runtime.effects(db, task)?})?)
    }
    ["unresolved"] => { for row in runtime.unresolved(db)? { print (json.encode(row)?) } }
    ["submit", name, kind, version, input] => {
      let root = model.Child(name:, kind:, version: version as Int, input: json.decode(input)?)
      let answer = runtime.submit(db, root, now)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer == .Conflict or answer == .Full
    }
    ["signal", task, key, value] => {
      let answer = runtime.signal(db, task, key, json.decode(value)?, now)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer != .Delivered and answer != .Repeated
    }
    ["cancel", task, why] => {
      let answer = runtime.cancel(db, task, why)?
      print (json.encode({answer: answer})?)
      return Ok(1) when answer == .Nowhere
    }
    ["resolve", task, number, kind, text] => { runtime.resolve(db, task, number as Int, finding(kind, text)?, now) }
    ["prune", task] => { print (json.encode({removed: runtime.prune(db, task)?})?) }
    ["check"] => {
      let answer = db.query("PRAGMA integrity_check(20)")?.rows[0][0].require(Str)?
      print (json.encode({integrity: answer})?)
      return Ok(1) when answer != "ok"
    }
    ["backup", target] => { runtime.backup(db, fp"{target}") }
    else => {
      eprint $USAGE
      return Ok(2)
    }
  }
  Ok(0)
}

if args.len() < 2 {
  eprint $USAGE
  exit 2
}
if args[0] == "path" {
  guard args.len() == 2 else {
    eprint $USAGE
    exit 2
  }
  let target = state.named(state.home()?, args[1])?
  print $target
  exit 0
}
if args[0] == "adopt" {
  guard args.len() == 3 else {
    eprint $USAGE
    exit 2
  }
  let target = state.named(state.home()?, args[1])?
  let answer = state.adopt(target, fp"{args[2]}")?
  print (json.encode({answer: answer, target: f"{target}"})?)
  exit 0
}
if args[0] == "observe" {
  for word in args[2..] {
    guard word == "--jsonl" else {
      eprint $USAGE
      exit 2
    }
  }
  let target = store_path(args[1])?
  let db = runtime.connect(target)?
  for element in observe.tasks(db)? { print (json.encode(element)?) }
  db.close()
  exit 0
}
let store = store_path(args[1])?
let visit = gate.enter(store)?
let status = try { perform(visit.db, [args[0], @args[2..]])? }
gate.leave(visit)
exit status?
