# Frozen headless scope

The controller takes [plan.json](plan.json) from a trusted checkout. The corpus is the SHA-256 of [inputs.sha256](inputs.sha256) with the reference pins below. Check it with `sha256sum -c conformance/inputs.sha256` in that checkout. Changing a case, fixture, pin or disposition requires an independently reviewed new epoch. Copying a worker's checksum file would defeat this check.

Each string is a profile and local ID separated by one colon. All 100 are required. The [vertical proof](vertical.md) covers eight on Darwin arm64. The [headless candidate](x2/accepted.json) passed all 65 cases on the expanded controller and was independently approved by Muse Code, accepted, landed and qualified on Darwin arm64. The [X3 candidate](x3/accepted.json) passed all 100 cases on the X3 controller, retaining the 65 earlier IDs and adding the 35 MCP, ACP and consumer IDs, and was independently approved by a read-only River reviewer, accepted, landed and qualified on Darwin arm64. X4 and native qualification require further reviewed sets. The plan fixes exclusive paths, prerequisites and scope. It supplies no approvals and grants no worker write access to evaluators, adapters, pins, or fixtures. The coordinator owns product interfaces and any transfer of the vertical implementation into the shared modules. Keep one turn loop throughout.

| Closing set | Required units | Cumulative native IDs |
| --- | --- | --- |
| X1 | vertical | 8 |
| X2 | foundation, provider, storage, reducer, permission, tools, cli | 65 |
| X3 | mcp, acp, consumer | 100 |
| X4 (proposed) | X3 + 74 X4 cases (`dev/x4-closing.json`) | 174 |
| X6 (proposed) | 17 X6 cases (`dev/x6-closing.json`), separate profile | 17 |

The X4 and X6 closing sets are proposed in [docs/x4-closing-set.md](../docs/x4-closing-set.md) and [docs/x6-closing-set.md](../docs/x6-closing-set.md) and require the coordinator/owner freeze checkpoint and independent review before admission; their manifest rows live in `dev/x4-closing.json` and `dev/x6-closing.json` and run via `dev/closing.xsh` (`make x4-closing`, `make x6-closing`).

For a milestone run use the dependency-closed subset above and freeze its report independently. Keep earlier IDs on expansion. Require a fresh oracle digest for every expectation and a complete trusted sweep at the exact candidate revision. A passing subset cannot qualify P0. X4 and native qualification require further reviewed sets.

## Vertical acceptance

Both pinned FX profiles run in separate new homes. Run the subject with the same prompts, config and authority. Bind ephemeral ports to the actual listener, paths to the private workspace, random bytes to the note, and session identifiers to the original receipt. Ignore timing only. Never ignore model identity, request order, exit status, errors, usage or filesystem effects.

| ID in vertical | Expected observation |
| --- | --- |
| fx:ask-json | One JSON receipt, exit zero, local-model, local reply, new session and 12 input / 3 output tokens |
| omlx:stream-low | One loopback Chat Completions request, streaming, low effort, no secret headers, no extra connections |
| sessions:resume-history | Second process submits continue with prior user and assistant history, same session |
| permissions:read-note | Only read_file on note.txt, exact call-local result in follow-up and receipt, no mutation |
| permissions:deny-note | Same call under deny, structured denial in both places, no disclosure or mutation |
| tools:invalid-arguments | Supply an invalid path type on the same stream. Fail visibly without reading a file |
| fx:cancel-before-response | Cancel after the request and before any response. Bounded termination, no live child or retry |
| fx:unsupported-command | Unknown command fails before any request or effect |

dev/loopback.xsh checks all eight observations. The invalid path type produces a tool error followed by a successful final turn. The interrupt must yield shell status 130, no stdout, no surviving process group and no retry. An unknown command must exit 1 with a diagnostic and no stdout or request. The controller checks these against both FX profiles before scoring the candidate. A broken control blocks acceptance.

## Reference inventory and disposition

