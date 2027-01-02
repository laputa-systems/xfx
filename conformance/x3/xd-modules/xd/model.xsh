##! Task records, the moves a task can make, and the pure rules that accept or refuse them.
##!
##! Nothing here touches the host. The runtime reads committed facts, asks `transition` what a step
##! means, and writes the answer in one transaction.

use json

## Longest name of a root task, a child, a signal key, a kind or an operation, in bytes.
export const NAME_BYTES = 64

## Largest encoded input, checkpoint, signal, effect payload or result, in bytes.
export const VALUE_BYTES = 65536

## Deepest task tree, counting the root.
export const DEPTH = 16

## Most children one task can have, finished ones included.
export const CHILDREN = 1024

## Most signals one task can hold before it waits for them.
export const SIGNALS = 256

## Where a task stands. `Closing` holds a decided outcome, or a cancellation, until the children end.
export enum Phase: Str {
  Ready = "ready", Joining = "joining", Sleeping = "sleeping", Performing = "performing", Closing = "closing", Done = "done"
}

## How a task ended. `Faulted` means that its code broke the contract, not that its work failed.
export enum Verdict: Str { Completed = "completed", Failed = "failed", Cancelled = "cancelled", Faulted = "faulted" }

## How an effect may be repeated after an attempt whose outcome is not known. `Repeatable` is safe to run
## again, `Keyed` is safe because the other side recognises the effect's key, and `Once` never runs again
## before a reconciliation says that it did not happen.
export enum Policy: Str { Once = "once", Keyed = "keyed", Repeatable = "repeatable" }

## `FailFast` cancels the other listed children as soon as one ends without completing.
export enum Gather: Str { AllOf = "all", AnyOf = "any", FailFast = "fail-fast" }

## The receipt a finished task leaves.
export type Outcome = {verdict: Verdict, value: Any}

## An external effect. `attempts` bounds how often it starts and `delay` is the first retry delay in milliseconds.
export type Request = {operation: Str, payload: Any, policy: Policy, attempts: Int, delay: Int}

## A child to create. Its identity is the parent's followed by `/name`.
export type Child = {name: Str, kind: Str, version: Int, input: Any}

## A finished child, as its parent's join sees it.
export type Ended = {name: Str, outcome: Outcome}

## What a task does next. The first value is the checkpoint to store with it.
export enum Move {
  Advance(Any),
  Perform(Any, Request),
  SleepUntil(Any, Int),
  Await(Any, List[Str], Int?),
  Join(Any, List[Str], Gather),
  Finish(Outcome),
}

## One transition: children to create and the move, committed together or not at all.
export type Step = {children: List[Child], move: Move}

## What an executor or a reconciliation learned about an effect. `NotApplied` is certain that nothing
## happened; `Doubt` is not.
export enum Finding { Applied(Any), Rejected(Str), NotApplied(Str), Doubt(Str) }

## Why a task runs now.
export enum Wake {
  Started,
  Advanced,
  Elapsed,
  Expired,
  Signalled(Str, Any),
  Joined(List[Ended]),
  Settled(Finding),
  Dropped,
  CancelRequested,
}

## `Stale` and `Fenced` refuse work decided on state that has moved on; retrying the same call never helps.
export error XdError = Invalid(message: Str) | Stale(message: Str) | Fenced(message: Str) | Held(message: Str) | Corrupt(message: Str)

## State of one signal key of one task. A key ends at most one wait.
export enum SignalState: Str { Retained = "retained", Consumed = "consumed", Lapsed = "lapsed" }

## What a parked task waits for, as stored.
export type Wait = {signals: List[Str], children: List[Str], gather: Gather}

## Discriminant of a stored wake.
export enum Cause: Str {
  Began = "began", Progress = "progress", Time = "time", Deadline = "deadline", Given = "signal",
  Children = "children", Effect = "effect", EffectDropped = "effect-dropped", CancelAsked = "cancel-asked"
}

## A stored wake: the cause and the names it refers to. The values are read back from their own rows.
export type Reason = {cause: Cause, names: List[Str]}

## What a commit needs to know about the task, read in the same transaction.
export type Facts = {
  id: Str,
  cancelled: Bool,
  checkpoint: Str?,
  live: Int,
  children: Map[Verdict?],
  signals: Map[SignalState],
}

## The row a step leads to. `wake` is set when the task can run again at once.
export type Next = {
  phase: Phase,
  checkpoint: Str?,
  parked: Wait?,
  wake: Reason?,
  due: Int?,
  consumed: Str?,
  request: Request?,
  outcome: Outcome?,
}

## Whether a name is a single safe path segment.
export pure name_ok(name: Str) -> Bool {
  name.byte_len() <= NAME_BYTES and rx"^[A-Za-z0-9][A-Za-z0-9._-]*$".matches(name)
}

## Levels in a task identity.
export pure depth(id: Str) -> Int { id.split("/").len() }

## Canonical JSON text of a value, refused above `VALUE_BYTES`.
export pure encode(value: Any) -> Result[Str, Error] {
  let text = json.encode(value)?
  if text.byte_len() > VALUE_BYTES { return Err(XdError.Invalid(f"value has {text.byte_len()} bytes, the limit is {VALUE_BYTES}")) }
  Ok(text)
}

