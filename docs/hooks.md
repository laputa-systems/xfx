# Hooks under explicit authority

XFX reads the FX-compatible hook files and runs approved command hooks. `PreToolUse` hooks decide a tool call;
`PostToolUse`, `UserPromptSubmit`, `SessionStart` and `Stop` run around a turn for their side effects and may block.
Other event names are ignored. Later layers run after earlier ones:

- profile: `<FX_HOME>/hooks.json` (`hooks.PreToolUse`).
- workspace: `<FX_HOME>/hooks.json` under `workspaces["<absolute workspace>"].hooks`.
- project: `<workspace>/.fx/hooks.json`, only when the folder is trusted in
  `hooks-trust.json` (`composition.trust`).

A hook file runs only when `hooks-trust.json` holds an `approved` entry whose
`path` equals the hook file path, whose `workspace` equals the workspace layer
root (absent for profile and project layers), and whose `hooks_sha256` equals
the current file hash. Any edit, added or removed hook changes the hash and
stops the file from running until it is approved again. Entries in `disabled`
(`{workspace, id}`) skip one hook. Hook files writable by group or others are
ignored. The hash rule matches FX: per hook
`sha256("<Event>\0<matcher>\0<shell|argv>\0<command>\0<timeout_ms>\0<block|proceed>")`
(so PreToolUse hooks hash exactly as before and earlier approvals stay valid),
the hook id is the explicit `id` or the first twelve hex characters of that
hash, and the file hash chains `u64le(id length) + id + hash` over the hooks of
the layer in file order. Approval is a trusted-side operation
(`composition.hooks.approve(home, layer, workspace)`); there is no automatic
approval.

A hook handler is `{type: "command", command: "<string>" | ["prog", "arg"...]}`,
with optional `args` (turns a string command into argv), `timeout` seconds
(default 60, capped at 600) and `on_failure` `"proceed"` (default) or `"block"`.
`matcher` is empty or `*` for every tool, a `|`-separated name list (`shell`,
`Bash`, `edit_file`, ...), or a regular expression. Before a matching tool call,
each hook runs with `/bin/sh -c` (or its argv) in the workspace, with the
broker key and other worker secrets scrubbed from its environment. It reads
the event JSON on stdin: `session_id`, `transcript_path` (null), `cwd`,
`permission_mode`, `hook_event_name` (`PreToolUse`), `fx_surface`
(`ask`/`acp`/`interactive`), `tool_name`, `tool_input` and `tool_use_id`.

Exit code 2 denies with the first stderr line as the reason. Exit 0 with
`{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision":
"allow" | "deny" | "ask", "permissionDecisionReason": "..."}}` applies that
decision; empty or other output is no opinion. Other exit codes deny only when
`on_failure` is `block`. Deny overrides any rule and the key `ask` asks the
interactive driver; `allow` converts an otherwise `ask` rule to allow but never
overrides an explicit deny. A hook approval applies only to the call it was
written for; hooks cannot approve themselves.

## Events after PreToolUse

`hooks.json` (profile layer `hooks`, workspace layer `workspaces["<abs>"].hooks`, project layer
`<workspace>/.fx/hooks.json`) may also hold `PostToolUse`, `UserPromptSubmit`, `SessionStart` and `Stop`. They are
approved and hashed by the same rules as `PreToolUse` (the approval covers every hook of the layer). Other event
names are ignored. Each runs with the same handler shape, environment scrubbing and timeout, reads the event JSON on
stdin, and uses the same matcher rule: an empty matcher or `*` matches; for `PostToolUse` the matcher is matched
against `tool_name` as for `PreToolUse`; the other events have no tool, so only an empty matcher or `*` matches.

