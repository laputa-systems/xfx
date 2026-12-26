# X6 closing set (frozen)

Status: **frozen as its own 17-case profile** — admitted denominator **17 rows** (no prior; it does not change FX-parity denominators). X6 is a separate new provider profile (the owner text in [roadmap.md](roadmap.md#x6--chatgpt-subscription-provider-and-codex-retirement-qualification-owner-direction) and [x6-chatgpt-subscription.md](x6-chatgpt-subscription.md)); its closing set is [dev/x6-closing.json](../dev/x6-closing.json), run by [dev/closing.xsh](../dev/closing.xsh).

## Scope

The runner calls `xsht test --exact-id ... --jobs 4 --events-jsonl ...`.

17 offline cases over the subscription provider surface: sign-in flow offline fixtures (authorize URL, PKCE, ID-token claim and RS256 signature validation), token lifecycle (private credential store, redaction, refresh rotation, logout clearing, account-bound cache), model discovery/entitlements and plan limits, Responses projection and stream decoding, cache telemetry and epochs, the keyless worker/broker boundary, and typed refusals. Each case is bound to an exact native test; a missing or non-passing test is reported as `unsupported` with its reason.

## How to run

```
make x6-closing
# or: X1_ROOT=$PWD TMPDIR=$PWD/.work/tmp .work/tmp/xsh/target/debug/xsh dev/closing.xsh -- x6 "$PWD" "$(git rev-parse HEAD)" "" tests-only
```

The runner writes one JSON report with `version: 1`, `milestone: "x6"`, `subject`, `evaluator` (SHA-256 over `dev/closing.xsh` and the manifest) and `corpus` (SHA-256 over all `tests/*.xsh`, the manifest, `dev/closing.xsh`, `dev/grade.xsh` and `dev/units.json`), the 17 X6 rows, `unmet`, and `closing: {cases, native, test_status}`.

## X6 cases

| Case | Profile | Native test | Expected observation |
| --- | --- | --- | --- |
| `x6:sign-in-authorize-url` | auth | `tests/subscription-auth.xsh::subscription_authorize_url_and_token_validation` | Authorize URL parameters, PKCE pair, ID-token claim and signature validation, bad alg/kid/nonce/audience/issuer rejected |
| `x6:sign-in-store-redact` | auth | `tests/subscription-auth.xsh::subscription_login_stores_private_credentials_and_status_redacts_tokens` | Login stores private 0600 credentials; status redacts tokens and clears on logout |
| `x6:sign-in-failure` | auth | `tests/subscription-auth.xsh::subscription_login_failure_stores_nothing_and_reports_failure` | A failed login leaves no tokens in credentials.json and reports failure |
| `x6:token-lifecycle-broker` | auth | `tests/subscription-auth.xsh::subscription_broker_forwards_responses_and_rotates_refresh_token` | Broker forwards Responses and rotates the refresh token with a replacement refresh token |
| `x6:entitlement-catalog` | entitlement | `tests/subscription-models.xsh::subscription_catalog_parse_filters_and_preserves_order` | Catalog parser filters visibility=list, preserves order, rejects malformed rows |
| `x6:entitlement-models-cache` | entitlement | `tests/subscription-models.xsh::subscription_models_command_caches_and_refreshes` | models CLI fetches once, reuses cache, refreshes, account-bound cache cleared on account switch |
| `x6:responses-projection` | responses | `tests/subscription.xsh::subscription_projection_builds_responses_request` | Responses request projection shape and forbidden fields omitted |
| `x6:responses-ask-e2e` | responses | `tests/subscription.xsh::subscription_ask_end_to_end_through_loopback_broker` | End-to-end CLI turn over loopback broker with tool round trip and observed usage rows |
| `x6:responses-config` | responses | `tests/subscription.xsh::subscription_rejects_bad_configuration` | Non-loopback HTTPS and wrong-protocol settings are rejected |
| `x6:keyless-boundary` | boundary | `tests/subscription.xsh::subscription_worker_shell_cannot_read_broker_key` | Worker shell cannot read XFX_BROKER_KEY; key absent from results, session log and observe output; Authorization header only on the broker hop |
| `x6:typed-refusals` | refusal | `tests/subscription.xsh::subscription_cli_reports_typed_provider_stops` | CLI JSON stop_code and stderr carry the typed provider stop for a 429 limit and an SSE response.failed |
| `x6:provider-failures-limits` | refusal | `tests/subscription.xsh::subscription_surfaces_provider_failures_and_limits` | Provider failures and plan-limit stops surface with typed codes |
| `x6:cache-epoch` | cache | `tests/telemetry.xsh::cache_epoch_tracks_prefix_identity` | Cache epoch derived from request prefix identity |
| `x6:cache-telemetry-flow` | cache | `tests/telemetry.xsh::provider_identity_and_cache_telemetry_flow_through_checkpoint_and_observation` | Identity and cache telemetry flow through checkpoint and observation |
| `x6:cache-pending-aborted` | cache | `tests/telemetry.xsh::pending_usage_is_marked_interrupted_and_abort_keeps_it_aborted` | Pending rows interrupted; aborted rows stay aborted |
| `x6:cache-conflicting-usage` | cache | `tests/telemetry.xsh::conflicting_response_identity_and_cache_usage_are_rejected` | Conflicting response identity and cache usage rejected |
| `x6:cache-legacy-log` | cache | `tests/telemetry.xsh::legacy_session_log_records_per_request_usage` | Legacy session log records per-request usage |

## Unmet rows and debt

- `x6:live-sign-in-consent` — G2 live sign-in and live subscription inference require owner consent; parked by principal (D7 live turn skipped)
- `x6:cache-hillclimb` — owner-budgeted cache hillclimb versus the incumbent Codex subscription harness runs only after full functional correctness and owner budget
- `x6:multi-host-cache` — separately approved multi-host cache cases are not offline-testable
- `x6:native-linux` — native Linux target qualification is X5 scope; Darwin arm64 run only

## Freeze and review

Frozen 2026-12-26: the coordinator sign-off (delivered through the Chief of Staff thread under the coordinator's standing authority) admitted X6 as its own 17-case profile, on the standing independent River DeepSeek review approval record: thread `ba364b78-2059-47ae-b3ad-d4a2602f4873`, reviewed head `64715fa47ca7b8c8ac7150d254f30b30aaf4d829`, controller `ae9fa2aa2ca1d4aa8ccb3a2fa6ce852ef54b8118d816e7ec6612ed910af9ad8b`, receipt `.work/river/ba364b78-2059-47ae-b3ad-d4a2602f4873.json`, evidence `cec1c90393313a3a8472b2f27d93b3ebef01f141eee79bfeccc7b318a320e01a`. `dev/closing.xsh`, `dev/x6-closing.json`, `dev/x4-closing.json`, `dev/grade.xsh` and `dev/units.json` are byte-identical to that reviewed head (`64715fa` is an ancestor of `main`). The final qualification run is recorded in `docs/roadmap.md` at the frozen tree. The unmet rows stay unmet/deferred until separately qualified; changing this manifest or the runner needs a new freeze.
