# XD-backed delegation for XFX children (opt-in)

Pins: XFX `main` `cc075f1` (branch `feat/xfx2-xd-adapter`); xd `6dea36325e2a48eeb7b61d3da17a78c27a9d8a07` (PR #33, head `9079d89`; first qualified at xd `f73c146858c31ffede69d5f4320eeb4e3c2a52ad`, contract shape unchanged — the adapter fixture passes 9/9 at `9079d89`) (`xd/delegate.xsh`, kinds `xd.lease` v1 and `xd.worker` v1). Optional integration: no xd import in `src/`, `tests/`, `dev/`, `xsht-config.ini`, `Makefile` or `conformance/`, and the release archives built from `src/` + `modules/` do not ship `integrations/xd/`.

This is XFX's share of the `subagent-bridge` retirement (BR-02 durable worktree lease, BR-03 detached worker supervision and durable recovery, BR-04 lane admission in one transaction, and the XD half of BR-06 handoff; BR-01's XFX-native admission is described in [subagent](subagent.md)). XD owns the durable records; XFX owns the child state machine.

## Opt-in switch and store path

- `XFX_XD_STORE` — absolute path of one xd SQLite store file (for example `<workspace>/.work/xfx/xd/delegate.xd`) — opts a checkout in. Unset or empty keeps the native path unchanged. The adapter also accepts an explicit `store` argument (tests and direct callers); the environment variable is only the switch for the XFX session paths.
- With `XFX_XD_STORE` set, **scoped background children** (`subagent start` with `admission`, and background `start` with `session` for a scoped child) go through `xd.lease` and `xd.worker`. Unscoped children (no worktree/lease) and synchronous `spawn`/`resume` keep the native path: they hold no lane and submit no worker.
- The switch is a store path, not a settings key: profile settings validation is unchanged and no new configuration surface exists.
- The adapter entry is located beside the source tree at `<repo>/integrations/xd/src/xd_delegate_cmd.xsh`; the CLI process inherits `XSH_MODULE_PATH`, so xd and `integrations/xd/src` must be on the module path of the XFX process. In an installed archive the entry is absent: setting `XFX_XD_STORE` there fails closed with `xd delegation is unavailable: integrations/xd/src/xd_delegate_cmd.xsh is not present in this build` (no silent native fallback, no partial claim).
- Failures after the claim (spawn failure, lease refusal, xd unreachable) are typed errors on the `subagent` call (`start` returns `status: failed` with the message; a refused admission marks the queued record `failed` and creates no lane).
- Every adapter call is one short owner process (`xd.runtime.open(store, delegate.kinds())` → drives → close), never a daemon; the store has no gate socket (`Options(stop_on_idle: true, store_path: null)`). Two concurrent owner calls collide in xd (`Held`).

## Lease mapping (`xd.lease`)

| XFX child record | `xd.lease` |
| --- | --- |
| `admission.lease_name(worktree)` / `delegate.lease_name(worktree)` | record name `w_<first 48 hex of sha256(cwd)>` (identical formulas; the adapter refuses a mismatch) |
| child id | first claim `holder`; a takeover changes the holder |
| repository root (`admission.repo_root(workspace)`) | `target` |
| `base_revision` | `base` |
| `writable_paths` | `writable` |
| `branch` | `branch` |
| `worktree` | `cwd` |
| `lease_epoch` (new additive record field, `Int?`) | the claim epoch (`1` on first claim, +1 per re-claim or takeover) |
| `worker` (existing record field) | `<lease>/<name>` of the current attempt's `xd.worker` |

