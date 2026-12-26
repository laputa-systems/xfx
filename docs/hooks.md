# Hooks under explicit authority

XFX reads the FX-compatible hook files and runs approved `PreToolUse` command
hooks before a tool call executes. Later layers run after earlier ones:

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
`sha256("PreToolUse\0<matcher>\0<shell|argv>\0<command>\0<timeout_ms>\0<block|proceed>")`,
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
