# X4 closing set (frozen)

Status: **frozen** — admitted denominator **177 rows**: the prior frozen X1-X3 denominator (100 rows in [dev/units.json](../dev/units.json) run by [dev/grade.xsh](../dev/grade.xsh)) plus **77 X4 cases** bound to exact native tests in [dev/x4-closing.json](../dev/x4-closing.json) and run by [dev/closing.xsh](../dev/closing.xsh). A passing subset cannot qualify X4; X4 is not complete until these 177 rows pass natively at the exact frozen tree.

## Scope

The cumulative X4 closing set covers the admitted product surface: FX CLI, usr CLI, ACP protocol, usr ACP, provider connections, sessions/recovery, permissions/scope, TUI, MCP (stdio and Streamable HTTP), composition (AGENTS.md, instructions, skills, hooks, trusted project config, Code Mode, `xfx mcp call` bridge), qwen4 local workflow, and native targets.

- **Prior**: the 100 frozen X1-X3 cases from `dev/units.json`, re-run by `dev/grade.xsh` (each row keeps `outcome: native` only when its projection matched).
- The runner calls `xsht test --exact-id ... --jobs 4 --events-jsonl ...` so the loopback tests keep their internal deadlines on a busy shared host.
- **X4 cases**: 77 new rows below. Each is bound to an exact `xsht test --exact-id` test; a missing or non-passing test is reported as `unsupported` with its reason, never counted as native.

## How to run

```
make x4-closing
# or: X1_ROOT=$PWD TMPDIR=$PWD/.work/tmp .work/tmp/xsh/target/debug/xsh dev/closing.xsh -- x4 "$PWD" "$(git rev-parse HEAD)" "" full
```

The runner writes one JSON report with `version: 1`, `milestone: "x4"`, `subject` (the exact Git head), `evaluator` (SHA-256 over `dev/closing.xsh` and the manifest), `corpus` (SHA-256 over all `tests/*.xsh`, the manifest, `dev/closing.xsh`, `dev/grade.xsh` and `dev/units.json`), the prior grade rows, the 77 X4 rows, `unmet` rows and `closing: {cases, native, test_status}`.

## X4 cases