- `admit(home, child_id, record, store, scope_ok, reason)` is the admission gate: on first admission it submits the `xd.lease` root with `LeaseInput{v: 1, cwd: worktree, holder: child_id, target, base, writable, branch, scope_ok: true, reason: null}`; the first `Advance` commit writes `state: "held", epoch: 1` with holder, epoch and lane in one transaction (BR-04). On a later admission of a free record it sends the `claim` command and the lane returns at `epoch + 1`; a record already held by the same child at the recorded epoch is returned as it is (idempotent resume). `scope_ok: false` (or a refused claim) fails and leaves the xd record `state: "free"` with `holder`/`target`/`base`/`branch` null and `refused: <reason>`: no lane is created. A held record refuses a second child on the same worktree and names its holder. A finished (`cancelled`/`faulted`) lease record is never reclaimed: records are not reused, use a fresh store.
- The claim epoch is written to `ChildRecord.lease_epoch` after every successful `admit`. `lease_epoch` is additive: legacy `v: 1` records decode with `lease_epoch: null`, and the native path never sets it.
- `record_finish` clears `record.lease` exactly as on the native path; `lease_epoch` and `worker` are kept as the last attempt's lease detail so a later release is fenced at that epoch.
- `release(home, child_id, store, holder, epoch)` sends `release{epoch, holder}` only when the record is held by the expected holder (`child_id` unless given, e.g. after a takeover) at the expected epoch (`lease_epoch` unless given); a free record, another holder or a stale epoch is a no-op returning the unchanged state. xd ignores a late `release` whose epoch or holder does not match, and keeps the epoch for the next claim.
- `takeover(home, child_id, new_holder, store, expected)` (BR-06): refuses a stale expected epoch, stops every live `xd.worker` below the lease by identity first (worker.stop), sends `takeover{epoch, holder: new_holder, target, base, writable, branch, scope_ok: true}` (the committed state moves to `new_holder` at `epoch + 1`), writes `lease_epoch` and clears `worker` on the child record, and reconciles an active child record as a dead runner (`failed`, `runner process is gone`). The xd store fences the old holder and epoch: an old worker ending never releases a later claim. XFX's own owner handoff (`owner`/`owner_history`) is recorded by the next mutating call (`begin_next` on resume).

## Worker supervision (`xd.worker`)

