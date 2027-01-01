# Native child turns: the `subagent` tool

`subagent` lets a turn start and continue child agent turns in retained child sessions. It is a built-in tool, enabled by adding `"subagent"` to the profile's `tools` list and allowing (or asking for) the `subagent` permission key. Delegation is native to XFX: a background child is the same turn loop in a detached XFX runner process, with no separate bridge, Node or Pi runtime.

## Settings

The child's model and effort are pinned in `settings.json` (same profile home), never chosen by the model:

```json
{
  "tools": ["read_file", "edit_file", "shell", "subagent"],
  "permission": {"*": "deny", "read": "allow", "edit": "allow", "shell": "ask", "subagent": "allow"},
  "subagent": {"model": "deepseek/deepseek-v4.1-flash-1214", "effort": "high", "max_steps": 6, "timeout_seconds": 600}
}
```

- `model` and `effort` default to the parent's model and effort; `effort` is one of `low`, `medium`, `high`, `xhigh`, `max`.
- `max_steps` (1–200, default 8) bounds the child's provider requests; `timeout_seconds` (1–3600, default 600) bounds one child attempt.
- Child settings pass the same route approval as the parent: on the `openrouter` and credential-file `gateway` routes the child model must be `deepseek/deepseek-v4.1-flash-1214` and the effort `low`, `high` or `max`.
- Unknown keys, wrong types and unapproved child model/effort make the profile invalid (`xfx ask`, `acp`, `tui` exit 2 with `invalid subagent …`).

## Tool calls

The model calls `subagent` with exactly one of:

| Action | Arguments | Behavior |
| --- | --- | --- |
| `spawn` | `prompt` | Run one new child turn synchronously and return its reply. |
| `resume` | `session`, `prompt` | Continue a child synchronously; the child keeps its committed history. |
| `start` | `prompt` (new child) or `session`, `prompt` (background resume) | Start a child turn in a detached runner and return `{session, status, attempts}` at once. Several `start` calls in one parent turn run in parallel, each in its own process. |
| `status` | optional `session` | With `session`: one child snapshot. Without: every child visible in the workspace (`{children: [...]}`). |
| `wait` | `session`, optional `timeout_seconds` (0–600, default 30) | Block until the child finishes, waits on a question, or the timeout elapses (`timed_out: true`); returns the same snapshot. |
| `steer` | `session`, `text` | Queue a note for a running child's next provider submission boundary. Refused while the child waits on a question. |
| `answer` | `session`, `question`, `text` | Answer the child's pending question; `question` is the id from `status`. |
| `cancel` | `session` | Request cancellation, wait briefly, then stop the recorded runner only if its process identity still matches. A finished child is a no-op. |
| `list` | none | List the children visible in the workspace with their state. |

A child snapshot (the result of `status`, `wait`, `answer`, `cancel` and each `list` row) is JSON:

```json
{
  "session": "<child id>",
  "parent": "<first parent session id>",
  "owner": "<current owning parent session id>",
  "workspace": "<workspace>",
  "status": "completed",
  "model": "child-model",
  "effort": "high",
  "attempts": 1,
  "created_at": 0,
  "updated_at": 0,
  "prompt": "<clipped prompt>",
  "text": "<bounded result excerpt>",
  "truncated": false,
  "steps": 2,
  "usage": {"input_tokens": 9, "output_tokens": 3},
  "question": null,
  "error": null,
  "run": null,
  "pending_steers": 0,
  "steers": 0
}
```

`status` is one of `queued`, `running`, `question`, `completed`, `failed`, `cancelled`, `refused`, `step_limit` or `token_limit`. `question` is `{id, text, asked_at, answered_at}` while pending or once answered. `run` is `{pid, start, start_ms}` while a runner is active. `usage` is `null` until a turn has produced usage. `text` is bounded to 4 KiB with a truncation marker; the full committed transcript stays in the child session.

`spawn` and `resume` keep their synchronous result shape (`{session, status, text, steps, usage}` for a completed turn; `cancelled`, `refused`, `step_limit`, `token_limit` or `failed` with `error` otherwise; `text` bounded to 24 KiB). Argument and permission failures use the usual tool error JSON (`tool_argument_error`, `tool_permission_denied`).

## Child scope ceiling

- The child sees the parent's system prompt (composed instructions and skill list) and the parent's provider route, URL and credential path.
- The child's tools are the parent's minus `subagent` and `toolbox`: a child cannot start another child (one level of nesting) and cannot reach tools through the toolbox. MCP child servers are not started for a child.
- The child inherits the parent's permission mode and policy, with `subagent` and `toolbox` forced to `deny` and removed from its tool list; a background child's policy also allows its child-only `question` tool. Under an `ask` or `auto` parent any remaining `ask` rule is denied inside the child (there is no interactive permission prompt in a child turn); under a `full-access` parent (the interactive TUI default) the child's leaf tools run allowed.
- A background child's runner process does not see the parent's control directory. `cancel` is the only way to stop it; cancelling the parent turn or exiting the parent process leaves background children running.
- A denied `subagent` call never starts a child or contacts the provider.
- PreToolUse/PostToolUse hooks and the provider deadline still apply to the child's requests.

## Child record and states

A child session is a normal session under `<FX_HOME>/sessions/v2/<child id>/` (`log.jsonl` plus sealed `segments/NNNNNN.jsonl` when the journal rolls; provider and model are the pinned child ones), so `xfx observe --json` reports it and its usage like any other session; its `lineage` is `{parent_id: "<parent>", relation: "subagent", resumed_from: null}`.

