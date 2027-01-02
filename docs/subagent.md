# Native child turns: the `subagent` tool

`subagent` lets a turn start and continue child agent turns in retained child sessions. It is a built-in tool, enabled by adding `"subagent"` to the profile's `tools` list and allowing (or asking for) the `subagent` permission key. Delegation is native to XFX: a background child is the same turn loop in a detached XFX runner process, with no separate bridge, Node or Pi runtime.

## Settings

The child's model and effort are pinned in `settings.json` (same profile home), never chosen by the model:

```json
{
  "tools": ["read_file", "edit_file", "shell", "subagent"],
  "permission": {"*": "deny", "read": "allow", "edit": "allow", "shell": "ask", "subagent": "allow"},
  "subagent": {
    "model": "deepseek-v4.1-flash", "effort": "high", "max_steps": 6, "timeout_seconds": 600,
    "routes": [
      {"provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "high"},
      {"provider": "openrouter", "model": "deepseek/deepseek-v4.1-flash-1214", "effort": "max"}
    ]
  }
}
```

- `model` and `effort` default to the parent's model and effort; `effort` is one of `low`, `medium`, `high`, `xhigh`, `max`.
- `max_steps` (1–200, default 8) bounds the child's provider requests; `timeout_seconds` (1–3600, default 600) bounds one child attempt.
- `routes` (optional, 1–8 entries) is the ordered list of pinned route targets a child attempt may use: each entry is `{provider, model, effort}` with all three required and no other keys. `provider` must name a connection in `providers` that passes the parent's route validation (protocol, loopback or trusted endpoint, credential file); `model` is a trimmed non-empty model id of at most 200 bytes; `effort` is one of the five levels; the `openrouter` and credential-file `gateway` pin applies to each entry (`deepseek/deepseek-v4.1-flash-1214` at `low`, `high` or `max`). Without `routes`, the single route is the parent's provider, route and URL with `subagent.model` and `subagent.effort`.
- Child settings pass the same route approval as the parent: on the `openrouter` and credential-file `gateway` routes the child model must be `deepseek/deepseek-v4.1-flash-1214` and the effort `low`, `high` or `max`.
- Unknown keys (including in a route entry), wrong types, an empty or oversized `routes`, an unknown route provider and an unapproved child model/effort make the profile invalid (`xfx ask`, `acp`, `tui` exit 2 with `invalid subagent …`, `unknown subagent route setting`, `unknown subagent route provider` or `unapproved --model or --effort`).

## Tool calls

The model calls `subagent` with exactly one of:

