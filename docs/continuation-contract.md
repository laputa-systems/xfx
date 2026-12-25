# Durable-readiness: turn continuation contract

XFX keeps one turn loop in `src/turn/runtime.xsh`. For D4 admission the loop's
state is also expressed as a typed, serializable value in
`src/turn/continuation.xsh`, independent of any running process and without an
`xd` dependency.

## Serializable state

`State` is a versioned record encoded as canonical JSON:

- `session`, `step`, `steps` (step budget);
- `messages`: the OpenAI-shaped conversation, including assistant tool-call
  messages and tool results;
- `calls`: the recorded tool receipts that also appear in `Outcome.calls`;
- `pending_calls`: provider tool calls not yet executed;
- `seen`: call IDs already accepted, so a duplicate ID is refused;
- `inputs`, `outputs`: accumulated provider usage;
- `phase`: `ReadyToSubmit`, `ReadyForTool` or `ReadyToCommit`;
- `stop`: a terminal `Stop` value (`end_turn`, `cancelled`, `refused`,
  `max_turn_requests`, `max_tokens`) when the turn has stopped.

`encode`/`decode` round-trip this record and validate version, session, step
budget and phase/pending-call consistency. `Reply` carries the provider stream
result (`text`, `calls`, `inputs`, `outputs`, `accounted`, `limited`) and
round-trips through `encode_reply`/`decode_reply`.

## Transitions and supported phase boundaries

`begin(session, history, prompt, steps)` starts a turn from the committed
session history. `accept_reply` folds one provider reply into a `Step` whose
`Move` is `Submit`, `Tool(call)`, `Commit` or `Finish(stop)`; `accept_tool`
folds one tool result and advances the pending-call list or returns to
`Submit`. Ordering matches the live loop: limited replies stop with
`max_tokens`; replies with tool calls schedule tools unless the step budget is
spent (`max_turn_requests`); an unaccounted or empty reply stops as `refused`
in interactive sessions; a final reply commits.

The supported durable boundaries are the committed session boundary, before a
provider submission (`turn_pending`), and before a tool effect
(`effect_pending`). The journal in `src/session/store.xsh` stores the
committed message prefix; the continuation can be reconstructed from it with
`begin` and the pending user prompt. A crash after a pending submission or
effect reopens fail-closed until `store.abort` resets the live turn; uncertain
tool outcomes are never replayed blindly.

## Alternate-driver evidence

`tests/continuation-driver.xsh` runs two copies of a real turn against the
same scripted Chat Completions fixture and workspace: an uninterrupted driver
and an alternate driver that serializes and redecodes the continuation state
and provider reply at every boundary. Both use the existing
`provider.client`/`provider.wire` request and SSE decoding, the existing
`permission.rules.decide` policy check, the real `tools.read.perform` tool and
the existing `session.store` journal. The final message list, committed
history, tool receipts and usage are identical.

`tests/continuation.xsh` covers recovery boundaries in the existing store: a
committed turn reopens with exact history; a pending submission refuses resume
until `store.abort` rewinds to the last commit; an effect pending on a tool call
refuses resume until abort drops the unfinished turn.

## Alignment with xd D0-D3 (read-only)

The `xd` model (`~/repos/laputa-systems/xd/xd/model.xsh`) represents a task as
a pure reducer over serializable records: `Move` variants (`Advance`,
`Perform(operation, payload, policy, attempts, delay)`, `SleepUntil`, `Await`,
`Join`, `Finish`), a pure `transition` function, and effect `Finding` values
(`Applied`, `Rejected`, `NotApplied`, `Doubt`). XFX's continuation maps
naturally onto that shape: a provider submission or tool call is a `Perform`
intent carrying the operation and payload; its result is one of the xd
findings; `turn_pending`/`effect_pending` records correspond to a started
attempt; and `turn_committed` corresponds to the task's terminal/advanced
checkpoint. `Once`/`Keyed`/`Repeatable` policies describe which effects may
run again after doubt: read-only tools are repeatable under the same bounded
arguments; write/edit and shell effects are not replayed after doubt without
reconciliation.

No xd import, runtime dependency, consumer integration or alternate driver
implementation is added here. D4 remains gated on this contract being
independently reviewed and on X3-X5 closure.

## What D4 would use

An xd-backed driver would call `begin`/`decode`, submit `Submit` moves as xd
`Perform` effects, hand back `Reply`/`Tool` results as findings, and call
`Commit` or `Finish(stop)` to settle the durable task. Provider framing,
permission decisions, tool execution and journal validation stay in XFX; the
driver only schedules continuation steps and supplies effect results.
