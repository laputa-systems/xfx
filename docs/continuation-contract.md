# Durable-readiness: turn continuation contract

XFX keeps one turn loop in `src/turn/runtime.xsh` and expresses its state as a
typed, serializable value in `src/turn/step.xsh`. `src/turn/exec.xsh` is the
only executor of the reducer's effects: it sends provider requests through
`src/provider/client.xsh`, checks tools through `permission.rules`, runs
`tools.read`/`tools.edit`/`tools.shell` and MCP children, and reports typed
findings. An alternate driver schedules steps and supplies results; it never
rebuilds requests, permissions or tool logic. No `xd` dependency is present.

## Serializable state and explicit transitions

`step.State` is a versioned JSON record: config identity (session, workspace,
provider, route, url, model, effort, timeout, step budget, interactive mode,
system context, tools, policy, rules and extra MCP tool schemas), messages,
call receipts, seen call ids, pending tool calls, step index, usage, phase,
stop, cancelled flag and pending permission id/decision. `step.encode` and
`step.decode` round-trip it.

`step.advance(state)` runs internal decisions until the next external input:
`Submit(effect)`, `Permission(request)`, `Tool(effect)` or `Finish(outcome)`.
Each effect has an operation id, a stable key (session, operation, id and
payload digest) and a replay class: `Repeatable` for reads, denied/invalid
calls and idempotent actions; `Once` for provider submissions and allowed
edit/shell/MCP calls. `step.resolve_permission(state, id, decision)`,
`step.settle(state, effect_id, finding)` and `step.cancel(state)` fold the
next input. Findings are `Applied(value)`, `Rejected(note)`,
`NotApplied(note)` and `Doubt(note)`; a doubt on any effect fails closed and
never replays it blindly.

`Permission(request)` is an explicit input for an `ask` rule; the request
carries the call id, key, path, raw input, tool name/kind and options. It is
persisted in the checkpoint (pending permission id) so a human or xd signal
can decide it after a restart. Non-interactive runs normalize `ask`, `stop`
and `cancel` rules to deny.

## Compact checkpoints

`src/session/checkpoint.xsh` implements the durable boundary. Conversation
messages live in immutable, content-addressed transcript entries:
`sessions/v2/<id>/transcript/<sha256>.json`, each `{v, seq, prev, message}`
chained by hash. A checkpoint in `sessions/v2/<id>/checkpoint.json` stores
only compact state: config digest (config JSON is a content-addressed blob),
`committed_count`/`committed_head`, `count`/`head`, phase, pending marker,
step/usage counters, pending-call start index, seen call ids, stop, cancelled,
permission fields, text digest (when a limited reply has text outside
messages) and compact per-call status flags. It never embeds messages or
pending argument payloads; encoding fails closed above 64 KiB (`MAX_CHECKPOINT`).

`save(state, "turn_pending")` is the boundary before a provider submission and
`save(state, "effect_pending")` the boundary before a tool call. The state
carries an `inflight` effect id while a submission or tool effect is started;
the checkpoint persists it, and `advance` fails closed on a restored state
with a non-null `inflight`, so a crashed `Once`/`Keyed` effect cannot be
blindly replayed: the driver must supply a settlement/reconciliation finding
or abort. Each save writes only the newly appended message entries, then
atomically writes the checkpoint. `commit` writes the final entries and moves the committed prefix to
the transcript head; `abort` restores the checkpoint to the committed prefix
without rewriting entries. `load(..., allow_pending: false)` mirrors X3
recovery: a pending or effect checkpoint keeps the session closed until an
explicit `abort`; `load(..., true)` plus `restore` reconstructs the pending
state for a durable driver. Call receipts, pending calls and status flags are
reconstructed only from the uncommitted turn (`messages[committed_count..]`):
all assistant tool calls in that turn are listed in order and the compact
`pending_start` (the number of calls already settled, `state.calls.len()`)
selects the remaining pending calls, so a multi-round turn or a session whose
committed history already contains tool results restores a later pending turn
correctly. Loading verifies every entry hash, the hash
chain and the committed prefix, and fails on a corrupt/torn checkpoint or
entry.
Orphan transcript entries written before a crash are ignored by the
checkpointed head and cannot corrupt a new turn.

## Measured write amplification

`tests/continuation-driver.xsh::continuation_compact_checkpoint_write_amplification`
runs an 18-message, 8-tool-call turn (8 tool results of 4 KB each) through the
compact store and through the X3 full-message journal (`session.store`) over
the same snapshots, then compares bytes written (the journal rewrites the
whole log on every append; bytes written are the sum of log lengths).

