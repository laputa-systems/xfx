# Headless CLI

Use the pinned XSH pair from the [roadmap](../docs/roadmap.md). Start in a disposable workspace with a private, absolute FX_HOME directory. Set its settings.json to the following and substitute the port and model of an authorized loopback fixture.

```json
{
  "provider": "omlx",
  "models": {"omlx": "local-model"},
  "providers": {
    "omlx": {
      "protocol": "openai-chat-completions",
      "base_url": "http://127.0.0.1:8080/v1",
      "auth": {"type": "none"}
    }
  },
  "permission": {"read": {"note.txt": "allow"}}
}
```

```sh
export FX_HOME
unset XSH_MODULE_PATH
"$xfx/.work/tmp/xsh/target/debug/xsh" "$xfx/src/main.xsh" -- ask --json --provider omlx --model local-model --effort low -- "$prompt"
```

Supply `--resume ID` using the returned session_id or `--no-save` for an ephemeral turn. A named profile selects FX_HOME/profiles/NAME. Flags override FX_PROVIDER and FX_MODEL, then settings supply the default. The selected model must match the provider's configured model. The compatibility version is 0.0.21. Use `--stream-events` for turn, tool and result JSON lines. An invalid ask returns 2, a failed turn returns 1, and interrupt returns 130.

Only credential-free loopback fixtures are admitted. OpenCode Go and oMLX use Chat Completions. OpenRouter restricts the model, effort, fallback, price and data handling. Gateway requires explicit selection and uses its v4 text protocol. No Gateway tools are advertised. A first HTTP 429 with Retry-After 0 permits one immediate retry. Subsequent tool steps cannot retry. Receipts add reported usage across submissions. A tool reply may omit usage, so the sum can exclude unreported tokens. No background calls are issued.

The only tool reads a regular workspace file up to 16 KiB. An exact allow map narrows scope. The string allow grants the whole workspace. Unknown decisions deny. Keep private state and secrets outside the workspace. The test harness adds a host sandbox. Direct execution relies on the caller for process isolation.

The CLI uses the default SIGINT and SIGTERM dispositions. There is no child process or background queue to drain. The pinned XSH evaluator intercepts a self-signal while its hook is active and reports cleanup escalation (exit 3). Consequently Ctrl-C terminates immediately without a cleanup notice. Atomic publication protects the last complete journal, though a killed writer may leave an unpublished temporary file. Revisit cooperative cancellation before adding supervised children or when XSH can re-raise from its hook.

One writer holds a session-specific lock. Each session binds a workspace, model and provider. The private 512 KiB journal stores full conversation snapshots before each submission, before each effect and at completion. Atomic replacement preserves the prior prefix on failed publication. Interrupted sessions with outstanding work require inspection. Start a fresh session instead of replaying an unknown effect. Pilot histories lack these bindings.

## Reproduce the gate

Use Darwin arm64 with the [vertical proof](vertical.md) tool and FX pins, Node 26.14.0 at ~/.local/bin/node, and joshuarli/usr commit 2a7269884d8b01d453c65205d27b83fb2aea9dcb available locally. The supervisor fixture extracts its CLI adapter, policy, admission script and host registry from Git. The usr adapter verifies a sandbox launcher which invokes the pinned XSH runtime and candidate source. The installed FX binary and source build run separately. The application has no Node dependency.

The disk-full case also requires the pinned static Linux arm64 XSH at .work/tmp/linux/target/debug/xsh and the local ctrs Docker context with the strace image identified in dev/headless.ts. Both are digest checked. The container runs without networking, injects ENOSPC into the journal rename and must leave exactly one valid creation record. This probe covers a write failure only.

For a fresh replay, prepare a separate clean checkout with local main at the baseline revision recorded in the report and the candidate object available locally. The original controller and reports remain in Git. Use the same dependencies as the coordinator. The trust and score stores must be absent before initialization.

```sh
make check baseline modules
make init status next
make brief claim UNIT=headless
make controls
for unit in vertical foundation provider storage reducer permission tools cli
do
  make unit UNIT="$unit" CANDIDATE="$head" || exit 1
done
make sweep CANDIDATE="$head"
```

Each unit runs the full integration suite and checks its own required IDs. The single claim covers the path union because replacing the pilot entry and moving its behavior must land atomically. dev/units.json retains the individual contracts. The original eight projections are compared directly with both FX binaries. The additional cases combine binary comparisons, real usr supervision and explicit protocol, failure and safety assertions. dev/projections.json freezes normalized observations after assertions on the actual dynamic values. An unsupported row receives no credit.

For an authorized landing, take the nonce from the claim. Obtain an independent read-only review bound to both the exact candidate and the generated controller. Retain the bridge evidence privately.

```sh
make accept UNIT=headless CANDIDATE="$head" LEASE="$nonce" REVIEW="$review"
make land UNIT=headless CANDIDATE="$head" LEASE="$nonce" REVIEW="$review"
make sweep
make qualify REVIEW="$review"
```

Check that the score store main equals the candidate before fast-forwarding the primary checkout. Save both reports from refs/hillclimb/reports in the score store to retain the individual case digests.
