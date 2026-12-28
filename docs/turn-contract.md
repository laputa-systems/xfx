# Turn state and effect contract

XFX has one synchronous turn loop in `src/turn/runtime.xsh`. CLI and ACP call the same `execute` function with the same `identity.Ask`, journal store, permission rules and tool implementations. The loop is the current reducer: it keeps the conversation messages, step index, accumulated input/output tokens, tool call receipts, seen call IDs and session identity in explicit local variables and returns one typed `Outcome` (`stop`, `text`, `inputs`, `outputs`, `calls`, `steps`, `session`). Presentation hooks only emit progress events, request permission and observe cancellation; they do not hold a second conversation state.

A turn has four observable effect boundaries:

1. **Submission**: `store.pending` records `turn_pending` with the complete message list before every provider submission. No journal update happens after an uncertain provider submission except the subsequent effect or commit record, or the explicit abort reset below when the live driver stops the turn.
2. **Authorization**: each tool call resolves permission from trusted settings and the typed call arguments. ACP also asks the client only when the configured rule is `ask` and the session mode is `ask`; `allow_always`, `reject_always`, unknown modes, noninteractive clients and errors deny or stop. A permission denial never becomes approval.
3. **Effect**: before a tool can touch state, `store.effect` records `effect_pending` with the messages that name the pending calls. The loop refuses duplicate call IDs, rejects unknown tools, bounds read arguments and output. An interrupted process leaves `effect_pending` in the log and reopens fail-closed, treating the outcome as unknown rather than replayable; a live driver that observes cancellation or refusal resets its uncommitted records to the last commit. Cancellation is checked before submission, while a provider response is blocked, and before and after each tool.
4. **Result**: a completed reply appends the assistant message and `store.finish` records `turn_committed` atomically. A cancelled, refused, deadline or `max_tokens` turn uses `store.abort` to remove uncommitted records so the next resume starts from the last committed conversation. Stop reasons map one-to-one to ACP `stopReason` values (`end_turn`, `cancelled`, `refusal`, `max_turn_requests`, `max_tokens`).

The durable representation stays `sessions/v2/<id>/log.jsonl`, validated by `src/session/store.xsh`: `session_created`, `turn_pending`, `effect_pending`, `turn_committed`, plus `turn_compacted` between committed turns, appended by automatic pre-submission compaction or the TUI `/compact` command (see [docs/compaction.md](compaction.md)). A reopened log with a pending or effect record fails closed, so a crash or unknown outcome cannot replay an external effect. Only an explicit `store.abort` from a live driver that knows the turn stopped rewrites the log back to its committed prefix (preserving committed compaction records), and it refuses to guess when the log is torn or malformed. The records carry the messages, sequence, turn number and timestamp already required by recovery; they carry no credentials, handles or authority of their own.

## Interrupted and resumed traces

Fixture traces compare uninterrupted and interrupted paths on the same deterministic provider and workspace:

| Behavior | Uninterrupted fixture | Interrupted or resumed fixture |
| --- | --- | --- |
| Conversation resume | `sessions:restart` submits the prior user/assistant history and commits the next turn | `sessions:crash-before-submit` leaves `turn_pending` and refuses replay until the turn is reset |
| Effect boundary | `tools:read-only` and denial fixtures record the tool result once | `sessions:crash-after-effect` leaves `effect_pending`; `turn:unknown-effect-no-replay` refuses to replay |
| ACP cancellation | `acp:end-turn` commits `end_turn` | `acp:cancel` and `acp:cancelled` end `cancelled` without a committed turn; `usr-acp:worktree` resumes the same native session afterward |
| ACP process signal | EOF ends the server without cancelling a settled turn | SIGHUP, SIGINT, SIGQUIT or SIGTERM sets the cancellation marker, lets active turns discard uncommitted records, removes them from the journal, prints one interruption notice, then dies by the signal |
| Limits and refusal | `acp:max-turn-requests`, `acp:max-tokens`, `acp:refused` return the typed stop with usage | `usr-acp:termination` verifies cancellation; `usr-acp:orphan-check` treats unverified termination or a live orphan as unknown |
| Permission | `acp:permission` waits for an explicit `allow_once` | `usr-acp:scope` and `usr-acp:denied-child` deny without approval; `acp:cancelled` aborts a pending request |

No deeper step/reduce extraction was needed for X3: ACP reuses `execute` and the existing journal, and changing the synchronous driver would risk the frozen 65-case CLI contracts without a consumer requirement. The serializable continuation round trip and alternate effect driver remain X5 work under the roadmap's future durability boundary; XFX has no scheduler, database, new storage format or durable dependency now.
