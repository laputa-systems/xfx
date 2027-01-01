# Session observation interface v1

XFX is the producer of a typed, versioned, read-only view of a session for consumer tooling (usr `session-inspect`, `audit-jstack`, `resume-session`, `session-handoff`, `cleanup-sessions`, `usage`). The view is a JSON document emitted by one read-only command:

```
xfx [--profile NAME] observe [--json] [--store DIR] [--xd-store PATH] [--session ID]
```

In v1 this is a contract document and the command surface; consumers may still read the documented files directly because the emitted document is a pure projection of them.

## Compatibility rules

- Top-level `schema` is `"session.observe/v1"` and `version` is `1`. A consumer refuses an unknown major version and ignores fields it does not know.
- Every record is additive within v1: no field is removed or changes type without a new major.
- A value that is unknown, absent, or not recorded is explicitly `null` (or the string `"unknown"` where a field is a required label); it is never reported as `0`.
- Every timestamp (`session.created_at`, `session.updated_at`, entry, usage, skill, lifecycle and xd `waiting.deadline`) is epoch milliseconds as an integer, or `null` when not recorded. Compact-store `session.updated_at` converts the directory modification time from seconds to milliseconds; legacy in-log `ts` values are already milliseconds.
- The view never contains credentials, API keys, authorization headers, or raw provider payloads. Text is bounded to the recorded extent or reduced to a digest; bodies missing from the store stay missing.
- Reading is read-only: no file is created, locked for writing, or repaired.

## Sources and provenance

- `xfx`: the compact checkpoint store `sessions/v2/<id>/` in `$XFX_STATE_HOME` (`~/.local/state/xfx`), with `checkpoint.json`, `transcript/` entries, `blobs/`, `request.json`, `outcome.json` and `effect-<turn>-<key>.json`.
- `legacy`: the FX-compatible `sessions/v2/<id>/log.jsonl` under `$FX_HOME` (`~/.fx`), read when no compact store exists for the session. A rolled journal ([docs/journal.md](journal.md)) is read as one stream: the immutable `segments/NNNNNN.jsonl` files in order followed by the active `log.jsonl`.
- `xd`: an xd task/effect store inspected beside the XFX store; it contributes only the `xd` array and never changes conversation records.

`store_root` names the directory the records came from, and each top-level section carries `provenance` so a consumer can tell migrated FX-compatible files from XFX-native checkpoints.

## Document shape

```json
{
  "schema": "session.observe/v1",
  "version": 1,
  "session": {
    "id": "32-hex",
    "store_root": "/abs/path",
    "provenance": "xfx",
    "workspace": {"cwd": "/abs/resolved", "worktree": null},
    "lineage": {"parent_id": null, "relation": null, "resumed_from": null},
    "producer": {"harness": "xfx", "version": "0.0.21"},
    "created_at": null,
    "updated_at": null
  },
  "entries": [],
  "usage": [],
  "tool_calls": [],
  "skills": [],
  "lifecycle": [],
  "xd": []
}
```

### `session`

- `id`: stable 32-hex session id, identical across migration and resume.
- `workspace.cwd`: resolved absolute workspace path. `workspace.worktree`: worktree root or `null`.
- `lineage.parent_id`: parent session id from the child record (`sessions/v2/<id>/child.json`) for subagents or `null`; `lineage.relation`: `"subagent"`, `"compaction"`, or `null`; `lineage.resumed_from`: prior session id or `null`.
- `producer`: `{"harness": "xfx" | "xd", "version": "<harness version>"}`.

### `entries` — ordered conversation records

```json
{"turn_id": 1, "index": 0, "role": "user", "kind": "message", "text": "...", "text_digest": "sha256", "truncated": false, "timestamp": null, "committed": true, "origin": "model"}
```

- `role`: `"user"`, `"assistant"`, `"tool"`, `"system"`, or `null`.
- `kind`: `"message"`, `"tool_call"`, `"tool_result"`, `"summary"`, `"system"`, or `"compaction"`.
- `text`: bounded text, or `null` when only the digest or extent is stored. `text_digest`: SHA-256 hex or `null`. `truncated`: `true` when `text` is an extent of a larger stored value.
- `tool`, `call_id`, `status`: present on tool call/result records, otherwise `null`.
- `origin`: `"model"`, `"script"` (Code Mode), `"system"`, or `null`.
- `committed`: `true` for the committed conversation prefix; `false` for an uncommitted, abandoned, or interrupted turn.
- Legacy logs with `turn_compacted` records (see [docs/compaction.md](compaction.md)) keep the original committed messages in `entries`, add a `kind: "compaction"` entry (`compacted N messages into a summary`, origin `"system"`) followed by a `kind: "summary"` entry (bounded summary text, origin `"model"`) at the compaction point, and continue with post-compaction messages. Their `usage` includes the summarizing request row with `purpose: "compaction"`. In-place compaction keeps the session id and `lineage.relation: null`; `lineage.relation: "compaction"` is reserved for a producer that forks a new session. A rolled journal projects the same document over all segments in order; `session.created_at` is the first segment's header timestamp and `session.updated_at` is the last record's timestamp.