Beside the journal, `<child id>/child.json` is a typed `v: 1` record written atomically under `child.json.lock` (flushed directory): `parent`, `owner`, `owner_history`, `workspace`, `prompt`, `created_at`, `updated_at`, `model`, `effort`, `state`, `mode` (`sync` or `background`), `attempts`, `run`, `last_run`, `result`, `error`, `question`, `answer`, `steers`, `delivered`, `steer_count`, `cancel_requested`, and the optional admission seams `lease` and `worker` (both `null` until worktree admission exists). Legacy sidecars with only `parent`, `prompt` and `created_at` decode as completed synchronous children.

- A background `start` creates the child session and a `queued` record, writes `<child id>/job.json` (the child configuration for this attempt), spawns the detached runner, and records the runner's PID and kernel start time (`start_ms`) as the record's `run`. The runner claims the attempt as `running` under the same record lock, holds `writer-<child>.lock` for its session and removes `job.json` when it settles.
- `question` means the child is blocked in its `question` tool waiting for the parent's `answer`.
- A terminal state is `completed`, `failed`, `cancelled`, `refused`, `step_limit` or `token_limit`; `result` holds the bounded excerpt and usage, `error` the failure text.
- Liveness uses the runtime process table: a record whose state is active and whose `run` identity is missing from the table (or whose PID now has a different start time) is reported and persisted as `failed` (or `cancelled` when `cancel_requested` is set). A `queued` record with no runner is given a 5-second start grace. When the process table cannot be read, the runner counts as live.

## Durability

- Every record change is a read-modify-write under the per-child record lock and an atomic replace; a crash between transitions leaves either the old or the new record, never a torn one.
- The child session journal follows the normal turn contract: `turn_pending`, `effect_pending`, `turn_committed`, and sealed segments. A cancelled child drops uncommitted records with `store.abort`; a failed child attempt aborts its uncommitted turn before the `failed` record is written.
- A runner killed hard leaves the record active and its journal possibly pending. The next `status`, `list`, `wait`, `steer`, `answer` or `cancel` sees the recorded identity gone, persists `failed` (or `cancelled`), and a later background `resume` opens the child session with `recover: true`, appending `turn_interrupted` and continuing from the last committed turn. Committed turns are never lost.
- A completed child's record keeps its result excerpt and usage, so `status` works after the parent exits or is restarted, and from any parent session in the same workspace.

## Steering

`steer` queues `{id, text, at}` in the record while the child is `running` or `queued` (text at most 4 KiB, at most 16 pending notes). The runner drains the queue exactly once at its next submission boundary (before the next provider request), marking the note delivered in the record in the same atomic write, and appends a user message `Steering note from parent: <text>` to the child's messages. Drain happens before the next provider submission, after any tool results from the current step. Steering never changes the child's scope. `steer` is refused with `child is waiting on a question; answer it first` while a question is pending, and refused when the child is not running.

## Questions

A background child has one child-only built-in tool, `question` (`{"text": "..."}`), advertised in its provider request. Calling it writes `{id, text, asked_at}` to the record and sets the state to `question`; the tool call blocks, polling the record every 50 ms. The parent sees the question in `status`, `wait` (which returns while the state is `question`) and `list`, and answers with `{"action": "answer", "session": ..., "question": "<id>", "text": "..."}`. The parent's answer is written to the record and sets the state back to `running`; the child consumes the answer exactly once and returns the answer text as its tool result. A question is also ended by cancellation (the tool returns a cancelled error and the turn stops) or by the child deadline (the tool returns a timeout error). Synchronous `spawn`/`resume` children do not have the `question` tool because their parent is blocked in the tool call.

## Cancellation

`cancel` writes `cancel_requested` to the record and the marker `control/cancel-<child id>` in the child's control directory, which the runner's turn loop, provider watch, shell watch and question wait all observe. The cancel call waits up to 3 seconds for the child to settle (`cancelled`); if the runner is still active it signals the runner's process group (`TERM`, then after 0.8 s `KILL`) only when the process table still shows the recorded PID with the recorded start time, so a reused PID is never signalled. The final record is returned. Cancelling a finished child is a no-op that returns its snapshot.

Parent turn cancellation keeps its existing behavior for synchronous children (the parent writes the child's cancel marker through its own control directory); background children keep running unless the model or another session calls `cancel`. `cancel` on a synchronous child from another session is refused (`cannot cancel a synchronous child; cancel the parent turn`).

## Resume and ownership

`resume` continues a child synchronously and `start` with `session` continues it in the background; both keep the same child session and its committed history, increment `attempts`, and clear stale question/answer/steering state. Only terminal children can be resumed (`child is still <state>; wait or cancel it first` otherwise).

Child access is workspace-scoped: a child record is visible and controllable from any parent session in the same workspace. The first parent session is recorded in `parent`; every mutating action from a different parent session (`start` with `session`, `steer`, `answer`, `cancel`, sync `resume`) records the previous owner in `owner_history` and updates `owner`. `list` and parent-less `status` show every child in the workspace.

## Limits

- No worktree admission or writable-path scope enforcement yet: a child inherits the parent's workspace and runs in the parent's checkout. The record reserves `lease` and `worker` fields and the launcher/stop seam is `session.child_process.launch_child` / `stop_child` so admission can replace them.
- Child transcripts are not merged into the parent's messages; only tool results cross back.
- Background child output is written to `<FX_HOME>/sessions/v2/<child id>/runner.log`; there is no streaming progress event to the parent.
- There is no automatic retry, tier fallback, or exhaustion memory.
