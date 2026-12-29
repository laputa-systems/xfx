# Session compaction

XFX compacts a committed session in place: the effective history sent to the provider shrinks to one summary context message plus any messages kept after the summarized prefix, while the durable journal under `sessions/v2/<id>/` keeps the original committed records for audit and observation. Compaction is a producer feature of the shared session store and turn runtime. It runs automatically before a saved turn submission when a threshold is exceeded, and can also be invoked manually from the TUI with `/compact`. The journal itself is segmented so its lifetime is unbounded: the active `log.jsonl` stays within `MAX_LOG` and rolls into immutable sealed segments ([docs/journal.md](journal.md)).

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

The reader validates the record and fails closed on a malformed or out-of-range compaction record; a log may carry several `turn_compacted` records (automatic compaction repeats across a session) and they are applied in order. Logs without `turn_compacted` behave exactly as before; the `Entry`/`Phase` transition only permits compaction while settled. `store.abort` preserves compaction records because they advance the committed prefix: aborting a later interrupted turn leaves the compaction in place.

## Effective history

`store.history` and `store.committed` reconstruct the effective history while scanning the log:

- a `turn_committed` record makes its `messages` the effective history;
- a `turn_compacted` record replaces the first `summarized` messages with the synthetic user context message `Conversation summary (compacted context):\n<summary>` and keeps the trailing effective messages after that prefix;
- pending, effect and interrupted records do not change the effective history.

The original committed messages remain in the earlier `turn_committed` records. A turn after compaction receives only the effective history plus its new prompt; its `turn_committed` record stores the already-compacted message list. Every resume path reads this same projection: headless `ask --resume`, `tui --resume <id>`, and ACP `session/resume` (which recovers interrupted pending turns before reloading history). `store.committed` sums `prompt_tokens`/`output_tokens` from both turn commits and compaction rows, so the TUI footer and resumed usage totals count summarization.

## Settings

`settings.json` accepts an optional `compaction` object:

```json
{"compaction": {"auto": true, "threshold_tokens": 60000, "threshold_bytes": 393216}}
```

- `auto` (bool, default `true`): automatic compaction is on when the block, or any field, is omitted. Set `false` to keep compaction manual (`/compact` still works).
- `threshold_tokens` (int `1..10000000`, optional): estimated prompt size at which a turn compacts. When omitted, it defaults to three quarters of `providers.<provider>.model_metadata.<model>.context_window` when the selected connection carries that metadata; otherwise there is no token trigger. The estimate is the serialized effective history, system context and new prompt in bytes divided by four (a heuristic, not a tokenizer).
- `threshold_bytes` (int `1..524288`, optional, default `393216` = three quarters of `MAX_LOG`): the projected active-segment size after the next submission at which a turn compacts. The hard trigger is independent of this setting: when the projected submission would exceed the 524288-byte `MAX_LOG`, automatic compaction still runs first. A settled session whose active segment is full rolls into a sealed segment and continues in a fresh one ([docs/journal.md](journal.md)); rolling bounds each file, not the session's lifetime.

Unknown keys, non-bool `auto`, out-of-range or non-integer thresholds, and a non-object `compaction` block are refused at settings parse with `invalid compaction ...` / `unknown compaction setting` (exit 2). `xfx settings generate` does not emit a `compaction` block; the defaults apply.

## Automatic trigger

Automatic compaction lives in the shared turn loop (`runtime.execute`) before the turn's provider submission, for saved sessions (`state != null`) with a settled session and non-empty committed history. TUI turns (`session_turn`), headless `ask` including `ask --resume` (`run_turn`), ACP `session/prompt` (`session_turn`), and subagent child turns all run through `execute`, so one implementation covers every surface; `ask --no-save` has no journal and never compacts.

Before each submission the loop projects the active segment size with `store.project_submit` (current active-segment bytes plus the encoded `turn_pending` record for the effective history and prompt) and estimates prompt tokens. It compacts when the projection exceeds `threshold_bytes` or `MAX_LOG`, or when the token estimate reaches `threshold_tokens`. Because compaction is decided and appended while the session is still settled, the following `turn_pending` and `turn_committed` records contain the compacted message list, and a compaction record that no longer fits the active segment rolls the segment before it is appended. A journal near the 512 KiB limit therefore compacts before an append could fail closed with `session log exceeds limit`.

