# D4 — optional xd durable driver for XFX turns

Pins: XFX `main` `a64cc959481cc648df865717b2847699ba67d21cf` (branch `feat/xd-driver` is based on `7eb48b3a22f7e8ed52d6ddb08e8da702ba57a299`); xd `eafe3accd6fe457536afd66d8de905e5152d7f98` (`main`; the fixture also passed on `d09b4f97`). Optional integration: no xd import or change in `src/`, `tests/`, `dev/`, `xsht-config.ini`, `Makefile` or `conformance/`.

## Placement

- `integrations/xd/src/xd_driver.xsh`: module `xd_driver`; imports `xd.*`, `turn.step`, `turn.exec`, `session.checkpoint`, `permission.rules`, `mcp.children`. Exports `options()`, `kinds()`, `turn_input()`, `permission_key()`, `drive()` and the value types/enums; there is no `settings()`.
- `integrations/xd/tests/driver.xsh`: plain `xsh` fixture (not a xsht test), one `D4 ... ok` line per scenario, non-zero on failure; loopback provider, no network or credentials.

## Mapping

| XFX `turn.step` | xd `xd.model` |
| --- | --- |
| `Submit`/`Tool(effect)` | `Move.Perform(Ref, Request(operation = effect.operation, payload = EffectMeta, policy = Once/Keyed/Repeatable, attempts 3, delay 100 ms))` |
| `Permission(request)` | `Move.Await(Ref, ["permit-" + sha256(session + "\n" + request.id)[0..48]], now + timeout)`; signal `allow`/`deny`/`stop`/`cancel`; `Expired` or unknown -> deny |
| `Finish(outcome)` | `Move.Finish(Outcome(verdict: EndTurn->Completed, Cancelled->Cancelled, Refused/MaxTurnRequests/MaxTokens->Failed, value = compact receipt {v:1, kind:"outcome", effect_id:"", key:"", digest: sha256(outcome.json)}))` |
| `Cancel(view)` | `step.cancel` -> `Finish(Cancelled, cancelled outcome)`; pending XFX checkpoint aborted |
| `step.Finding` / Task | `Applied` carries a compact receipt `{v:1, kind:"reply"|"tool", effect_id, key: effect_key, digest}` pointing at an XFX result record; `Rejected`/`NotApplied`/`Doubt` map 1:1 to `model.Rejected`/`model.NotApplied`/`model.Doubt`. Task kind `xfx.turn` v1, root input `{v:1, session, home}` (a small reference; the request lives in XFX) |

## Durable layout and crash ordering

