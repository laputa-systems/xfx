# D4 — optional xd durable driver for XFX turns

Pins: XFX `7eb48b3a22f7e8ed52d6ddb08e8da702ba57a299` (branch `feat/xd-driver`); xd `eafe3accd6fe457536afd66d8de905e5152d7f98` (`main`; the fixture also passed on `d09b4f97`). Optional integration: no xd import or change in `src/`, `tests/`, `dev/`, `xsht-config.ini`, `Makefile` or `conformance/`.
## Placement

- `integrations/xd/src/xd_driver.xsh`: module `xd_driver`; imports `xd.*`, `turn.step`, `turn.exec`, `session.checkpoint`, `permission.rules`, `mcp.children`.
- `integrations/xd/tests/driver.xsh`: plain `xsh` fixture (not a xsht test), one `D4 ... ok` line per scenario, non-zero on failure; loopback provider, no network or credentials.
## Mapping

| XFX `turn.step` | xd `xd.model` |
| --- | --- |
| `Submit`/`Tool(effect)` | `Move.Perform(Ref, Request(operation = effect.operation, payload = EffectMeta, policy = Once/Keyed/Repeatable, attempts 3, delay 100 ms))` |
| `Permission(request)` | `Move.Await(Ref, ["permit-" + sha256(session + "\n" + request.id)[0..48]], now + timeout)`; signal `allow`/`deny`/`stop`/`cancel`; `Expired` or unknown -> deny |
| `Finish(outcome)` | `Move.Finish(Outcome(verdict: EndTurn->Completed, Cancelled->Cancelled, Refused/MaxTurnRequests/MaxTokens->Failed, value = outcome))` |
| `Cancel(view)` | `step.cancel` -> `Finish(Cancelled, cancelled outcome)`; pending XFX checkpoint aborted |
| `step.Finding` | `Applied`/`Rejected`/`NotApplied`/`Doubt` map 1:1 to `model.Applied`/`Rejected`/`NotApplied`/`Doubt` |
| Task | kind `xfx.turn` v1, root input `{session, prompt, home, config: step.Config}` |
## Durable layout and crash ordering

- Conversation and reducer state stay in the XFX compact checkpoint store `home/sessions/v2/<session>`.
  The xd checkpoint is a small `Ref` `{v, session, home, pending, phase, count, head, effect_id, effect_key,
  permission_id, permission_key}`; `Request.payload` is `EffectMeta` `{v, session, home, effect_id,
  effect_key, operation, decision, from_permission, call_id, before_inputs, before_outputs, before_step}`. No messages, provider bodies, headers or credentials enter xd checkpoints or payloads
  (fixture asserts none in config, task input, checkpoint or effect payloads).
- `Advance` commits `Perform` without writing the xfx boundary first. `Perform` reconstructs the effect from
  the resting checkpoint (or committed history + input) via `step.advance`, verifies id/key/operation, saves
  the boundary (`turn_pending`/`effect_pending`, `inflight`), runs `turn.exec`, folds and saves the resting
  state, then `settle`s xd. Permission saves the waiting state before `Move.Await`; `Finish` commits xd
  `Finish` first, then `checkpoint.commit` (`end_turn`) or `abort`; a task found `Done` re-finalizes idempotently.
- `Perform` first checks `reconcile_finding`, so an already recorded result settles xd without re-running the
  executor. `Reconcile`: no checkpoint/pending -> `NotApplied`; `inflight` equals this effect (or another)
  -> `Doubt`; provider submit still at the before-state -> `NotApplied`; post-settle state -> `Applied`
  reconstructed `Reply`/`ToolOutcome`; tool without a call record -> `NotApplied`; executor errors settle
  `Doubt` (unknown, waits for `resolve`). `Idle` sleeps in `gate.park` when `store_path` is set, else until
  `due` or returns an idle report. The driver holds the session `writer-<session>.lock`; crash injection
  closes the owner database and unlocks the xd owner lock.
- Limits: ACP/TUI/CLI integration, configured MCP child startup, live providers and SIGKILL subprocess crashes
  are not covered; the fixture uses interactive configs and in-process kills; xd recovery policy choices are
  those above (Once reconciles, Repeatable retries, unknown waits for `resolve`).
## Run

The XFX-pinned XSH `93f6b993363e156332401516cb284a055220232c` cannot load xd `gate.xsh`: `unknown module API unix.listen_stream` (line 46) and `unix.accept_stream` (line 78), exit 2. The fixture runs under xd's pinned XSH `5490e600653dcc7ff29de5d278e29ed51073e8ac`; neither pin changed. XFX `xsht check src tests dev` under the XFX-pinned `xsht` stays green (43 files, exit 0).
```sh
cd /Users/josh/repos/xfx/.work/wt/xd-driver
export PATH="$(cd /Users/josh/repos/laputa-systems/xd && dev/acquire):$PATH"
MOD=/Users/josh/repos/xfx/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb
XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD:$PWD/src:$PWD/integrations/xd/src:/Users/josh/repos/laputa-systems/xd" \
  xsh integrations/xd/tests/driver.xsh
```

```text
D4 parity ok
D4 baseline ok
D4 crash_after_commit_provider ok
D4 crash_after_commit_tool ok
D4 crash_after_call_provider ok
D4 crash_after_call_read ok
D4 crash_after_call_tool ok
D4 crash_after_settle ok
D4 crash_reconcile ok
D4 crash_after_finish ok
D4 unknown_before_call_provider ok
D4 unknown_before_call_tool ok
D4 repeatable_before_call_read ok
D4 permission_allow_after_restart ok
D4 permission_deny_after_restart ok
D4 permission_expired ok
D4 cancellation ok
```