| Case | Profile | Native test | Expected observation |
| --- | --- | --- | --- |
| `x4:tools-edit-roundtrip` | tools | `tests/tools.xsh::edit_write_file_and_edit_file_round_trip` | write_file/edit_file round trip plus ambiguity, missing and invalid-path refusals |
| `x4:tools-shell-bounded` | tools | `tests/tools.xsh::shell_runs_and_reports_bounded_output` | shell action=run returns stdout/stderr and exit status in JSON; unsupported action and empty command are refused |
| `x4:hooks-require-approval` | composition | `tests/hooks.xsh::hooks_require_approval_and_match_tool_names` | Unapproved hook file does not run; approved hook runs; matcher resolves shell/read_file names and the Bash alias for shell |
| `x4:hooks-allow-ask-exit-codes` | composition | `tests/hooks.xsh::hooks_honor_allow_ask_exit_codes_and_on_failure` | allow and ask decisions, on_failure block on non-zero exit, and silent exit 0 no-opinion behave as documented |
| `x4:hooks-project-trust` | composition | `tests/hooks.xsh::hooks_project_layer_needs_folder_trust_and_fix_ignores_changed_or_writable_files` | Project hooks do not run in an untrusted folder; after trust and approval they run until a changed hook file stops them; a writable profile hook file is ignored |
| `x4:hooks-workspace-disabled` | composition | `tests/hooks.xsh::hooks_workspace_layer_and_disabled_entries` | Workspace hook layer runs and disabled entries are skipped |
| `x4:hooks-env-scrub` | composition | `tests/hooks.xsh::hooks_scrub_broker_key_from_hook_environment` | Hook handlers never see XFX_BROKER_KEY |
| `x4:hooks-deny-e2e` | composition | `tests/hooks.xsh::hooks_deny_tool_call_end_to_end` | A PreToolUse hook denies a shell call in a loopback turn; the blocked command never runs |
| `x4:code-mode-menu-actions` | composition | `tests/code-mode.xsh::code_mode_toolbox_menu_actions_and_policy` | Toolbox menu, search/open/run, schema, policy denial before MCP call, hidden and malformed names |
| `x4:code-mode-loopback-turn` | composition | `tests/code-mode.xsh::code_mode_toolbox_loopback_turn_end_to_end` | Loopback turn offers toolbox, injects menu, runs allowed MCP tool, denies denied tool without server call |
| `x4:mcp-http-config` | mcp | `tests/mcp-http.xsh::mcp_http_config_parses_urls_headers_and_trust` | Configured HTTP MCP servers parse from profile/project/ACP with trust gating and headers |
| `x4:mcp-http-reject` | mcp | `tests/mcp-http.xsh::mcp_http_config_rejects_ambiguous_and_insecure_entries` | Ambiguous, missing and non-loopback HTTP entries are refused |
| `x4:mcp-http-call` | mcp | `tests/mcp-http.xsh::mcp_http_child_lists_and_calls_tools` | Streamable HTTP child lists and calls tools with configured headers |
| `x4:mcp-http-cancel` | mcp | `tests/mcp-http.xsh::mcp_http_cancel_notification_ends_call` | A server notification during a waiting call ends it with reason cancelled when the session cancel file exists |
| `x4:mcp-call-outside-turn` | mcp | `tests/mcp-call.xsh::mcp_call_outside_a_turn_is_refused` | xfx mcp call outside a shell-started command exits non-zero with the diagnostic; --help exits 0 |
| `x4:mcp-call-bridge` | mcp | `tests/mcp-call.xsh::mcp_call_bridge_reaches_allowed_tool_and_refuses_denied_one` | Shell command reaches allowed MCP tool through the private socket; denied tool is refused before the server sees it |
| `x4:shell-cancel-tree` | tools | `tests/tools.xsh::shell_cancel_kills_the_running_process_tree` | Cancel file kills the shell's whole process group within bounds |
| `x4:acp-cancel-shell` | acp | `tests/worker.xsh::worker_acp_cancel_kills_running_shell` | session/cancel over ACP stops a running shell prompt with stopReason cancelled and no surviving grandchild |
| `x4:worker-acp-writer-tools` | acp | `tests/worker.xsh::worker_acp_writer_tools_permission_metadata_and_denial` | Opt-in worker tools, permission metadata/round trip and denial over ACP |
| `x4:trust-records` | composition | `tests/trust.xsh::trust_records_folder_and_preserves_other_fields` | trust file records folders preserving other fields |
| `x4:trust-private-file` | composition | `tests/trust.xsh::trust_creates_a_private_file_when_absent` | trust file is created mode 0600 |
| `x4:trust-refuse-writable` | composition | `tests/trust.xsh::trust_refuses_writable_invalid_and_linked_files` | Refuses group/other-writable, invalid and symlinked trust files |
| `x4:trust-project-servers` | composition | `tests/trust.xsh::children_project_servers_wait_for_folder_trust` | Project MCP servers load only after the folder is trusted |
| `x4:trust-project-reject` | composition | `tests/trust.xsh::children_project_rejects_clashing_invalid_and_linked_config` | Clashing, invalid and linked project MCP config is rejected |
| `x4:trust-cli` | composition | `tests/trust.xsh::trust_cli_records_reports_and_forgets` | xfx trust records, reports and forgets the workspace |
| `x4:composition-skills` | composition | `tests/composition.xsh::composition_skill_discovery_and_explicit_gate` | Skills discovery and explicit-invocation gate |
| `x4:composition-instructions` | composition | `tests/composition.xsh::composition_instructions_trust_and_compose` | AGENTS.md discovery and trusted composition |
| `x4:composition-bounds` | composition | `tests/composition.xsh::composition_bounds_skip_oversized_inputs` | Oversized context inputs are skipped within bounds |
| `x4:tui-viewport-clip` | tui | `tests/tui.xsh::tui_viewport_clips_and_scrolls_transcript` | Bounded transcript viewport clips and scrolls |
| `x4:tui-viewport-sanitize` | tui | `tests/tui.xsh::tui_viewport_sanitizes_untrusted_text` | Untrusted text is sanitized for the terminal |
| `x4:tui-viewport-empty` | tui | `tests/tui.xsh::tui_viewport_handles_empty_transcript` | Empty transcript viewport |
| `x4:tui-input-text` | tui | `tests/tui.xsh::tui_input_decodes_text_and_controls` | Typed text and control keys decode |
| `x4:tui-input-escapes` | tui | `tests/tui.xsh::tui_input_decodes_escape_sequences` | Escape sequences decode |
| `x4:tui-input-paste` | tui | `tests/tui.xsh::tui_input_decodes_bracketed_paste` | Bracketed paste decodes |
| `x4:tui-input-edit-history` | tui | `tests/tui.xsh::tui_input_edits_and_recalls_history` | Line editing and history recall |
| `x4:tui-term-pty` | tui | `tests/tui.xsh::tui_term_round_trip_on_a_pty` | Terminal attrs saved/restored on a PTY |
| `x4:tui-screen-fold` | tui | `tests/tui.xsh::tui_screen_folds_prompt_tools_and_usage` | Screen renders prompt, folded tools and usage footer |
| `x4:tui-screen-permission` | tui | `tests/tui.xsh::tui_screen_tracks_permission_failure_and_scroll` | Screen tracks permission prompt, failure and scroll |
| `x4:tui-editor-select` | tui | `tests/tui-editor.xsh::editor_selects_visual_then_editor_and_ignores_blank` | VISUAL then EDITOR selection, blank ignored |
| `x4:tui-editor-newline` | tui | `tests/tui-editor.xsh::editor_normalizes_one_trailing_newline` | Editor output normalizes one trailing newline |
| `x4:tui-editor-temp-root` | tui | `tests/tui-editor.xsh::editor_temp_root_accepts_only_absolute_directories` | Editor temp root requires an absolute directory |
| `x4:tui-editor-missing` | tui | `tests/tui-editor.xsh::editor_missing_and_invalid_commands_fail_before_spawning` | Missing/invalid editor commands fail before spawning |
| `x4:tui-editor-reject` | tui | `tests/tui-editor.xsh::editor_rejects_invalid_opaque_and_oversized_output` | Opaque, invalid UTF-8 and oversized editor outputs are rejected |
| `x4:tui-editor-notice` | tui | `tests/tui-editor.xsh::editor_notice_text_names_the_fix` | Editor notice names the fix |
| `x4:tui-editor-replace` | tui | `tests/tui-editor.xsh::editor_replace_resets_history_browsing_and_moves_cursor_to_end` | Replace resets history browsing and moves cursor to end |
| `x4:tui-editor-round-trip` | tui | `tests/tui-editor.xsh::editor_round_trip_writes_private_draft_and_removes_it` | Round trip writes private draft file and removes it |
| `x4:tui-session-permission` | tui | `tests/tui-session.xsh::tui_session_prompt_permission_and_restore` | TUI session: prompt, permission ask, restore, AGENTS/skills not persisted in log |
| `x4:tui-session-editor` | tui | `tests/tui-session.xsh::tui_session_external_editor_round_trip` | TUI session: Ctrl-G external editor round trip |
| `x4:qwen4-loopback` | qwen4 | `tests/qwen4.xsh::qwen4_loopback_profile_runs_a_read_only_turn` | qwen4 fx home layout drives an omlx loopback turn with low effort and read_file |
| `x4:qwen4-stock-denies` | qwen4 | `tests/qwen4.xsh::qwen4_stock_settings_denies_tools_without_an_xfx_permission_map` | Stock qwen4 settings without xfx permission load and deny tools |
| `x4:observe-legacy-log` | sessions | `tests/observe.xsh::observe_legacy_log_projects_entries_calls_and_provenance` | Legacy FX log projects entries, calls and provenance |
| `x4:observe-legacy-pending` | sessions | `tests/observe.xsh::observe_legacy_pending_turn_is_uncommitted_and_interrupted` | Legacy pending turn observed uncommitted/interrupted |
| `x4:observe-compact-statuses` | sessions | `tests/observe.xsh::observe_compact_store_reports_usage_pending_and_restored_statuses` | Compact store session reports provenance and updated_at, one completed summary usage row from checkpoint totals (cache fields null), committed entries and an empty lifecycle |
| `x4:observe-compact-pending` | sessions | `tests/observe.xsh::observe_compact_pending_effect_is_interrupted_with_call_status` | Compact pending effect interrupted with call status |
| `x4:observe-bounds` | sessions | `tests/observe.xsh::observe_bounds_large_text_and_keeps_digest` | Large text bounded with digest |
| `x4:observe-latest` | sessions | `tests/observe.xsh::observe_latest_and_unknown_session` | Latest and unknown session selection |
| `x4:observe-cli` | sessions | `tests/observe.xsh::observe_cli_renders_document_and_rejects_unknown_session` | CLI renders observe document and rejects unknown session |
| `x4:observe-cli-xd` | sessions | `tests/observe.xsh::observe_cli_embeds_xd_elements_from_xd_dir` | CLI embeds XD elements from XD store |
| `x4:continuation-round-trip` | sessions | `tests/continuation.xsh::continuation_round_trip_at_committed_boundary` | Committed-boundary continuation round trip |
| `x4:continuation-pending-submit` | sessions | `tests/continuation.xsh::continuation_resume_interrupts_pending_submission_at_ready_boundary` | Resume interrupts pending submission at ready boundary |
| `x4:continuation-pending-effect` | sessions | `tests/continuation.xsh::continuation_resume_interrupts_pending_effect_at_committed_boundary` | Resume interrupts pending effect at committed boundary |
| `x4:continuation-driver-reducer` | sessions | `tests/continuation-driver.xsh::continuation_reducer_covers_inputs` | Reducer covers all inputs |
| `x4:continuation-driver-alt` | sessions | `tests/continuation-driver.xsh::continuation_alternate_driver_matches_uninterrupted` | Alternate driver matches uninterrupted run |
| `x4:continuation-driver-compact` | sessions | `tests/continuation-driver.xsh::continuation_compact_checkpoint_write_amplification` | Compact checkpoint write amplification within bound |
| `x4:continuation-driver-crash` | sessions | `tests/continuation-driver.xsh::continuation_checkpoint_crash_consistency` | Checkpoint crash consistency |
| `x4:continuation-driver-interrupt` | sessions | `tests/continuation-driver.xsh::continuation_interrupted_provider_and_unknown_tool` | Interrupted provider and unknown tool settlement |
| `x4:continuation-driver-approval` | sessions | `tests/continuation-driver.xsh::continuation_pending_approval_and_cancellation` | Pending approval and cancellation |
| `x4:continuation-driver-regressions` | sessions | `tests/continuation-driver.xsh::continuation_validation_and_denial_regressions` | Validation and denial regressions |
| `x4:acp-resume-hard-kill` | sessions | `tests/acp-resume.xsh::acp_resume_recovers_hard_killed_pending_turn` | ACP session/resume recovers a hard-killed pending turn |
| `x4:substrate-streamed-event` | sessions | `tests/substrate.xsh::streamed_event_checkpoint` | Streamed event checkpoint substrate |
| `x4:review-river-valid` | process | `tests/review.xsh::review_verifier_accepts_valid_river_record` | Review verifier accepts a valid River record |
| `x4:review-river-invalid` | process | `tests/review.xsh::review_verifier_rejects_invalid_river_records` | Review verifier rejects invalid River records |
| `x4:review-muse-valid` | process | `tests/review.xsh::review_verifier_accepts_valid_muse_transcript` | Review verifier accepts a valid Muse transcript |
| `x4:review-muse-invalid` | process | `tests/review.xsh::review_verifier_rejects_invalid_muse_transcripts` | Review verifier rejects invalid Muse transcripts |
| `x4:status-doctor-profile` | cli | `tests/status.xsh::status_and_doctor_report_the_profile_without_a_model_call` | status and doctor report the selected profile without a model call; doctor lists all checks |
| `x4:status-doctor-invalid` | cli | `tests/status.xsh::status_and_doctor_report_invalid_settings_and_exit_nonzero` | invalid settings make status report valid=false and doctor fail with exit 1; unknown options exit 2; --profile selects the profile |
| `x4:status-mcp-trust` | cli | `tests/status.xsh::status_reports_mcp_servers_and_awaits_trust` | status lists configured MCP servers and reports whether project servers await folder trust |