- Conversation and reducer state stay in the XFX compact checkpoint store `home/sessions/v2/<session>`: `checkpoint.json`, the config blob, transcript entries and `blobs/<digest>`. The driver adds small mode-0600 records beside `checkpoint.json`: `request.json` (`{v:1, session, prompt, config: step.Config, turn}`, written by `turn_input`; `turn` is a fresh 32-hex per-turn id), `outcome.json` (`{v:1, session, outcome: step.Outcome}`, written before xd `Finish`), and `effect-<turn>-<effect_key>.json` (`{v:1, session, turn, effect_id, key, kind, value: Reply|ToolOutcome}`, written before xd settle). Commit and abort delete `effect-*.json`; `Report.outcome` is loaded from `outcome.json`, never from an xd value.
- The xd checkpoint is a small `Ref` `{v, session, home, turn, pending, phase, count, head, effect_id, effect_key, operation, call_id, before_inputs, before_outputs, before_step, permission_id, permission_key}`; `Request.payload` is `EffectMeta` `{v, session, home, turn, effect_id, effect_key, operation, decision, from_permission, call_id, before_inputs, before_outputs, before_step, request_id, cache_epoch}`; for `provider.submit` effects `request_id` and `cache_epoch` are copied as opaque strings (or null) from the resting XFX checkpoint (`request_id` is the X6 provider response id settled before this submission, `cache_epoch` the `e1-<12 hex>` request-identity epoch), and tool effects carry null. Effect results and the task value are compact receipts; no prompts, system messages, provider URLs or models, tool output, assistant text, permission rules or credentials enter xd task input, checkpoints, payloads, results or values. Every fixture value stays under 2 KiB; the oversized fixture holds >64 KiB assistant and tool text in XFX while xd values stay small; the 64 KiB `xd.model.VALUE_BYTES` limit is never approached.
- `Advance` commits `Perform` without writing the xfx boundary first. `Perform` reconstructs the effect from the resting checkpoint (or committed history + input) via `step.advance`, verifies id/key/operation, saves the boundary (`turn_pending`/`effect_pending`, `inflight`), runs `turn.exec`, writes the XFX result record, folds and saves the resting state, then `settle`s xd with the compact receipt. Permission saves the waiting state before `Move.Await`; `Finish` writes `outcome.json` and commits xd `Finish` first, then `checkpoint.commit` (`end_turn`) or `abort`; a task found `Done` re-finalizes idempotently.
- `Perform` first checks `reconcile_finding`, so an already recorded result settles xd without re-running the executor. Records are scoped to the turn id in both filename and `turn` field; a stored record is trusted only when `inflight` is this effect, or when the checkpoint already reflects the settled effect and the record matches effect id, key, kind and the restored state's stop/step/inputs/outputs. `Reconcile`: no checkpoint/pending -> `NotApplied`; `inflight` equals this effect with no result -> `Doubt`, with a stored result -> `Applied` receipt; `inflight` another effect -> `Doubt`; submit before-state -> `NotApplied`; reflected tool without a call record -> `NotApplied`; executor errors settle `Doubt` (unknown, waits for `resolve`).
- `Settled(finding)` with `inflight` set folds the finding (resolving a compact receipt through its XFX result record, or accepting a full operator `resolve Applied` value whose record is then persisted). With `inflight` unset, the driver verifies the checkpoint reflects the settled effect and that the recorded reply/outcome matches its stop/step/inputs/outputs (so `MaxTokens`/`MaxTurnRequests` with no appended message fold legitimately); a finding that cannot be folded fails closed, preserving any existing stop/text and otherwise saving terminal `Refused`, and advances to `Finish`, never re-awaiting a consumed or lapsed permission key and never faulting the task.
- `Idle` sleeps in `gate.park` when `store_path` is set, else until `due` or returns an idle report. The driver holds the session `writer-<session>.lock`; crash injection closes the owner database and unlocks the xd owner lock.
- Limits: ACP/TUI/CLI integration, configured MCP child startup, live providers and SIGKILL subprocess crashes are not covered; the fixture uses interactive configs and in-process kills. An operator `resolve Applied` for an unknown effect supplies a full `Reply`/`ToolOutcome`, bounded by xd's 64 KiB value limit; driver settlements use compact receipts. The xd repository is unchanged, so its `docs/xfx-boundary.md` still records the earlier Gate X pin.

## Run

XFX pins `12ec751eb459b63b7dc98f3336f4f07507a530ba` (it carries `unix.listen_stream`/`unix.accept_stream` for xd `gate.xsh` and the verifier fix `52c07fac`); xd still pins `52c07face589edfd1638557c3671e714f11185bc`, and the fixture runs under the xfx-pinned pair with no fixture-only runtime difference. `xsht check src tests dev bootstrap dev` and `lint` exit 0; `xsh integrations/xd/tests/driver.xsh` prints the 28 `D4 ... ok` lines below.

Clean-clone reproduction (verified on macOS arm64; digests are pinned in `sources.lock.json` and `bootstrap/buildlib-tasks.lock`; pick the host `target`):

```sh
cd <xfx checkout>
XD=${XD:-$HOME/repos/laputa-systems/xd}   # xd checkout at eafe3ac
export PATH="$(cd "$XD" && dev/acquire):$PATH"
target=aarch64-apple-darwin                # or aarch64-linux-musl, x86_64-linux-musl
release=xsh-release-12ec751eb459b63b7dc98f3336f4f07507a530ba-$target
mkdir -p .work/tmp
curl -fL -o ".work/tmp/$release" "https://github.com/laputa-systems/xsh/releases/download/release-12ec751eb459b63b7dc98f3336f4f07507a530ba/$release"
chmod +x ".work/tmp/$release"
TMPDIR="$PWD/.work/tmp" ".work/tmp/$release" dev/modules.xsh -- "$PWD" "$PWD/conformance/x3/xmcp-modules.zip" "$PWD/.work/tmp/$release" "$PWD/.work/tmp/x3-modules-cache"
MOD="$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb"
XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD:$PWD/src:$PWD/integrations/xd/src:$XD" \
  xsh integrations/xd/tests/driver.xsh
```

`dev/modules.xsh` verifies archive `5a3a2660...` and the runtime digest from `bootstrap/buildlib-tasks.lock`, then builds the 14-file XMCP module tree offline from `conformance/x3/xmcp-modules.zip`; a scratch rebuild under `.work/tmp` matched the existing cache byte for byte. `make modules` is the equivalent repo target but also needs `make tools` (a clean `.work/tmp/xsh` checkout at `93f6b993...` and the runtime asset under `.work/tmp`).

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
D4 max_tokens ok
D4 max_turn_requests ok
D4 repeat_call_after_commit ok
D4 repeat_call_after_abort ok
D4 parity_permission ok
```
