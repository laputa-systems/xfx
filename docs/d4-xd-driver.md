# D4 — optional xd durable driver for XFX turns

Pins: XFX `main` `a64cc959481cc648df865717b2847699ba67d21cf` (branch `feat/xd-driver` is based on `7eb48b3a22f7e8ed52d6ddb08e8da702ba57a299`); xd `eafe3accd6fe457536afd66d8de905e5152d7f98` (`main`; the fixture also passed on `d09b4f97`). Optional integration: no xd import or change in `src/`, `tests/`, `dev/`, `xsht-config.ini`, `Makefile` or `conformance/`.

## Placement

- `integrations/xd/src/xd_driver.xsh`: module `xd_driver`; imports `xd.*`, `turn.step`, `turn.exec`, `session.checkpoint`, `permission.rules`, `mcp.children`.
- `integrations/xd/tests/driver.xsh`: plain `xsh` fixture (not a xsht test), one `D4 ... ok` line per scenario, non-zero on failure; loopback provider, no network or credentials.

## Mapping

| XFX `turn.step` | xd `xd.model` |
| --- | --- |
| `Submit`/`Tool(effect)` | `Move.Perform(Ref, Request(operation = effect.operation, payload = EffectMeta, policy = Once/Keyed/Repeatable, attempts 3, delay 100 ms))` |
| `Permission(request)` | `Move.Await(Ref, ["permit-" + sha256(session + "\n" + request.id)[0..48]], now + timeout)`; signal `allow`/`deny`/`stop`/`cancel`; `Expired` or unknown -> deny |
| `Finish(outcome)` | `Move.Finish(Outcome(verdict: EndTurn->Completed, Cancelled->Cancelled, Refused/MaxTurnRequests/MaxTokens->Failed, value = compact receipt {v:1, kind:"outcome", effect_id:"", key:"", digest: sha256(outcome.json)}))` |
| `Cancel(view)` | `step.cancel` -> `Finish(Cancelled, cancelled outcome)`; pending XFX checkpoint aborted |
| `step.Finding` | `Applied` carries a compact receipt `{v:1, kind:"reply"|"tool", effect_id, key: effect_key, digest}` pointing at an XFX result record; `Rejected`/`NotApplied`/`Doubt` map 1:1 to `model.Rejected`/`model.NotApplied`/`model.Doubt` |
| Task | kind `xfx.turn` v1, root input `{v:1, session, home}` (a small reference; the request lives in XFX) |

## Durable layout and crash ordering

- Conversation and reducer state stay in the XFX compact checkpoint store `home/sessions/v2/<session>`:
  `checkpoint.json`, the config blob, transcript entries and `blobs/<digest>`. The driver adds small mode-0600
  records beside `checkpoint.json`: `request.json` (`{v:1, session, prompt, config: step.Config}`, written by
  `turn_input` before xd submit), `outcome.json` (`{v:1, session, outcome: step.Outcome}`, written before xd
  `Finish`), and `effect-<effect_key>.json` (`{v:1, session, effect_id, key, kind, value: Reply|ToolOutcome}`,
  written before xd settle). `Report.outcome` is loaded from `outcome.json`, never from an xd value.
- The xd checkpoint is a small `Ref` `{v, session, home, pending, phase, count, head, effect_id, effect_key,
  operation, call_id, before_inputs, before_outputs, before_step, permission_id, permission_key}`;
  `Request.payload` is `EffectMeta` `{v, session, home, effect_id, effect_key, operation, decision,
  from_permission, call_id, before_inputs, before_outputs, before_step}`. Effect results and the task value are
  compact receipts; no prompts, system messages, provider URLs or models, tool output, assistant text, permission
  rules or credentials enter xd task input, checkpoints, payloads, results or values. Every fixture value stays
  under 2 KiB and the oversized-turn fixture holds a >64 KiB assistant reply and >64 KiB tool output in XFX while
  xd values stay small; the 64 KiB `xd.model.VALUE_BYTES` limit is never approached by the driver.