| Action | Arguments | Behavior |
| --- | --- | --- |
| `spawn` | `prompt` | Run one new child turn synchronously and return its reply. |
| `resume` | `session`, `prompt` | Continue a child synchronously; the child keeps its committed history. |
| `start` | `prompt` (new child, optional `admission`) or `session`, `prompt` (background resume) | Start a child turn in a detached runner and return `{session, status, attempts}` at once. Several `start` calls in one parent turn run in parallel, each in its own process. A new child with `admission` runs scoped in its own linked worktree ([worktree admission and scope](#worktree-admission-and-scope)). |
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
  "steers": 0,
  "route": {"provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "high"},
  "route_status": "selected",
  "routes_tried": ["opencode-go/deepseek-v4.1-flash@high"],
  "fallback_detail": null,
  "worktree": null,
  "branch": null,
  "lease": null,
  "worker": null
}
```

`status` is one of `queued`, `running`, `question`, `completed`, `failed`, `cancelled`, `refused`, `step_limit`, `token_limit` or `stopped_on`. `route` is the selected route target `{provider, model, effort}` (null before selection or when every route is in cooldown); `route_status` is `pending`, `selected`, `skipped` (an earlier route is in a remembered cooldown), `fallback` (a pre-edit refusal switched to a later route) or `exhausted`; `routes_tried` lists the `provider/model@effort` labels of the routes this attempt used in order; `fallback_detail` is the bounded detail of the routing change (the refusal text or the skipped cooldown with its reset time), null when none. `worktree` is the scoped child's linked worktree (null for an unscoped child, and for the sync-`spawn` result shape which keeps `{session, status, text, steps, usage}`); `branch` is its admitted branch; `lease` is the held worktree lease name while the child is active and null once released; `worker` is the current attempt's `xd.worker` record name (`<lease>/w-<attempt>`) when XD delegation is opted in, null otherwise. `question` is `{id, text, asked_at, answered_at}` while pending or once answered. `run` is `{pid, start, start_ms}` while a runner is active. `usage` is `null` until a turn has produced usage. `text` is bounded to 4 KiB with a truncation marker; the full committed transcript stays in the child session.

`spawn` and `resume` keep their synchronous result shape (`{session, status, text, steps, usage}` for a completed turn; `cancelled`, `refused`, `step_limit`, `token_limit` or `failed` with `error` otherwise; `text` bounded to 24 KiB). Argument and permission failures use the usual tool error JSON (`tool_argument_error`, `tool_permission_denied`).

## Child scope ceiling

- The child sees the parent's system prompt (composed instructions and skill list) and the parent's provider route, URL and credential path.
- The child's tools are the parent's minus `subagent` and `toolbox`: a child cannot start another child (one level of nesting) and cannot reach tools through the toolbox. MCP child servers are not started for a child.
- The child inherits the parent's permission mode and policy, with `subagent` and `toolbox` forced to `deny` and removed from its tool list; a background child's policy also allows its child-only `question` tool. Under an `ask` or `auto` parent any remaining `ask` rule is denied inside the child (there is no interactive permission prompt in a child turn); under a `full-access` parent (the interactive TUI default) the child's leaf tools run allowed.
- A background child's runner process does not see the parent's control directory. `cancel` is the only way to stop it; cancelling the parent turn or exiting the parent process leaves background children running.
- A denied `subagent` call never starts a child or contacts the provider.
- PreToolUse/PostToolUse hooks and the provider deadline still apply to the child's requests.

## Worktree admission and scope

A `subagent` `start` call for a new child may carry one `admission` object. Admission is per call (there is no subagent settings key); `spawn`, `resume` and background `start` with `session` refuse an `admission` argument (`subagent resume cannot change admission scope`) because an admitted child's scope never grows on resume. Fields are validated strictly (`tool_argument_error`, reason `invalid_admission`, naming the field and its limit):

| Field | Type and limit | Default | Meaning |
| --- | --- | --- | --- |
| `writable_paths` | required array of 1–20 unique relative paths, at most 512 chars each: a file path or a directory prefix ending `/`, no leading `/`, no `.`, `..`, `.git` or `.work` segments, no `*`, `?`, `[`, `]` or `\`; `[]` is a read-only child | none | Relative paths the child may write inside its worktree. |
| `base_revision` | optional 40-character lowercase hex commit id | parent checkout's `HEAD` | Commit the worktree and branch start at. |
| `branch` | optional plain Git branch name | `child/<first 12 hex of the child id>` | New branch created from `base_revision`. |
| `worktree` | optional absolute path without `.`/`..`; at most 4096 chars | `<repo>/.work/wt/child-<first 12 hex of the child id>` | Linked worktree path. |
| `attempt_limit` | optional `1` or `2` | `1` | Attempts allowed, the first one included. |
| `acceptance_proof` | optional 1–2000 characters | empty (shown as not specified) | What proves the task done; recorded and shown to the child. |
| `stop_on` | optional 1–2000 characters | empty (shown as not specified) | Condition that stops the child; recorded and shown to the child. |

**Admission.** On an admitted `start` XFX resolves the parent checkout's Git repository (`git -C <workspace> rev-parse --show-toplevel`, symlinks resolved), refuses an unknown `base_revision`, an existing branch, a path inside the repository's Git directory or a worktree of another repository, and any path that already exists unless it is a clean linked worktree of the same repository on the admitted (or recorded) branch at the base revision — never the primary checkout, never a dirty tree. It creates the linked worktree (`git worktree add -b <branch> <worktree> <base_revision>`); a worktree that lives inside the repository and is not ignored gets its top directory (`/.work/`) appended to the repository's `info/exclude`, so the parent checkout stays clean. The child session's journal and the detached runner run with `workspace = worktree`; the child record keeps `workspace = <parent workspace>` for visibility and records `worktree`, `branch`, `base_revision`, `writable_paths`, `attempt_limit`, `acceptance_proof`, `stop_on` and `lease`. The runner's job carries `base_revision` and `writable_paths`, and the child's system prompt gets a `[Worktree admission]` block with the worktree, branch, base, writable paths, acceptance proof, attempt limit and stop condition.

**Unscoped children** (`spawn`, or `start` without `admission`) keep the parent's workspace, create no worktree and hold no lease.

**Scope enforcement** in XFX itself, for the whole life of a scoped child:

- `write_file` and `edit_file` resolve inside the worktree and are refused before any write when the path is not owned by `writable_paths` (an exact file entry or a directory prefix ending `/`; with `writable_paths: []` every write is refused). The refusal is a typed tool result `{"error": {"type": "tool_scope_error", "reason": "out_of_scope", "denied": true, "tool_name": ..., "message": ...}}` whose message names the path, the writable paths and the worktree; the model sees it and can continue inside its scope.
- `read_file` stays allowed and resolves inside the worktree for a scoped child.
- `shell` runs with the worktree as its working directory. XFX has no OS sandbox yet: after every tool step of a scoped turn it compares the worktree with `base_revision` (`git diff --no-renames --name-only <base>` plus untracked non-ignored files). Any changed path outside `writable_paths` is restored to the base revision (tracked paths restored from `base_revision`, new paths removed; in-scope changes are kept, committed in-scope changes become uncommitted changes), the uncommitted turn is aborted and the child ends in terminal state `stopped_on` with `error` starting `scope violation:` and naming the reverted paths. No further provider request runs after the violating step.
- The worktree isolation keeps the parent checkout untouched: admitted children never write through the parent checkout.

Known limits of this enforcement: shell writes outside the worktree by absolute path, and writes into git-ignored paths, are not observed by the worktree diff; an OS sandbox (macOS `sandbox-exec`, Linux `bwrap` or `process.with_confinement`) and tier-based shell refusal remain for BR-07. A synchronous `resume` of a scoped child runs in the parent process, but its edit, read and shell tools are rooted at the worktree and the same post-step check applies.

**Lease.** Admission records a held lease in the child record: `lease = w_<first 48 hex of the SHA-256 of the resolved worktree path>`, the same formula as XD's `delegate.lease_name(cwd)`. Only one active (`queued`, `running` or `question`) child in a home may hold a worktree: a second `start` or `resume` naming that worktree is refused with `worktree <path> is held by child <id> (lease <name>)`. Admissions serialize on `<FX_HOME>/child-leases.lock`. Any terminal state (`completed`, `failed`, `cancelled`, `refused`, `stopped_on`, `step_limit`, `token_limit`) and a reconciled dead runner release the lease (`lease: null`), but the worktree and its branch are kept for review. Release clears only the hold, so the same clean worktree at its branch's head can be admitted again (plan reuses it; an omitted `branch` or `base_revision` adopts the worktree's, an explicit one must match).

**Attempt limit and resume.** `attempts` counts attempts from 1. A scoped resume (`resume` or `start` with `session`) increments `attempts` and is refused with `child attempt limit reached (<limit>); this admission allows <limit> attempts` beyond `attempt_limit`; a scoped child's `writable_paths` and `base_revision` cannot change. On resume the child re-acquires its lease and, if the worktree directory is gone, recreates it from its branch (`git worktree add <worktree> <branch>`, or at `base_revision` on a new branch when the branch is gone) before the attempt runs.

**XD delegation (opt-in).** With `XFX_XD_STORE` set to an xd store file, scoped background children are admitted and supervised through the optional XD adapter (`integrations/xd/src/xd_delegate.xsh`, CLI `integrations/xd/src/xd_delegate_cmd.xsh`; see [xd-delegation](xd-delegation.md)): the admission gate creates the `xd.lease` record under the record's lease name (holder = child id, `target` = repository root, `base` = `base_revision`, `writable` = `writable_paths`, `branch`, `scope_ok: true`) and commits the claim, each attempt is launched through a `WorkerRequest` (`argv` = `[xsh, entry_subagent.xsh, --, <home>, <child id>]`, `cwd` = worktree, `log` = `<home>/sessions/v2/<child id>/runner.log`, fresh worker name `w-<attempt>`, `poll_ms` 1000), the `xd.worker` record `<lease>/<name>` becomes the process-identity and stop authority and is recorded in `worker`, `status`/`wait` drive one poll observation and reconcile a dead runner from its `WorkerState`, and `cancel` stops the worker by identity. The claim epoch is recorded in `lease_epoch` (additive record field). Without `XFX_XD_STORE` (and in installed archives, which do not ship `integrations/xd`) the native path is unchanged: `worker` and `lease_epoch` stay null and `session.child_process.launch_child`/`stop_child` remain the launch/stop seam. Unscoped children and synchronous `spawn`/`resume` always stay native.

## Child record and states

A child session is a normal session under `<FX_HOME>/sessions/v2/<child id>/` (`log.jsonl` plus sealed `segments/NNNNNN.jsonl` when the journal rolls; provider and model are the pinned child ones), so `xfx observe --json` reports it and its usage like any other session; its `lineage` is `{parent_id: "<parent>", relation: "subagent", resumed_from: null}`.

Beside the journal, `<child id>/child.json` is a typed `v: 1` record written atomically under `child.json.lock` (flushed directory): `parent`, `owner`, `owner_history`, `workspace`, `prompt`, `created_at`, `updated_at`, `model`, `effort`, `state`, `mode` (`sync` or `background`), `attempts`, `run`, `last_run`, `result`, `error`, `question`, `answer`, `steers`, `delivered`, `steer_count`, `cancel_requested`, the route fields `route` (`{provider, model, effort}` or null), `route_status` (`pending`, `selected`, `skipped`, `fallback` or `exhausted`), `routes_tried` (`provider/model@effort` labels) and `fallback_detail`, and the optional worktree admission fields `worktree`, `branch`, `base_revision`, `writable_paths`, `attempt_limit`, `acceptance_proof`, `stop_on`, `lease`, `lease_epoch` and `worker` (all null, empty or 0 for an unscoped child, where `attempt_limit: 0` means no admission limit; `lease` is held only while a scoped child is active; `lease_epoch` is the XD claim epoch of the last admission and `worker` the last `xd.worker` record name, both null on the native path). Legacy sidecars with only `parent`, `prompt` and `created_at` decode as completed synchronous children.

- A background `start` creates the child session and a `queued` record, writes `<child id>/job.json` (the child configuration for this attempt), spawns the detached runner, and records the runner's PID and kernel start time (`start_ms`) as the record's `run`. The runner claims the attempt as `running` under the same record lock, holds `writer-<child>.lock` for its session and removes `job.json` when it settles.
- `question` means the child is blocked in its `question` tool waiting for the parent's `answer`.
- A terminal state is `completed`, `failed`, `cancelled`, `refused`, `step_limit`, `token_limit` or `stopped_on`; `result` holds the bounded excerpt and usage, `error` the failure text (for `stopped_on`, the scope violation). Every terminal transition releases the worktree lease.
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

`cancel` writes `cancel_requested` to the record and the marker `control/cancel-<child id>` in the child's control directory, which the runner's turn loop, provider watch, shell watch and question wait all observe. The cancel call waits up to 3 seconds for the child to settle (`cancelled`); if the runner is still active it signals the runner's process group (`TERM`, then after 0.8 s `KILL`) only when the process table still shows the recorded PID with the recorded start time, so a reused PID is never signalled. With XD delegation opted in, a scoped child's lease is released when the runner settles gracefully within the grace, and if the grace elapses the child's `xd.worker` record is cancelled instead (`runtime.cancel` on the worker record; its stop effect signals the recorded process group with `KILL` only when the recorded pid and start time still match) and the lease is released; a failed xd call falls back to the native identity-checked stop. The final record is returned. Cancelling a finished child is a no-op that returns its snapshot.

Parent turn cancellation keeps its existing behavior for synchronous children (the parent writes the child's cancel marker through its own control directory); background children keep running unless the model or another session calls `cancel`. `cancel` on a synchronous child from another session is refused (`cannot cancel a synchronous child; cancel the parent turn`).

## Resume and ownership

`resume` continues a child synchronously and `start` with `session` continues it in the background; both keep the same child session and its committed history, increment `attempts`, and clear stale question/answer/steering state. Only terminal children can be resumed (`child is still <state>; wait or cancel it first` otherwise). A scoped child refuses resumption beyond its `attempt_limit` and runs its next attempt in its worktree under the same scope.

Child access is workspace-scoped: a child record is visible and controllable from any parent session in the same workspace. The first parent session is recorded in `parent`; every mutating action from a different parent session (`start` with `session`, `steer`, `answer`, `cancel`, sync `resume`) records the previous owner in `owner_history` and updates `owner`. `list` and parent-less `status` show every child in the workspace.

## Fork copies

Forking a parent session (`/fork`, or the `/model` continuation fork) copies the children it had at the fork point into the fork, as FX's fork does: `child.children_at(home, parent, cut_ts)` lists the child records whose `parent` is the source and whose `created_at` is at or before the fork point's journal timestamp; `store.fork_child_journal` copies a child's session records written at or before that timestamp into a new child session (an open turn ends `turn_interrupted` with reason `cancelled`, an open turn leaving the copy's committed history unchanged; line 1 records `forked_from {id, seq}` naming the source child and its last copied line; a child with no session journal is skipped, like FX's lost child); `child.fork_children` writes a child record under the fork with `parent`/`owner` equal to the fork, the source's workspace, prompt, model, effort, mode, attempts, result and scope metadata. Work still open at the fork is `cancelled` with no pending question, answer, steering notes, run identity, lease or worker, and owes the new parent no report. The source's children and their journals are untouched, and a fork of a fork copies its copies. The copy's `created_at` stays the source child's, so a later fork point includes it only when that point reaches the original work. `subagent status` accepts a copy from its fork and `resume`/`start` continue it as any other child (a scoped copy re-acquires its worktree lease when resumed, so it cannot run beside a still-active source child holding the same lease). See [xfx2-tui-parity.md](xfx2-tui-parity.md) for the fork UI and the FX source it follows.

## Routes, fallback and exhaustion memory

A child attempt selects the first route of its ordered list that is not in a remembered provider cooldown (`subagent start`/`spawn`/`resume` select before the runner or sync turn opens the provider request; `start`, `spawn` and `resume` skip cooldown routes at once and, when every route is in cooldown, create the child record as `failed` with `route_status: exhausted`, `routes_tried: []`, the skipped cooldown detail and error `all subagent routes are exhausted: …` without contacting a provider). Skipped routes are named in `fallback_detail`; `route_status` is `skipped` instead of `selected`.

When a request to the selected route fails with a **recognized provider refusal** before any tool effect has been committed in the attempt (no tool call has run yet: `step` is 0, no call is recorded and the prompt is the only message), the attempt continues on the next route in the same attempt and the same turn (no new child, attempt counter unchanged, the prompt and committed history are not resubmitted as a new turn):

- Recognized refusals: an HTTP rejection with status 401, 403 or 429 (the provider client reports `provider request rejected (<status>): [retry-after <n>; ]<bounded body>`, subscription routes keep `subscription route rejected (<status>)`), usage/quota/rate-limit text or JSON (`GoUsageLimitError`, `usage limit`, `rate limit`, `quota`, `too many requests`, `insufficient credits`, `credits exhausted`, `plan limit`, `billing`, `subscription_sharing_usage_limit_exceeded`) and explicit unavailable-provider errors (`provider unavailable`, `model unavailable`, `service unavailable`, `provider.go-access`, `opencode-go subscription unavailable`, `an active opencode go subscription is required`, `subscription_lapsed`/`subscription_ended`/`subscription_paused`).
- Every recognized refusal, pre- or post-edit, is remembered for its route (see below) and the route switch adds the new route to `routes_tried`, sets `route` (and the record's `model`/`effort`) to the new target, `route_status: fallback` and `fallback_detail` to the bounded refusal text (`<failed route label>: <provider error>[; skipped <cooldown>]`).
- Once any tool effect has been committed in the attempt (a tool call was executed or denied), no switch happens: the attempt fails with the provider error (the recognized refusal is still remembered).
- Unrecognized provider errors, network failures, timeouts and cancellation never switch routes and record nothing. Provider exchange failures in a child turn end it `failed` with the provider error text, including a child started from an interactive parent.
- When the current route refuses and no later route is available or outside cooldown, the attempt fails with the typed error `all subagent routes are exhausted: <each tried route label and refusal, plus skipped cooldowns>`; the record is `failed` with `route_status: exhausted`, the last route in `route`, the refused labels in `routes_tried` and the bounded trail in `fallback_detail`.

### Exhaustion store

`<workspace>/.work/xfx/exhaustion.json` (`v: 1`, mode 0600) is written atomically under `<workspace>/.work/xfx/exhaustion.json.lock`:

```json
{
  "v": 1,
  "routes": {
    "opencode-go/deepseek-v4.1-flash": {
      "reason": "usage_limit",
      "recorded_at": 1767225600000,
      "reset_at": 1767363000000,
      "source": "provider request rejected (429): retry-after 45; {"error":{"type":"GoUsageLimitError","message":"monthly limit, resets in 1d 14h"}}"
    }
  }
}
```

- The key is `provider/model` (the effort is not part of the key), so a cooldown covers every route entry that uses the same provider and model in the workspace; `reason` is `usage_limit`, `rate_limit`, `unauthorized`, `forbidden` or `unavailable`; `recorded_at` and `reset_at` are epoch milliseconds; `source` is the refusal text collapsed to one line and bounded to 500 bytes.
- `reset_at` comes from hints in the refusal text: duration phrases after `resets in`, `reset in`, `resets at`/`retry after` (`resets in 1d 14h`, `resets in 5d`, `resets in about 6 days`, `resets in 14d 3h`), `retry_after_s: 45`/`retry-after: 45` fields and the response `Retry-After` header (reported as `retry-after <n>`), using the largest named delay, clamped to 1 second–30 days; without a hint the default is 60 minutes.
- An active entry for the same key is kept unchanged when the route fails again (a refusal never extends a running cooldown). Expired entries (`reset_at <= now`) are ignored by selection and pruned on the next selection or write. A malformed or unreadable store fails closed (`invalid exhaustion store` / `exhaustion store cannot be read`), failing the child attempt instead of silently ignoring the cooldown.
- Selection and recording are per workspace (the `.work/xfx/` directory of the child's workspace, never the FX home). `status`, `list` and `wait` snapshots show `route`, `route_status`, `routes_tried` and `fallback_detail`; `start` returns the record state as usual.

## Limits

- Unscoped children still inherit the parent's workspace and run in the parent's checkout; only `start` with `admission` creates a worktree. Scope enforcement is XFX-side path checks for writes and a post-step worktree diff for shell, not an OS sandbox (shell writes outside the worktree by absolute path and git-ignored writes are not observed), and there is no tier or automatic admission of workers yet (BR-07).
- The lease is XFX-native (`lease` field on the child record, `child-leases.lock`, lease name matching XD's `delegate.lease_name`); with `XFX_XD_STORE` set, scoped background children also hold an `xd.lease` record (claim epoch in `lease_epoch`) and run under an `xd.worker` record (`worker`), documented in [xd-delegation](xd-delegation.md). Installed archives do not ship `integrations/xd`, so setting `XFX_XD_STORE` there fails closed (`xd delegation is unavailable`); unscoped children and synchronous `spawn`/`resume` use `session.child_process.launch_child` / `stop_child` in every build.
- Child transcripts are not merged into the parent's messages; only tool results cross back.
- Background child output is written to `<FX_HOME>/sessions/v2/<child id>/runner.log`; there is no streaming progress event to the parent.
- Route fallback and exhaustion memory apply only to delegated child turns (`subagent spawn`, `resume` and `start`). Top-level interactive, headless `ask` and ACP turns keep the single configured route, stop on provider errors as before and neither read nor write the exhaustion store.
- No automatic retry of a failed child attempt: after a post-edit refusal, an exhausted route list or an unrecognized provider error the attempt stays `failed` and a later `resume`/`start` begins a new attempt (which selects the first route outside cooldown). There is no probing of expired routes, no account-wide provider key and no fallback after edits.
- The child session journal identity (`session_created` provider/model) is bound to the route selected when the session was created; a later attempt or an in-attempt fallback that uses another route keeps that header and records the serving route's model in its usage rows (`model`), while the child record's `route`, `model`/`effort` and `routes_tried` carry the actual route.