pure distinct(names: List[Str]) -> Bool { names.len() == (names |> unique-by { . } |> count()) }

pure base(phase: Phase, checkpoint: Str?, parked: Wait?, wake: Reason?, due: Int?) -> Next {
  Next(phase:, checkpoint:, parked:, wake:, due:, consumed: null, request: null, outcome: null)
}

pure refuse(message: Str) -> Result[Next, Error] { Err(XdError.Invalid(message)) }

## Whether a join is satisfied by the verdicts of the listed children; null marks a live one.
export pure gathered(policy: Gather, verdicts: List[Verdict?]) -> Bool {
  match policy {
    AnyOf => verdicts |> any { |v| v != null }
    else => verdicts |> all { |v| v != null }
  }
}

pure spawn_refusal(facts: Facts, added: List[Child]) -> Str? {
  return null when added.is_empty()
  return "a cancelled task cannot create children" when facts.cancelled
  if facts.children.len() + added.len() > CHILDREN { return f"more than {CHILDREN} children" }
  return f"deeper than {DEPTH} levels" when depth(facts.id) >= DEPTH
  for child in added {
    if !name_ok(child.name) or !name_ok(child.kind) or child.version < 1 { return "a child needs a valid name, kind and version" }
    return f"child {child.name} already exists" when child.name in facts.children
    if let Err(failure) = encode(child.input) { return f"child {child.name}: {failure.message}" }
  }
  return "two children share a name" unless distinct([c.name for c in added])
  null
}

## Decide what `step` does to a task. An error means that the task's own code broke the contract.
export pure transition(facts: Facts, step: Step) -> Result[Next, Error] {
  let refusal = spawn_refusal(facts, step.children)
  return refuse(refusal) when refusal != null
  match step.move {
    Advance(state) => {
      let checkpoint = encode(state)?
      if checkpoint == facts.checkpoint and step.children.is_empty() { return refuse("the step made no progress") }
      Ok(base(.Ready, checkpoint, null, Reason(cause: .Progress, names: []), null))
    }
    Perform(state, request) => {
      guard name_ok(request.operation) else { return refuse("an effect needs a valid operation name") }
      if request.attempts < 1 or request.attempts > 100 { return refuse("an effect needs 1 to 100 attempts") }
      if request.delay < 0 or request.delay > 3600000 { return refuse("an effect's delay is 0 ms to 1 hour") }
      let _ = encode(request.payload)?
      Ok({...base(.Performing, encode(state)?, null, null, null), request: request})
    }
    SleepUntil(state, due) => {
      return refuse("a cancelled task cannot sleep") when facts.cancelled
      return refuse("a deadline is not negative") when due < 0
      Ok(base(.Sleeping, encode(state)?, Wait(signals: [], children: [], gather: .AllOf), null, due))
    }
    Await(state, keys, due) => {
      return refuse("a cancelled task cannot wait for signals") when facts.cancelled
      if keys.is_empty() or keys.len() > SIGNALS or !distinct(keys) { return refuse("waiting needs distinct signal keys") }
      return refuse("a deadline is not negative") when due != null and due < 0
      var held = null
      for key in keys {
        guard name_ok(key) else { return refuse("a signal key is not valid") }
        if let Ok(signal) = facts.signals.get(key) {
          match signal {
            Retained => { if held == null { held = key } }
            else => { return refuse(f"signal {key} already ended a wait") }
          }
        }
      }
      let checkpoint = encode(state)?
      if held != null {
        return Ok({...base(.Ready, checkpoint, null, Reason(cause: .Given, names: [held]), null), consumed: held})
      }
      Ok(base(.Sleeping, checkpoint, Wait(signals: keys, children: [], gather: .AllOf), null, due))
    }
    Join(state, names, policy) => {
      return refuse("a cancelled task cannot join") when facts.cancelled
      if names.is_empty() or !distinct(names) { return refuse("a join needs distinct children") }
      return refuse("a join needs valid names") unless names |> all(name_ok)
      let fresh = [c.name for c in step.children]
      let verdicts: List[Verdict?] = collect {
        for name in names {
          if name in fresh { yield null } else if name in facts.children { yield facts.children[name] } else {
            return refuse(f"{name} is not a child of this task")
          }
        }
      }
      let checkpoint = encode(state)?
      let parked = Wait(signals: [], children: names, gather: policy)
      if gathered(policy, verdicts) { return Ok(base(.Ready, checkpoint, null, Reason(cause: .Children, names:), null)) }
      Ok(base(.Joining, checkpoint, parked, null, null))
    }
    Finish(outcome) => {
      let _ = encode(outcome.value)?
      let phase: Phase = if facts.live + step.children.len() > 0 { .Closing } else { .Done }
      Ok({...base(phase, null, null, null, null), outcome: outcome})
    }
  }
}

## Delay before attempt `attempt + 1`: the first delay doubled for each earlier attempt, one hour at most. The
## first attempt does not wait.
export pure retry_delay(delay: Int, attempt: Int) -> Int {
  return 0 when attempt < 1
  var wanted = delay
  for _ in range(attempt - 1) {
    return 3600000 when wanted >= 3600000
    wanted = wanted * 2
  }
  if wanted > 3600000 { 3600000 } else { wanted }
}