- `spawn_worker(home, child_id, lease, epoch, holder, argv, cwd, log, store, poll_ms)` validates that the `xd.lease` is held by that holder at that epoch, sends a `worker` command with `WorkerRequest{v: 1, name: "w-<attempt>", argv, cwd, log, poll_ms: 1000}` (a fresh name per attempt), drives the lease until the `xd.worker` child `<lease>/w-<attempt>` exists and its launch settled, and records `record.worker = "<lease>/<name>"` plus the launched identity in `record.run` (`pid`, `start`, `start_ms` from xd's `WorkerState`; `start` is the kernel start time in ms). The child runner's own `mark_running` may then record its own pid/start, which is the same process group.
- `spawn_child(home, child_id, store)` derives the launch from the held lease (`state.holder`, `state.epoch` must equal `lease_epoch`), the child's worktree, and the XFX runner command:
  - `argv = [<xsh>, <src>/entry_subagent.xsh, "--", <home>, <child id>]` (`session.child_process.runner_argv`, absolute; the worker launch runs `/bin/sh -c` in a new session with the inherited environment);
  - `cwd = worktree`;
  - `log = <home>/sessions/v2/<child id>/runner.log` (xd's worker launch truncates the log at launch; the wrapper writes the exit status to `<log>.exit`);
  - `poll_ms = 1000`.
- Worker state comes from xd's `WorkerState` (`phase` launching/running/checking/stopping, `pid`, `start`, `log`, `exit` file, `log_bytes`, `rss_bytes`) and the final outcome (`phase` exited/stopped/failed/cancelled, `exit` code, `stopped`/`gone`/`reused`).
- A worker ends when its poll observes the recorded identity gone, or when cancelled. `delegate.drive` releases the lease when the watched worker ends while its lease is still held by the worker's holder at the worker's claim epoch; an older worker never frees a later claim.

## Status, release and crash recovery

- `status(home, child_id, store)` drives the worker record one fresh poll observation (waiting at most to its next `poll_ms` deadline, never past 6 s), then lets xd finalize: a worker that ended releases its lease when still held at its holder and epoch. It reconciles an active child record from the ended `WorkerState` (`worker_ended`: `failed` with `runner process is gone`, or `cancelled` when cancellation was requested; `run` and `lease` cleared, `last_run` kept) instead of consulting the host process table, and returns the combined `Snapshot` (lease state/epoch/holder/refused/target/base/branch, worker phase/pid/start/exit/log/log_bytes/rss_bytes/alive/note, child state/error).
- In an opted-in session, `subagent status` and `subagent wait` call `status` through `session.child_process.xd_status` when the record has an `xd.worker`; `subagent list` stays on the recorded state and the native process-table reconcile.
- Killing the worker process group (crash) leaves the child record active until `status` (or a later wait/status in an opted-in session) observes the worker gone, reconciles the record `failed`, and releases the lease. The child journal keeps its pending turn (`store.inspect` reports `Awaiting`); a later `start` with the session resumes the child (a new claim at the next epoch and a fresh `w-<attempt>` worker), and the journal records `turn_interrupted` before the resumed turn.
- `release(home, child_id)` is the explicit release at a terminal state; a completed child's lease stays held in the xd store until an explicit `release`, an owner call `status`/`wait` that drives its worker to done, or `delegate.drive` reaches the worker's end. Nothing releases a lease by timeout.
- `drive(store, name)` runs `delegate.drive(owner, name, Options(stop_on_idle: true, store_path: null))` as one short owner process and returns the xd `Report` (done/idle, kind, verdict, outcome, due): the shape of an XFX owner loop or a helper CLI (`xd_delegate_cmd.xsh -- drive STORE NAME`).

## Cancellation

- `subagent cancel` on an opted-in scoped child writes the cancel marker and waits the usual grace period. A runner that settles gracefully ends `cancelled`, and the xd lease is released. If the grace elapses, XFX calls the adapter's `cancel_child`: the child record is marked cancelled, `runtime.cancel` cancels the `xd.worker` record, the worker's compensating `worker.stop` effect signals the recorded process group and process with `KILL` only when the recorded `pid`+`start` identity still matches (never a reused pid), the worker ends `cancelled`/`stopped`, the child record is reconciled `cancelled`, and the lease is released (worker-done auto-release). If the xd call fails, `child.cancel` falls back to the native identity-checked TERM/KILL stop.
- `cancel(store, target, reason)` is the raw xd wrapper: `runtime.cancel` on a lease or worker target, then drive the target and its descendants to done. Cancelling a lease reaches every worker below it; each worker stops by identity first.

## What XD owns and what XFX owns

- XD: the durable `xd.lease` and `xd.worker` records, the claim/refusal/takeover/release commits, epoch fencing, launch-once reconciliation by process identity, polling deadlines, log size and RSS observations, stop by recorded identity, cancellation of a lease tree.
- XFX: the child record and state machine, admission policy (writable paths, base revision, branch, attempt limit), worktree creation and scope enforcement, prompts, system prompts, steering, questions, routes and fallback memory, provider calls, child session journal, `owner`/`owner_history`.
- `xd.lease`/`xd.worker` store small identifiers, paths, argv and process facts only: no prompts, system text, provider URLs/models or tool output enter the xd records.

## Limits

- The release archive does not ship `integrations/xd`; XD delegation is for checkouts and qualification runs with xd on the module path. `XFX_XD_STORE` in an archive build fails closed with the typed `xd delegation is unavailable` error.
- Only scoped background attempts use XD: unscoped children and synchronous `spawn`/`resume` (including a synchronous resume of a scoped child) stay on the native path and do not claim or submit an `xd.worker`.
- No automatic release at child completion by the runner: the lease stays held in the xd store until an explicit `release`, a `status`/`wait` driving the worker record, or an owner `delegate.drive` to the worker's end. A lease with no further owner call stays held across process death (by design, BR-02) and is recovered by `status`, `release` or `takeover`.
- `subagent list` does not sync from the xd store (it shows the recorded state and the native dead-runner reconcile); `status`/`wait` do.
- `runner.log` is truncated at each XD worker launch (one log per attempt); exit status is in `<log>.exit`. The xd worker launch runs under `/bin/sh` in a new session and needs a host that lists processes (`process.list()`); without it launches fail (`NotApplied`).
- One xd owner at a time per store: concurrent adapter calls collide (`Held`); each adapter call drives the store only with `stop_on_idle: true` and no gate socket.
- A cancelled or faulted `xd.lease` record is finished forever; a worktree needs a fresh store to be claimed again after its lease record was cancelled.
- `KILL` stops the worker's process group and session; a descendant that creates its own session escapes, as with any process-group kill. A pid reused between the identity check and the signal can still be signalled.
- Takeover stops live workers of the previous holder by identity; it does not wait for an in-flight turn to commit. The xd takeover is an explicit adapter call (`xd_delegate.takeover` / `xd_delegate_cmd.xsh -- takeover`); the `subagent` tool has no takeover action.

## Run the evidence

```sh
cd <xfx checkout>
XD=${XD:-$HOME/repos/laputa-systems/xd}   # xd checkout at 6dea363 (head 9079d89)
MOD="$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a"
XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD:$PWD/src:$PWD/integrations/xd/src:$XD" \
  TMPDIR="$PWD/.work/tmp" .work/tmp/xsh/target/debug/xsh integrations/xd/tests/delegate.xsh
```

`integrations/xd/tests/delegate.xsh` is a plain `xsh` fixture (not a `xsht` test), one `XD <scenario> ok` line per scenario:
`claim`, `worker_turn`, `release_late`, `scope_refusal`, `second_child_refused`, `cancel_xd`, `cancel_action`, `takeover`, `crash_recovery`.
It uses a temp git repository, a scripted loopback provider and real XFX child runners (`entry_subagent.xsh`) launched by `xd.worker`.

CLI (`integrations/xd/src/xd_delegate_cmd.xsh -- <op> ...`, one JSON line on stdout):
`admit STORE HOME CHILD`, `spawn STORE HOME CHILD [POLL_MS]`, `release STORE HOME CHILD [EPOCH]`, `takeover STORE HOME CHILD NEW_HOLDER [EPOCH]`, `status STORE HOME CHILD`, `cancel-worker STORE HOME CHILD [REASON]`, `cancel STORE TARGET REASON`, `drive STORE NAME`.

## Evidence and gaps

- Adapter: `integrations/xd/src/xd_delegate.xsh` (module `xd_delegate`) — `store_of`, `admit`, `spawn_worker`, `spawn_child`, `release`, `takeover`, `cancel`, `cancel_child`, `status`, `drive` and the `WorkerView`/`Spawned`/`Snapshot`/`CancelReport` types.
- XFX seam: `src/session/child_process.xsh` (`runner_argv`, `xd_enabled`, `xd_store`, `xd_call`, `xd_admit`, `xd_spawn`, `xd_release`, `xd_cancel_worker`, `xd_status`); `src/session/child.xsh` (`ChildRecord.lease_epoch`, `record_lease_epoch`, `record_takeover`, `mark_cancel`, `worker_ended`, the `cancel` xd branch); `src/composition/child.xsh` (admit+spawn on scoped background starts, `xd_synced` on `status`/`wait`, `worker` in the snapshot).
- Not wired: a model-facing handoff action (the new parent session resumes the child through `start` with `session` after an explicit `xd_delegate.takeover`), owner-loop supervision in the parent process beyond the status/wait sync, and a host-side release trigger if no further `status`/`wait`/`release` call ever runs.
