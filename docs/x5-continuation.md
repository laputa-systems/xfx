# X5 continuation preparation

This note records the continuation boundaries already present after X3 and the first executable fixture for the X5 serializable round trip. It does not add a scheduler, a database, a new storage format, an alternate driver or a production `xd` dependency; XFX remains functional without `xd`.

## Phase boundaries in the current reducer

`src/turn/runtime.xsh` runs one synchronous `execute` loop over `identity.Ask`, `session.store`, permission rules and tool calls. The durable journal in `src/session/store.xsh` defines three logical phases for one turn:

1. `Ready` to `Pending` by `turn_pending` before each provider submission. The provider request is derived from the complete message list and the session's provider/model identity. No state is persisted after the provider submission except the next effect or commit record.
2. `Pending` to `Effect` by `effect_pending` before a tool can touch state, carrying the messages that name the pending calls. The call ID remains the logical operation ID; the loop refuses duplicates and unknown tools.
3. `Pending` to `Ready` by `turn_committed`, which carries the settled conversation. `store.abort` drops uncommitted submission or effect records back to the last committed prefix when a turn is cancelled, refused, timed out or reaches a token limit; a crash that leaves a pending or effect record keeps the session closed until that explicit reset.

Cancellation, permission and deadlines are inputs to these transitions, not hidden authority: ACP sessions select `ask` or `deny` in typed config, permission map entries are bound to exact tool paths, and a signal writes one cancellation marker that active turns observe. Credentials never enter the journal.

## First executable round-trip fixture

`tests/continuation.xsh` exercises the serializable journal at each boundary without a provider or a scheduler:

- a committed turn reopens with the same two-message history;
- a pending submission without a commit refuses resume, and `store.abort` returns the session to its last committed prefix before the next turn commits;
- a pending effect refuses resume, and `store.abort` discards the unfinished tool turn while retaining earlier committed history.

The fixture runs in the ordinary test set.

## Executable continuation boundary (landed on feat/x4-tui)

- `src/turn/step.xsh` holds the typed serializable state and pure transitions; `src/turn/exec.xsh` is the sole effect executor; `src/turn/runtime.xsh` drives it for CLI, ACP and TUI without duplicating provider, permission or tool logic.
- `src/session/checkpoint.xsh` stores compact checkpoints referencing immutable content-addressed transcript entries (bounded by 64 KiB), with crash-consistent commit/abort and hash-chain verification.
- `tests/continuation-driver.xsh` covers the reducer inputs (multiple tools, duplicate IDs, denied/asked permission, cancellation, step/token limits, unknown outcomes), compact-checkpoint write amplification (42.9x less written than the X3 journal in the 18-message fixture; 497-byte checkpoint), crash consistency, interrupted provider requests, pending human approvals and an alternate driver matching an uninterrupted real turn.
- See `docs/continuation-contract.md` for the contract, measurements and xd D0–D3 alignment. No live dispatch, production adoption, distributed execution or route change.
