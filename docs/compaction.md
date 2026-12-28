# Session compaction

XFX compacts a committed session in place: the effective history sent to the provider shrinks to one summary context message plus any messages kept after the summarized prefix, while the durable log `sessions/v2/<id>/log.jsonl` keeps the original committed records for audit and observation. Compaction is a producer feature of the shared session store and turn runtime; the current trigger is the TUI `/compact` command.

## Durable record

A compaction appends one v1 journal record, `turn_compacted`, only while the session is settled (`phase == Ready`) between committed turns. It is refused during a pending turn or tool effect (`cannot compact a pending session`), when there is no committed history (`nothing to compact`), for an empty summary, or for a count outside `1..history.len()`.

```json
{"v":1,"seq":6,"ts":1766960000000,"kind":"turn_compacted","summarized":4,"through_seq":5,"summary":"...","model":"local-model","provider":"omlx","usage":[{"purpose":"compaction","model":"local-model", "prompt_tokens":20, "output_tokens":5, "...":"..."}]}
```

- `summarized`: how many leading effective history messages the summary replaces.
- `through_seq`: the log `seq` that was current when compaction was recorded (the last committed turn/compaction point covered).
- `summary`: the non-empty summary text.
- `model`, `provider`: identity of the summarizing request.
- `usage`: one usage row in the v1 shape with `purpose: "compaction"` (token fields are the provider's reported counts; unreported fields stay null and listed in `unknown`, as for primary rows).
- `ts` is the compaction timestamp (epoch milliseconds).

The reader validates the record and fails closed on a malformed or out-of-range compaction record. Logs without `turn_compacted` behave exactly as before; the `Entry`/`Phase` transition only permits compaction while settled. `store.abort` preserves compaction records because they advance the committed prefix: aborting a later interrupted turn leaves the compaction in place.

## Effective history

`store.history` and `store.committed` reconstruct the effective history while scanning the log:

- a `turn_committed` record makes its `messages` the effective history;
- a `turn_compacted` record replaces the first `summarized` messages with the synthetic user context message `Conversation summary (compacted context):\n<summary>` and keeps the trailing effective messages after that prefix;
- pending, effect and interrupted records do not change the effective history.

The original committed messages remain in the earlier `turn_committed` records. A turn after compaction receives only the effective history plus its new prompt; its `turn_committed` record stores the already-compacted message list. Every resume path reads this same projection: headless `ask --resume`, `tui --resume <id>`, and ACP `session/resume` (which recovers interrupted pending turns before reloading history). `store.committed` sums `prompt_tokens`/`output_tokens` from both turn commits and compaction rows, so the TUI footer and resumed usage totals count summarization.

## Trigger and summarizing request

The TUI composer intercepts `/compact` before skill resolution (`explicit_prompt` still resolves `/skill-name` for other names). `/compact <instructions>` appends the trimmed tail as `Additional instructions: ...` to the summarization prompt. Compaction runs only when no turn is active and the session has committed history; otherwise the TUI shows `cannot compact while a turn is running` or `nothing to compact`.

The summarizing request uses the configured provider, route, model, effort, endpoint and auth path through the same `provider.client.request`/`exchange_request` path as turns (loopback providers and the subscription broker path work unchanged), with `mode: .Interactive`, no tool schemas, and an empty system context. Its single user message contains the instruction `Summarize the conversation so far for continuing the work. Capture decisions, files, open tasks, facts, constraints and open questions. Respond with plain text only.`, optional user instructions, and the serialized effective transcript labeled by role (assistant tool calls appear as `ASSISTANT TOOL CALL: <name> <arguments>`). The reply must have no tool calls, must not be limited, must be non-empty, and is bounded to 32768 bytes; a failed request or reply leaves the log unchanged. The compaction worker holds the same `writer-<id>.lock` as turns across read, request and append.

## TUI display

While the request is in flight the transcript shows `~ compacting conversation`. After success the transcript gains the marker `~ compacted N messages into a summary; conversation continues`, the footer usage adds the summarizing request's tokens, and the status returns to `ready`. The summary text itself is not echoed into the live transcript; on `tui --resume <id>` the restored history shows the summary context message lines like other stored user messages. `MAX_TRANSCRIPT = 2000` bounds the on-screen transcript only; the compacted history sent upstream is just the summary context plus messages after the compaction point, so requests after `/compact` are strictly smaller than before it.

## Observation

`xfx observe --json` (legacy `log.jsonl` provenance) projects compaction additively within `session.observe/v1`: `entries` retains the original committed messages, adds a `kind: "compaction"` marker entry (`compacted N messages into a summary`, origin `system`) followed by a `kind: "summary"` entry (bounded summary text, origin `model`) at the compaction point, and continues with post-compaction messages. `usage` includes the summarizing row with `purpose: "compaction"`. In-place compaction keeps the session id and `lineage.relation: null`; the contract's `lineage.relation: "compaction"` value is for a producer that forks a new session.

## Limits and recorded gaps

- **No automatic trigger.** There is no `compaction.threshold_tokens`-style settings switch or token-estimate heuristic; compaction happens only through explicit TUI `/compact`. Existing sessions and tests are unaffected by automatic behavior.
- **TUI only command surface.** There is no CLI `/compact` subcommand and compaction is not wired into ACP's session flow; sessions compacted in the TUI or store are respected by `ask --resume`, `tui --resume` and ACP `session/resume`.
- **Serialized transcript.** The summarizer receives plain-text role-labeled messages, not native provider tool-call/tool-result items, and no tool schemas; very large histories are bounded only by the configured provider context/window and error handling, not by a local truncation heuristic.
- **Summary bound.** Summaries over 32768 bytes are refused rather than truncated; the log still has the 524288-byte `MAX_LOG` bound shared with all other records.
- **Cancellation.** TUI Ctrl-C writes the cancel marker watched by the provider stream; an in-flight connect is bounded by the configured profile timeout (`deadline_ms`, default one hour for TUI) like a turn.

## Tests

- `tests/compaction.xsh` — store projection and totals, tail retention, refused cases, malformed-record fail-closed, legacy observation entries/usage, and screen marker state.
- `tests/tui-compaction.xsh::tui_compaction_command_compacts_history_and_resumes` — real PTY TUI session with two turns, `/compact`, scripted loopback summarization, a post-compaction request carrying only `[system, summary context, prompt]` with pre-compaction text absent and a smaller body, log and `xfx observe --json` checks, then `ask --resume` and `tui --resume` launches against the same session.