## Unmet rows and debt

These rows are recorded honestly and are not counted as native in the report (`unmet` field):

- `x4:live-interactive-session` — FX-07 live check requires owner/live session; not automatable offline
- `x4:native-linux` — native Linux amd64/arm64 qualification is X5 scope; Darwin arm64 run only
- `x4:usr-settings-gen` — FX-06 usr producer request: XFX settings and agent profiles generated from shared typed policy; not implemented yet
- `x4:usr-agent-mail-hooks` — FX-17 usr producer request: shared agent-mail MCP, usr-hook hooks and .agents/instructions exposure; not implemented as an XFX producer row yet

## Freeze and review

Frozen 2026-12-26: the coordinator sign-off (delivered through the Chief of Staff thread under the coordinator's standing authority) approved the denominator change (100 -> 100 + 77 = **177**), on the standing independent River DeepSeek review approval record: thread `ba364b78-2059-47ae-b3ad-d4a2602f4873`, reviewed head `64715fa47ca7b8c8ac7150d254f30b30aaf4d829`, controller `ae9fa2aa2ca1d4aa8ccb3a2fa6ce852ef54b8118d816e7ec6612ed910af9ad8b`, receipt `.work/river/ba364b78-2059-47ae-b3ad-d4a2602f4873.json`, evidence `cec1c90393313a3a8472b2f27d93b3ebef01f141eee79bfeccc7b318a320e01a`. `dev/closing.xsh`, `dev/x4-closing.json`, `dev/x6-closing.json`, `dev/grade.xsh` and `dev/units.json` are byte-identical to that reviewed head (`64715fa` is an ancestor of `main`). The walkthrough of the rows and the exact run commands is above; the final qualification run is recorded in `docs/roadmap.md` at the frozen tree. The unmet rows stay unmet/deferred until separately qualified; changing this manifest or the runner needs a new freeze.
