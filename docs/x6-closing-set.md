# X6 closing set (proposal — freeze requires coordinator and owner approval)

Status: **proposed**, not yet admitted. X6 is a separate new provider profile (the owner text in [roadmap.md](roadmap.md#x6--chatgpt-subscription-provider-and-codex-retirement-qualification-owner-direction) and [x6-chatgpt-subscription.md](x6-chatgpt-subscription.md)); it does not change FX-parity denominators. Its closing set is [dev/x6-closing.json](../dev/x6-closing.json), run by [dev/closing.xsh](../dev/closing.xsh).

## Scope

17 offline cases over the subscription provider surface: sign-in flow offline fixtures (authorize URL, PKCE, ID-token claim and RS256 signature validation), token lifecycle (private credential store, redaction, refresh rotation, logout clearing, account-bound cache), model discovery/entitlements and plan limits, Responses projection and stream decoding, cache telemetry and epochs, the keyless worker/broker boundary, and typed refusals. Each case is bound to an exact native test; a missing or non-passing test is reported as `unsupported` with its reason.

## How to run

```
make x6-closing
# or: X1_ROOT=$PWD TMPDIR=$PWD/.work/tmp .work/tmp/xsh/target/debug/xsh dev/closing.xsh -- x6 "$PWD" "$(git rev-parse HEAD)" "" tests-only
```

The runner writes one JSON report with `version: 1`, `milestone: "x6"`, `subject`, `evaluator` and `corpus` digests over the runner, manifest and all `tests/*.xsh`, the 17 X6 rows, `unmet`, and `closing: {cases, native, test_status}`.

## X6 cases

| Case | Profile | Native test | Expected observation |
| --- | --- | --- | --- |
| `x6:sign-in-authorize-url` | auth | `tests/subscription-auth.xsh::subscription_authorize_url_and_token_validation` | Authorize URL parameters, PKCE pair, ID-token claim and signature validation, bad alg/kid/nonce/audience/issuer rejected |
| `x6:sign-in-store-redact` | auth | `tests/subscription-auth.xsh::subscription_login_stores_private_credentials_and_status_redacts_tokens` | Login stores private 0600 credentials; status redacts tokens and clears on logout |
| `x6:sign-in-failure` | auth | `tests/subscription-auth.xsh::subscription_login_failure_stores_nothing_and_reports_failure` | Failed verification stores nothing and reports failure |
| `x6:token-lifecycle-broker` | auth | `tests/subscription-auth.xsh::subscription_broker_forwards_responses_and_rotates_refresh_token` | Broker forwards Responses and rotates the refresh token; refresh lock/serialization |
| `x6:entitlement-catalog` | entitlement | `tests/subscription-models.xsh::subscription_catalog_parse_filters_and_preserves_order` | Catalog parser filters visibility=list, preserves order, rejects malformed rows |
| `x6:entitlement-models-cache` | entitlement | `tests/subscription-models.xsh::subscription_models_command_caches_and_refreshes` | models CLI fetches once, reuses cache, refreshes, account-bound cache cleared on account switch |
| `x6:responses-projection` | responses | `tests/subscription.xsh::subscription_projection_builds_responses_request` | Responses request projection shape and forbidden fields omitted |
| `x6:responses-ask-e2e` | responses | `tests/subscription.xsh::subscription_ask_end_to_end_through_loopback_broker` | End-to-end CLI turn over loopback broker with tool round trip and observed usage rows |
| `x6:responses-config` | responses | `tests/subscription.xsh::subscription_rejects_bad_configuration` | Non-loopback/protocol/auth/missing-key bad configuration rejected |
| `x6:keyless-boundary` | boundary | `tests/subscription.xsh::subscription_worker_shell_cannot_read_broker_key` | Worker shell cannot read XFX_BROKER_KEY; key absent from results, logs, observe |
| `x6:typed-refusals` | refusal | `tests/subscription.xsh::subscription_cli_reports_typed_provider_stops` | Typed provider stops reach CLI JSON stop_code/stderr and ACP refusal errorCode |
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

The freeze is only valid after independent review (River DeepSeek reviewer record) approves this manifest, the runner and the report at the exact candidate head, and the coordinator/owner checkpoint admits the set. Until then X6 is "implementation landed, closing set proposed, not yet qualified".

## Run evidence (pre-freeze, at a9e4d44)

Run on Darwin arm64 at main `a9e4d44`: subject `a9e4d447c7d6170b1c5b3244f31795ecbd39df40` -> closing 17/17 native, `test_status` 0. Report SHA-256 `af074be270eb7dc19550f8fb363f78b05f90d85b2dc7bd11f07893d83569b56d`, corpus `2c8c852ba35416523c1ca17fd5ad58ab60d30241394bc400187cd177895d1793`, evaluator `e39f095177dc736a6bd3a1def8cbaec9fd1203de677e6ff785fb8575def2adae`. Evidence for the freeze request; admission requires the independent River review and the coordinator/owner checkpoint.
