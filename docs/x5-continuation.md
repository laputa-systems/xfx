# X5 continuation preparation

This note records the continuation boundaries already present after X3 and the first executable fixture for the X5 serializable round trip. It does not add a scheduler, a database, a new storage format, an alternate driver or a production `xd` dependency; XFX remains functional without `xd`.

## Phase boundaries in the current reducer

`src/turn/runtime.xsh` runs one synchronous `execute` loop over `identity.Ask`, `session.store`, permission rules and tool calls. The durable journal in `src/session/store.xsh` defines three logical phases for one turn:

1. `Ready` to `Pending` by `turn_pending` before each provider submission. The provider request is derived from the complete message list and the session's provider/model identity. No state is persisted after the provider submission except the next effect or commit record.
2. `Pending` to `Effect` by `effect_pending` before a tool can touch state, carrying the messages that name the pending calls. The call ID remains the logical operation ID; the loop refuses duplicates and unknown tools.
3. `Pending` to `Ready` by `turn_committed`, which carries the settled conversation. `store.abort` drops uncommitted submission or effect records back to the last committed prefix when a turn is cancelled, refused, timed out or reaches a token limit; a crash that leaves a pending or effect record keeps the session closed until that explicit reset.

Cancellation, permission and deadlines are inputs to these transitions, not hidden authority: ACP sessions select `ask` or `deny` in typed config, permission map entries are bound to exact tool paths, and a signal writes one cancellation marker that active turns observe. Credentials never enter the journal.

## First executable round-trip fixture

Once X3's `store.abort` is integrated, `tests/continuation.xsh` exercises the serializable journal at each boundary without a provider or a scheduler:

- a committed turn reopens with the same two-message history;
- a pending submission without a commit refuses resume, and `store.abort` returns the session to its last committed prefix before the next turn commits;
- a pending effect refuses resume, and `store.abort` discards the unfinished tool turn while retaining earlier committed history.

The fixture runs in the ordinary `make check` test set on that branch.

## Remaining X5 work

- Replace the provider and tool effect calls in the reducer with a scripted continuation step boundary so a saved intermediate state can be replayed by an alternate driver without duplicating provider, permission or tool logic.
- Prove a full serializable continuation round trip across supported phase boundaries on scripted providers and existing session recovery, including multiple tools, duplicate IDs, denied permission, cancellation and unknown outcome.
- Keep these fixtures offline and deterministic; no live dispatch, production adoption, distributed execution or route change.