Measured on this checkout: compact store wrote **44,366 bytes** total (18
immutable entries, plus 18 checkpoint writes: 17 boundary saves and one
commit, each under 1 KiB) while the X3 journal wrote **1,903,805 bytes**
(final log 306,501 bytes). That is **42.9× less** write volume for the same
conversation, with a checkpoint of **497 bytes** (well under the 64 KiB
limit). The fixture asserts compact writes are
less than half the journal writes, entries written equals messages, loaded
messages equal the in-memory state and the checkpoint round-trips under the
limit.

## Crash consistency and supported scenarios

The checkpoint fixture and the alternate-driver fixture cover:

- crash after transcript entries but before checkpoint write: the old
  checkpoint wins, orphan entries are ignored, and the turn can be aborted and
  replaced by a new turn;
- crash after an effect checkpoint (provider request in flight): normal resume
  refuses `pending session state`, `restore` exposes the pending call, and
  `abort` returns to the last committed prefix without replaying the tool or
  resubmitting the provider request;
- interrupted provider request (server closes mid-stream): the executor
  returns an error; the driver maps cancellation to `Finish(Cancelled)` and
  aborts the pending checkpoint; an unknown provider outcome (`Doubt`) fails
  closed and is never retried automatically;
- unknown tool outcome: settling an effect with `Doubt` fails closed; a
  restored in-flight effect refuses `advance` (replay) until settled or
  aborted, and abort resets the session;
- read denial: a denied read passes an empty permission scope to
  `read.perform`, so argument validation errors still match the tool contract
  while the file is never read, even when the config rules are permissive;
  a pending permission request also blocks `settle` so an approval cannot be
  bypassed by supplying a tool result directly, and `save`/`commit` refuse a
  config that does not match the checkpoint's config digest;
- malformed JSON arguments return the same `invalid_json` messages as the
  existing edit and shell tools;
- pending human approval: a checkpoint persisted while waiting on an `ask`
  rule restores the same `PermissionRequest` id; an explicit allow/deny
  decision resolves it and the turn continues; cancel/stop resolve to
  `Cancelled`/`Refused`;
- cancellation: `step.cancel` and permission cancellation produce
  `Finish(Cancelled)`, abort pending state, and leave committed history intact;
- multiple tools, duplicate call ids (refused), token/step limits, refusal,
  rejected findings and state JSON round-trips.

The existing X3 fixtures (`tests/continuation.xsh`) also cover the frozen
full-message journal boundaries.

## Alternate-driver evidence

`tests/continuation-driver.xsh::continuation_alternate_driver_matches_uninterrupted`
runs two copies of a real turn against a scripted loopback Chat Completions
provider: one uninterrupted with per-step state JSON round-trips, one through
the compact checkpoint store with state/reply/finding round-trips at every
boundary. Both use `turn.exec`, `provider.client`/`wire`,
`permission.rules`, real tools and the checkpoint store; their messages,
committed history, tool receipts and usage are identical. The second driver's
checkpoint never exceeds 64 KiB.

## Alignment with xd D0–D3 (read-only)

The `xd` model (`~/repos/laputa-systems/xd/xd/model.xsh`) is a pure reducer:
`Move` (`Advance`, `Perform(operation, payload, policy, attempts, delay)`,
`SleepUntil`, `Await`, `Join`, `Finish`), `Step = children + Move`, `Finding`
(`Applied`, `Rejected`, `NotApplied`, `Doubt`) and policies
`Once`/`Keyed`/`Repeatable`. XFX's continuation maps onto that shape: a
provider submit or tool call is a `Perform` intent with a stable key and replay
class; `turn_pending`/`effect_pending` checkpoints correspond to a started
attempt; `turn_committed` corresponds to a settled checkpoint; findings are
reported back without duplicating provider, permission or tool semantics.
`step.State` carries no host handles or credentials. Its serialized config
identity includes the workspace path, loopback URL, model/provider pins,
tool list and permission policy, all trusted settings rather than model- or
workspace-supplied values. `checkpoint.json` stores only hashes, counters,
ids and compact flags (messages, arguments and reply text live in
content-addressed transcripts/blobs), so no credentials or handles appear
there either. No xd import, runtime dependency, consumer integration or
alternate xd driver is added here; D4 remains gated on independent review and
X3–X5 closure.