Each round summarizes the entire effective history, so one round normally leaves `[summary context]`. If the session is still above the token threshold after a round, the loop requests another round (at most three) with a tighter summary bound derived from `threshold_tokens` (`threshold_tokens * 4 - system bytes - prompt bytes - SUMMARY_PREFIX - 64`, clamped to `256..32768`), telling the model `Keep the summary under N bytes.`; the loop stops when the tighter bound would fall below 256 bytes or no longer shrinks, or when a reply misses the tighter target (the previous summary stays). After the loop the hard journal check uses `store.project_turn`, the bytes a fresh active segment needs for the turn: continuation header, `turn_pending` record and room for a `turn_committed` record at least as large as the submission. If that exceeds `MAX_LOG` the turn fails with `session log exceeds limit` before submission, because not even a roll can hold the turn; if only the heuristic token estimate stays high while the append fits, the turn proceeds.

The summarizing request uses the configured provider, route, model, effort, endpoint and auth path through the same `provider.client.request`/`exchange_request` path as turns, with no tool schemas and an empty system context. It never emits turn events as a turn (no `turn_start`, tool or message events); on success the TUI folds a `compacted` event into a `~ compacted N message(s) into a summary; conversation continues` transcript notice. A cancelled or killed summarizer appends no record.

Summarizer failures fail the turn with a clear error and leave the log unchanged: provider exchange errors (`automatic compaction failed` in the headless diagnostic), tool calls in the reply (`compaction reply had tool calls`), a limited reply (`compaction reply incomplete`), an empty reply (`compaction reply was empty`), or a summary over `MAX_SUMMARY_BYTES` (`compaction summary too large`). An automatic compaction records its usage in the `turn_compacted` row and adds the same summarizing tokens to the turn's `Outcome` inputs/outputs, so the headless `--json` receipt, ACP `prompt` usage and live TUI footer match the totals `store.committed` reports after resume.

## Bounded summarizing requests

Both the transcript input and the summary output are bounded. The transcript serializes the effective history as role-labeled text (assistant tool calls appear as `ASSISTANT TOOL CALL: <name> <arguments>`); when it exceeds `MAX_TRANSCRIPT_BYTES` (65536 bytes), the prompt keeps the first 16384 bytes and the tail up to the bound, joined by `[... N transcript bytes omitted ...]`, so a near-512 KiB journal never sends an unbounded request. The fixed instruction is `Summarize the conversation so far for continuing the work. Capture decisions, files, open tasks, facts, constraints and open questions. Respond with plain text only.`, followed by optional additional instructions (manual `/compact <instructions>`), an optional tighter bound line, and the bounded transcript. The reply must have no tool calls, must not be limited, must be non-empty, and is bounded to `MAX_SUMMARY_BYTES` (32768 bytes); a larger summary is refused, never truncated. The compaction holds the session's `writer-<id>.lock` across read, request and append for manual compaction; automatic compaction runs inside the turn that already holds that lock.

## Manual `/compact`

The TUI composer intercepts `/compact` before skill resolution (`explicit_prompt` still resolves `/skill-name` for other names). `/compact <instructions>` appends the trimmed tail as `Additional instructions: ...` to the summarization prompt. Compaction runs only when no turn is active and the session has committed history; otherwise the TUI shows `cannot compact while a turn is running` or `nothing to compact`. Manual compaction uses the same bounded summarizer request and summary bound as automatic compaction. There is no CLI `/compact` subcommand.

## TUI display

While a manual compaction request is in flight the transcript shows `~ compacting conversation`. After success the transcript gains the marker `~ compacted N messages into a summary; conversation continues`, the footer usage adds the summarizing request's tokens, and the status returns to `ready`. Automatic compaction during a turn adds the same `~ compacted N messages into a summary; conversation continues` notice per round and folds its usage into that turn's settled usage. The summary text itself is not echoed into the live transcript; on `tui --resume <id>` the restored history shows the summary context message lines like other stored user messages. `MAX_TRANSCRIPT = 2000` bounds the on-screen transcript only; the compacted history sent upstream is just the summary context plus messages after the compaction point, so requests after compaction are strictly smaller than before it.

## Crash safety

Compaction records and turn records are each written by atomic replacement of the active segment; a sealed segment is never rewritten. A summarizer interrupted mid-request (kill or cancel) writes nothing, so the journal still ends at the previous committed record. A crash after the `turn_compacted` append and before the next `turn_pending` leaves the session settled with the compacted effective history; `ask --resume`, `tui --resume <id>` and ACP `session/resume` all continue from it. A crash after `turn_pending` follows the existing pending-journal contract: ACP `session/resume` appends one `turn_interrupted` record and resumes from the committed compacted prefix, while headless `ask --resume` and `tui --resume` refuse the pending journal. A crash during a roll leaves either the previous single active segment or valid sealed segments plus the continuation header; both read as the settled committed history and heal on the next write (windows in [docs/journal.md](journal.md)). Repeated compaction keeps the active segment and its projection under `MAX_LOG`; when a record no longer fits, the settled session rolls instead of failing closed.