- `Advance` commits `Perform` without writing the xfx boundary first. `Perform` reconstructs the effect from
  the resting checkpoint (or committed history + input) via `step.advance`, verifies id/key/operation, saves
  the boundary (`turn_pending`/`effect_pending`, `inflight`), runs `turn.exec`, writes the XFX result record,
  folds and saves the resting state, then `settle`s xd with the compact receipt. Permission saves the waiting
  state before `Move.Await`; `Finish` writes `outcome.json` and commits xd `Finish` first, then
  `checkpoint.commit` (`end_turn`) or `abort`; a task found `Done` re-finalizes idempotently.
- `Perform` first checks `reconcile_finding`, so an already recorded result settles xd without re-running the
  executor. `Reconcile`: no checkpoint/pending -> `NotApplied`; `inflight` equals this effect with no result
  record -> `Doubt`, with a stored result record -> `Applied` receipt; `inflight` is another effect -> `Doubt`;
  provider submit still at the before-state -> `NotApplied`; post-settle state or a stored result record ->
  `Applied` receipt (`Reply`/`ToolOutcome` reconstructed into an XFX result record when an older store lacks it);
  tool without a call record -> `NotApplied`; executor errors settle `Doubt` (unknown, waits for `resolve`).
- `Settled(finding)` with `inflight` set folds the finding (resolving a compact receipt through its XFX result
  record, or accepting a full operator `resolve Applied` value whose record is then persisted). With `inflight`
  unset, the driver verifies the checkpoint actually reflects a settled effect: the checkpoint `count`/`head`
  moved past the `Ref`, the state carries the reply/tool record, and an `Applied` receipt matches its XFX result
  record. A finding that cannot be folded fails closed: the driver saves a terminal `Refused` outcome and
  advances to `Finish`, never re-awaiting a consumed or lapsed permission key and never faulting the task.
- `Idle` sleeps in `gate.park` when `store_path` is set, else until `due` or returns an idle report. The driver
  holds the session `writer-<session>.lock`; crash injection closes the owner database and unlocks the xd owner
  lock.
- Limits: ACP/TUI/CLI integration, configured MCP child startup, live providers and SIGKILL subprocess crashes
  are not covered; the fixture uses interactive configs and in-process kills; xd recovery policy choices are
  those above (Once reconciles, Repeatable retries, unknown waits for `resolve`). An operator `resolve Applied`
  for an unknown effect supplies a full `Reply`/`ToolOutcome` value, so it is bounded by xd's 64 KiB value
  limit; driver settlements always use compact receipts. The xd repository is unchanged, so its
  `docs/xfx-boundary.md` still records the earlier Gate X pin.

## Run

The XFX-pinned XSH `93f6b993363e156332401516cb284a055220232c` cannot load xd `gate.xsh`: `unknown module API unix.listen_stream` (line 46) and `unix.accept_stream` (line 78), exit 2. The fixture runs under xd's pinned XSH `5490e600653dcc7ff29de5d278e29ed51073e8ac`; neither pin changed. XFX `xsht check src tests dev` under the XFX-pinned `xsht` stays green (43 files, exit 0). xd-pinned `xsht check integrations/xd/src/xd_driver.xsh integrations/xd/tests/driver.xsh` exits 0; `xsht lint` on the two integration files reports the linter's style warnings (the same class of existing warnings in untouched `src/` modules) and exits 1.
```sh
cd /Users/josh/repos/xfx/.work/wt/xd-driver
export PATH="$(cd /Users/josh/repos/laputa-systems/xd && dev/acquire):$PATH"
MOD=/Users/josh/repos/xfx/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb
XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD:$PWD/src:$PWD/integrations/xd/src:/Users/josh/repos/laputa-systems/xd" \
  xsh integrations/xd/tests/driver.xsh
```

```text
D4 parity ok
D4 parity_multi ok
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
D4 unknown_resolved_applied_provider ok
D4 unknown_resolved_applied_tool ok
D4 repeatable_before_call_read ok
D4 permission_allow_after_restart ok
D4 permission_deny_after_restart ok
D4 permission_expired ok
D4 permission_rejected_after_crash ok
D4 cancellation ok
D4 content_absence ok
D4 oversized_values ok
```