### `usage` — model requests

```json
{"request_id": "...", "model": "...", "model_observed": "...", "effort": "low", "effort_observed": null, "purpose": "primary", "turn_id": 1, "timestamp": null, "input_tokens": 8, "prompt_tokens": 20, "output_tokens": 3, "reasoning_tokens": null, "cache_read_tokens": 12, "cache_write_tokens": null, "cache_epoch": "e1-0123456789ab", "prefix_hash": "0123456789ab...", "status": "completed", "unknown": ["cache_write_tokens", "reasoning_tokens", "effort_observed"]}
```

- `purpose`: `"primary"`, `"auxiliary"`, `"compaction"`, `"aborted"`, or `"interrupted"`. Requests whose response was never folded into the conversation still appear, so audit totals include aborted work. Current emitters produce `primary` turn rows and `compaction` summarizing rows (manual or automatic); no `auxiliary` rows are emitted today. Totals over `usage` sum primary and compaction rows, matching `store.committed` and the receipt/TUI footer.
- `input_tokens` is the uncategorized (uncached) input count: the provider prompt total minus `cache_read_tokens`. `prompt_tokens` is the provider prompt total (cached plus uncached); when the provider reports no cache read count the two are equal. A reported cache read count larger than the prompt total fails the request. Cache denominators use `cache_read_tokens / (input_tokens + cache_read_tokens)`.
- `model` and `effort` are the configured request values; `model_observed` is the model string observed in the provider response (null when absent) and `effort_observed` is the effort observed in the response (null unless the provider reports one). A mismatch between observed and configured model fails the request; an unreported observed value is null and listed in `unknown`.
- Token fields are `null` and listed in `unknown` when the provider did not report them; they are never `0` in place of unknown.
- `cache_epoch`: epoch label of the request prefix, `e1-` plus 12 hex digits of the SHA-256 of the request identity (provider, route, model, effort, instructions and tool schemas in `src/turn/step.xsh`). Changing any of them selects a new epoch; recovery reproduces the same epoch for the same identity.
- `prefix_hash`: the full 64-hex SHA-256 of the same request prefix identity, so an audit consumer can compare consecutive request rows (`prefix_hash` unchanged, or a new epoch) from observation output alone; `null` on a summary row synthesized from pre-row checkpoint totals.
- `status`: `"completed"`, `"aborted"`, `"interrupted"`, or `"failed"`.
- A legacy `log.jsonl` whose last turn was abandoned by a hard kill and later resumed carries a `turn_interrupted` record; its uncommitted messages and tool calls are reported with `committed: false`, together with one `lifecycle` entry `{kind: "interrupted", turn_id, timestamp, class: null, detail}` per interrupted turn. A still-pending tail (never resumed) is reported the same way with detail `pending turn in session log`. Rolled journals keep these records in the active segment and project them identically.
- Rows are recorded per provider request when a reply is settled. The compact checkpoint store persists them as `usage` (committed turns), `aborted_usage` (rows from an aborted pending turn, reported with purpose and status `aborted`) and `pending_usage` (rows of an uncommitted pending turn, reported as `interrupted`); the legacy `log.jsonl` store carries the rows in each committed `turn_committed` record and in each `turn_compacted` record (purpose `compaction`).
- Telemetry parsed from the provider stream: `request_id` from the response `id`; `cache_read_tokens` from `prompt_tokens_details.cached_tokens` or `prompt_cache_hit_tokens`; `cache_write_tokens` from `prompt_tokens_details.cache_write_tokens`; `reasoning_tokens` from `completion_tokens_details.reasoning_tokens`. Conflicting response ids or usage values across stream frames fail the request.
- The compact checkpoint stores the latest provider response id (`request_id`) and committed one (`committed_request_id`) so durable recovery keeps provider identity; an aborted pending turn restores `request_id` to the committed value.
- A compact session written before request rows existed emits one summary row from checkpoint totals when totals are non-zero, with `request_id`, reasoning and cache fields null and listed in `unknown`.

### `tool_calls` — tool calls and permission decisions

```json
{"call_id": "...", "tool": "shell", "turn_id": 1, "arguments_digest": "sha256", "arguments_text": null, "result_digest": null, "result_text": null, "result_status": "success", "duration_ms": null, "permission": {"decision": "ask", "resolution": "allow", "outcome": "allowed", "guard": "shell", "timeout": false}}
```