| Event | When it runs | Extra input fields | Block (exit 2 or `{"decision":"block","reason":"..."}`) | Context added |
| --- | --- | --- | --- | --- |
| `SessionStart` | once at the start of a turn (`source: "startup"`) | `source` | ignored (side effects only) | `[SessionStart hook: ...]` as a leading user message |
| `UserPromptSubmit` | after the prompt is accepted, before the first provider request | `prompt` | stops the turn with `a UserPromptSubmit hook blocked the prompt: <reason>` | `[UserPromptSubmit hook: ...]` as a user message before the first request |
| `PostToolUse` | after a tool call returns, before the model sees the result | `tool_name`, `tool_input`, `tool_use_id`, `tool_response` (`{text, success}`) | appends `[PostToolUse hook: <reason>]` to the tool result text the model reads | same appended text |
| `Stop` | when the model ends the turn (not on refusal, cancellation or limits) | `stop_hook_active`, `last_assistant_message`, `usage` (`{input_tokens, output_tokens, total_tokens}` for the turn so far) | blocks stopping: `[Stop hook: <reason>]` is added as a user message and the turn makes another provider request within the step budget; `stop_hook_active` is true on that next Stop; a saved session (`ask` without `--no-save`, ACP) journals the re-ask (`effect_pending` before the next `turn_pending`) and commits the whole turn once | same continue behavior |

Common fields on every event: `session_id`, `transcript_path` (null), `cwd`, `permission_mode` (`auto`),
`hook_event_name` (the event name), `fx_surface` (`ask`/`acp`/`interactive`). Exit 2 blocks (the first stderr line is
the reason); exit 0 with `{"decision":"block","reason":"..."}` blocks the same way; exit 0 with
`{"hookSpecificOutput":{"hookEventName":<event>,"additionalContext":"..."}}` adds context as the table shows (what the
usr-hook handlers emit). Plain stdout text adds context for `SessionStart` and `UserPromptSubmit` only. Exit 0 with
other JSON or other exit codes proceed unless `on_failure` is `block` (then the first stderr line is the reason).
`hookSpecificOutput.permissionDecision` is read for `PreToolUse` only. `updatedPrompt` and `updatedToolOutput` are not
applied yet (ignored); `SessionStart` never blocks a turn.

## Goal mode without a native goal tool (Pi `pi-goal` mapping)

Pi's goal mode (`create_goal`, `get_goal`, `update_goal` tools plus a `/goal` command and automatic continuation) has no
built-in XFX equivalent. Its behavior can be provided by a caller-owned goal state file, scoped MCP tools (`mcp.json`)
and a `Stop` hook:

- **Tools.** A small stdio MCP server (or hook) in the profile's `mcp.json` exposes `create_goal(objective,
  tokenBudget?)`, `get_goal()` and `update_goal(status: "complete")`, storing one goal record per session under
  `<FX_HOME>`: `objective`, `status` (`active`/`paused`/`complete`/`budget_limited`), `token_budget`, `tokens_used`,
  `accounted_total` (the last Stop `usage.total_tokens` the hook already counted).
- **Continuation (`Stop` hook).** On every `Stop` event the hook reads the session's goal record. While the goal is
  `active`: it adds the turn's token delta — `usage` is cumulative for the whole turn (including earlier Stop-hook
  re-asks), so `delta = usage.total_tokens - accounted_total`, update `tokens_used` and `accounted_total` — and, if the
  budget is not exhausted, prints `{"decision":"block","reason":"Continue pursuing the goal: <objective>. …"}`. XFX
  then appends `[Stop hook: <reason>]` as a user message and asks the model again within the step budget
  (`max_agent_steps`). When the budget is exhausted the hook marks the goal `budget_limited` and exits 0 without
  blocking, so the turn ends. `stop_hook_active` is true from the second Stop on.
- **Pause/resume/clear.** Owner-side commands edit the record (`status: "paused"|"active"`, or remove it); the next
  Stop event sees the change.
- **Limits.** Continuation stays inside one turn's `max_agent_steps`; a fresh turn continues again from the record.
  The goal record is the caller's state, not part of the XFX session log or `xfx observe` output.