## Observation

`xfx observe --json` (legacy `log.jsonl` provenance) projects compaction additively within `session.observe/v1`: `entries` retains the original committed messages, adds a `kind: "compaction"` marker entry (`compacted N messages into a summary`, origin `system`) followed by a `kind: "summary"` entry (bounded summary text, origin `model`) at each compaction point, and continues with post-compaction messages. Sealed segments are replayed in order with the active segment, so a rolled session projects the same document over its whole history. `usage` includes each summarizing row with `purpose: "compaction"`; primary turn rows keep `purpose: "primary"`, and no `auxiliary` purpose is emitted by the current runtime. In-place compaction keeps the session id and `lineage.relation: null`; the contract's `lineage.relation: "compaction"` value is for a producer that forks a new session.

## Limits and recorded gaps

- **Heuristic token estimate.** Trigger and tighter-bound decisions estimate tokens as bytes divided by four; there is no model tokenizer. The journal-size trigger is exact (it uses the encoded pending record) and the hard `MAX_LOG` projection check is authoritative.
- **Manual compaction is TUI only.** There is no CLI `/compact` subcommand or ACP command; automatic compaction covers TUI, headless and ACP turns.
- **Serialized transcript.** The summarizer receives plain-text role-labeled messages, not native provider tool-call/tool-result items, and no tool schemas; input is bounded by keeping a head and tail with an elision marker rather than semantic selection.
- **Summary bound.** Summaries over 32768 bytes are refused rather than truncated; each journal segment has the 524288-byte `MAX_LOG` bound shared with all other records and one turn's pending plus committed records must fit one segment.
- **Journal read cost.** Reads replay every sealed segment; there is no index or sidecar state, so resume, inspection and observation cost grows with the session's total journal size while its lifetime is unbounded ([docs/journal.md](journal.md)).
- **Cancellation.** TUI Ctrl-C writes the cancel marker watched by the provider stream; an in-flight connect is bounded by the configured profile timeout (`deadline_ms`, default one hour for TUI) like a turn.

## Tests

- `tests/compaction.xsh` — store projection and totals, tail retention, refused cases, malformed-record fail-closed, legacy observation entries/usage, and screen marker state.
- `tests/tui-compaction.xsh::tui_compaction_command_compacts_history_and_resumes` — real PTY TUI session with two turns, `/compact`, scripted loopback summarization, a post-compaction request carrying only `[system, summary context, prompt]` with pre-compaction text absent and a smaller body, log and `xfx observe --json` checks, then `ask --resume` and `tui --resume` launches against the same session.
- `tests/auto-compaction.xsh` — settings validation and defaults, default-on trigger from `model_metadata.context_window`, `auto: false`, approaching `MAX_LOG` (automatic compaction commits while disabled append fails closed with `session log exceeds limit`), repeated compaction in one submission with a tighter bound, grow/compact/grow/resume cycles with multiple `turn_compacted` records, empty/oversized/HTTP-error summarizer replies, kill -9 mid-summarizer, resume from a compaction-only record, and usage totals/order projection.
- `tests/auto-compaction-surfaces.xsh::auto_compaction_fires_in_an_acp_session_prompt` — ACP `session/resume` + `session/prompt` triggers automatic compaction, the post-compaction request carries `[system, summary context, prompt]`, usage includes summarization, and observation shows the `compaction` row.
- `tests/auto-compaction-surfaces.xsh::auto_compaction_fires_in_the_tui_without_the_compact_command` — real PTY `tui --resume` triggers automatic compaction on a prompt, shows the `~ compacted 4 messages...` notice and combined footer usage, and the log/observation record the compaction.
- `tests/auto-compaction-surfaces.xsh::auto_compaction_compaction_only_session_resumes_in_tui_and_acp` — a session whose log ends at `turn_compacted` (the crash window before the pending append) launches in a real PTY `tui --resume` with the restored summary context and usage, then ACP `session/resume` + `session/prompt` continues from the summary context and commits.
- `tests/journal-segments.xsh` — segmented journal rolls, identity and sequence continuity across segments, a multi-megabyte history (48 turns of 128 KiB messages, 12 MB of journal, 23 sealed segments), compaction across segment boundaries and rolling before a compaction record, crash windows at roll time, fail-closed gaps/corruption/oversize, and observe/inspect/navigation over rolled sessions.
- `tests/journal-segments-surfaces.xsh` — `ask --resume` rolling mid-life, ACP `session/resume` recovering a pending turn in the newest segment, and a real PTY `tui --resume` restoring and continuing a rolled session.