Rebuild with `make baseline`. All paths below are relative to the pinned FX tree 0db4188985e20569bbba8feabcb0fe8c7502c697. Generated indexes under .work/tmp are disposable. The checked-in generators and their expected digests fix every row. The indexes overlap and must never be added as scores.

| Index | Identity and disposition |
| --- | --- |
| names.json | FX scripts.unit_test_shards.test_names supplies 23,361 names. Replace namespace slashes with dots and append .test. and the description. Read-only implementation evidence, derive external behaviors before admitting Zig internals |
| zig.txt, python.txt, typescript.txt, e2e.txt | Revision, file and line identify declaration sites including unnamed tests and parameterized factories. Read-only source evidence. E2E is a subset of TypeScript |
| registered.tsv | Sorted JUnit file, line, escaped name and occurrence among identical triples. All 8,128 registered tests are unexecuted reference candidates. The sole unhandled error is a reference failure in tests/tla/drivers/provider_auth/provider-auth.test.ts. Its driver imports the removed sdk/chatgpt.js. Keep that failure outside P0 and reopen on a reference change |
| files.txt | Git mode, object and path for every test, benchmark and script input including 2,202 TLA configs and 1,259 fuzz seeds. Read-only fixtures and tooling. Model runs, benchmarks and fuzz runs have no native credit |
| options.txt | Flag and FX environment occurrences in src/**/*.zig only. Cross-check public behavior with both help snapshots and src/core/cli, config/settings_schema.zig and config/configured_provider.zig under src/core |

Registration runs Bun with a match-nothing filter and FX_TLA_AUTH_SEED=692886072. Preserve the original names and occurrence count. A change to the failed import, another failure, actual execution or a roster difference requires investigation. No upstream suite pass is inferred.

## Behavior sources

| Profiles | Reference surface and fixture starting point |
| --- | --- |
| fx, tools, permissions | tests/e2e/cli.test.ts, ask-presentation.test.ts, file-tool-permissions.test.ts and file-tool-paths.test.ts. Compare text, JSON, stderr, invalid settings and denied effects. Use src/core/tooling/model_tool_schema.zig and src/core/permissions for schema and decision boundaries |
| sessions, turn | src/core/session, session_manager and recovery, tests/e2e/sessions.test.ts and session-recovery.test.ts. Submit, stream, authorize, record result, finish or interrupt, reopen under one writer |
| provider and four connections | tests/e2e/configured-providers.test.ts, gateway-endpoint.test.ts, gateway-stream-lifecycle.test.ts and fixtures/chat-completions.ts. Compare outbound endpoint, headers, body, deltas, finish reason, errors and usage. Use the roadmap's keyless boundary and route restrictions for each profile |
| acp, mcp | src/protocol/spec/acp/v1/schema.json, src/acp, tests/e2e/acp.test.ts and mcp-stdio.test.ts. Compare initialize, session/new, resume, prompt, cancel, request_permission, update and configOptions currentValue with exact stop reasons |
| usr-cli, usr-acp | joshuarli/usr 49d88f9574901d3d454f415f491bbeac11da0539 tools/subagent-bridge/src/fx.ts and fx-acp-supervisor.ts. Preserve ask --json, provider/model/effort, exit_code, final_output, session_id, usage, inclusive_usage, usage_source, stop and worktree binding |
| Later interactive and composition profiles | src/ui/input/escape_parser.zig, shortcuts.zig, terminal_action_decoder.zig and runtime.zig. Replay editing, Ctrl-G, cancel, steer, resume and restoration. qwen4 df99c28bb9f7b5c925476fe520a778b989e7a62f bin/fx and lab/coding.py use --profile ROLE ask --no-color --json --stream-events --provider omlx --model MODEL --effort EFFORT PROMPT. Guard the selected route and two-child ceiling against overrides |

All retained behaviors beyond the frozen set remain inventory debt for later admission. Deferred interfaces and explicit cuts are in the [roadmap](../docs/roadmap.md). A red reference requires a minimal replay and owner disposition before admission.