- `permission.decision`: `"allow"`, `"deny"`, `"ask"`, `"stop"`, or `"guard_reject"`.
- `permission.resolution`: for `ask`, `"allow"`, `"deny"`, `"timeout"`, `"cancelled"`, or `null` when still pending.
- `permission.outcome`: `"allowed"`, `"denied"`, `"pending"`, `"timeout"`, or `"stopped"`.
- `permission.guard`: the guard name (`"shell"`, `"git"`, `"read"`, `"edit"`) or `null`.
- `arguments_text`/`result_text` are bounded extents; the digest is always present when the value was recorded.

### `skills` — skill and Code Mode records

```json
{"kind": "skill", "skill_id": "manual", "action": "load", "digest": "sha256", "turn_id": 1, "timestamp": null}
{"kind": "code_mode", "cell_id": "...", "origin": "script", "status": "completed", "waits": 0, "turn_id": 1, "timestamp": null}
```

- Skill records: `action` is `"load"` or `"invoke"`.
- Code Mode cell records carry nested operation origin and `waits` separate from model calls.

### `lifecycle` — retries, interruption, errors

```json
{"kind": "retry", "turn_id": 1, "timestamp": null, "class": "stream_error", "detail": null}
```

- `kind`: `"retry"`, `"abandoned_turn"`, `"interrupted"`, `"cancelled"`, `"error"`, or `"stop"`.
- `class`: named error class when `kind` is `"error"` (`"stream_error"`, `"quota"`, `"cancel"`, `"deadline"`, `"provider"`, `"permission"`, `"tool"`), otherwise `null`.
- `detail`: bounded text or `null`.

### `xd` — durable task view

Each element is read from an xd store (`--xd-store PATH`, or the canonical `~/.local/state/xd/interactive.sqlite`) and is produced by xd (`xd.xsh observe STORE --jsonl` or the `xd.observe.tasks(db)` proc); XFX embeds the elements unchanged.

```json
{"task_id": "...", "kind": "xfx.turn", "version": 1, "phase": "running", "verdict": null, "wake_reason": null, "waiting": {"signals": ["permit-..."], "children": [], "deadline": null, "parked": false}, "recovery": {"attempts": 1, "restarts": 0, "generation": 1, "fence": 1}, "effects": [{"key": "...", "operation": "provider.submit", "state": "unknown", "note": "...", "resolution": null}], "revision": 3, "checkpoint_digest": null}
```

- `effects[].state`: `"pending"`, `"applied"`, `"rejected"`, `"not_applied"`, `"doubt"`, `"unknown"`, or `"resolved"`. xd maps its own states to these names and documents the mapping: dropped becomes `"not_applied"`, uncertain becomes `"resolved"` with the resolution note, started stays `"pending"`.
- `waiting.signals` lists the awaited keys; `waiting.deadline` is an epoch-millisecond integer or `null`; `waiting.parked` is `true` while the owner sleeps in the gate.
- Missing values are `null`, never `0`; no payloads or secrets appear.

## Workspace state and migration boundary

- `XFX_STATE_HOME` defaults to `~/.local/state/xfx`; session directories live under `$XFX_STATE_HOME/sessions`. `FX_HOME` (default `~/.fx`) stays the profile settings home and the FX-compatible store; the default `~/.fx` is never overwritten, truncated, or deleted.
- Migration is copy-on-first-use: a session is copied from the legacy location under a temporary name, verified by digest, and published atomically while the original stays in place. Session ids are preserved exactly.
- `index.sqlite`, when present, is derived and rebuildable from the files; it holds no authority and losing it loses nothing.
- The observation command reads both stores; `provenance` and `store_root` tell the consumer which one supplied the records.

## Consumer reading

- `xfx observe --json` writes one document for one session (default: the most recently updated session under the state home, or `--session ID`).
- `xfx observe --json` emits no other text on stdout; diagnostics go to stderr and exit non-zero on an unreadable store.
- Without `--store`, the command looks under `$XFX_STATE_HOME` (default `~/.local/state/xfx`) first and then the legacy profile home (`$FX_HOME`, default `~/.fx`, with `profiles/NAME` for `--profile NAME`); `store_root` and `provenance` name where the records came from.
- `--xd-store PATH` asks xd for its task view through `$XFX_XD_DIR/xd.xsh observe PATH --jsonl` using the same runtime and module path. The xd elements land unchanged in `xd`; when `XFX_XD_DIR` is unset or the xd observer fails, `xd` is empty and `xd_error` names the reason instead of failing the whole document. An unavailable xd view reports `xd_error` starting with `"xd observation unavailable: ..."` (or `"xd observation failed: ..."` when xd ran and failed), so consumers can surface it without adding their own prefix.
- `tool_calls` also carries `committed` (`false` for an uncommitted or pending call) and exposes a pending call with `result_status` and `result_text` null until its result is settled.
- The current emitters report the recorded per-turn totals in `usage` (from the compact checkpoint or `outcome.json`, or the last committed turn's counters), never inventing per-request rows that the store does not hold; `request_id`, reasoning and cache fields are null and listed in `unknown`.
