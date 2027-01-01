# Profile files

`<FX_HOME>/settings.json` (or `<FX_HOME>/profiles/<name>/settings.json` with `--profile NAME`) is the only file `xfx ask`, `acp` and `tui` need. Sibling files in the same profile home are read when present; all are optional.

| File | Purpose | Loaded under folder trust? |
| --- | --- | --- |
| `settings.json` | provider, models, providers (connections), effort, tools, permission, `compaction` thresholds, `subagent` child settings | no |
| `hooks.json` | FX-compatible hooks (`PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `SessionStart`, `Stop`): profile and workspace layers | no (profile layer needs only an approved hash) |
| `hooks-trust.json` | folder trust list and approved hook file hashes | n/a (must be mode 0600) |
| `mcp.json` | profile MCP servers (CLI `ask`, ACP sessions and TUI all start them; ACP adds any `mcpServers` the client supplied) | no |
| `.agents/instructions/AGENTS.md` | home instructions composed into the system prompt (ACP profile home; TUI uses `$HOME`) | no (labeled trusted) |

The settings `tools` list and `permission` map drive `ask`, `acp` and the TUI's `--ask`/`--auto` modes. Every interactive TUI launch defaults to FX's `full-access` mode, which ignores the permission map, offers the full built-in tool set and widens the configured list only for that launch (see [xfx2-full-access.md](xfx2-full-access.md)).

`xfx status --json` reports the loaded servers (`mcp_servers`), `mcp_awaits_trust`, `hooks_approved` and `trusted` without making a model call or network request (see [status-doctor.md](status-doctor.md)).

## `mcp.json`

The profile key is **`"mcp"`** (not `mcpServers`):

```json
{
  "mcp": {
    "agent-mail": {"command": "/path/to/agent-mail", "args": ["--stdio"]},
    "docs": {"url": "http://127.0.0.1:7331/mcp", "headers": {"x-token": "..."}}
  }
}
```

Each entry is either a stdio command (`command`, optional `args`, `env`) or a Streamable HTTP endpoint (`url`, optional `headers`). A `url` must be `https://` or loopback `http://127.0.0.1:<port>/...`; an entry with both `command` and `url`, or neither, is refused. Tools are exposed to the model as `mcp_<server>_<tool>`. An unknown or absent key yields no profile servers. The project file uses a different key: `<workspace>/.mcp.json` is `{"mcpServers": {...}}` and its servers load only when the workspace is trusted. The ACP `session/new` `mcpServers` array is a list of `{name, command, args}` / `{name, url, headers}` entries.

## `hooks.json`

FX-compatible: the profile layer is `{"hooks": {"PreToolUse": [{"matcher": "...", "hooks": [{"type": "command", "command": "...", "timeout": 5}]}]}}`; the workspace layer lives in the same file under `{"workspaces": {"<absolute workspace>": {"hooks": {"PreToolUse": [...]}}}}`. The events read are **`PreToolUse`, `PostToolUse`, `UserPromptSubmit`, `SessionStart` and `Stop`**; other event names are ignored and their handlers never run. See [hooks.md](hooks.md) for matcher, exit code, decision rules and each event's input fields.

## `hooks-trust.json`

Mode 0600 (group- or other-writable, linked or malformed files are refused). It holds the folder trust list `folders` and the hook approvals:

```json
{
  "version": 1,
  "folders": ["/abs/workspace"],
  "approved": [{"path": "/abs/profile/hooks.json", "hooks_sha256": "..."}],
  "disabled": [{"workspace": "/abs/workspace", "id": "ws-hook"}]
}
```

`approved` entries may carry `workspace` for the workspace layer root (absent for profile and project layers). `xfx trust [--forget|--status]` records or reports a workspace in `folders`; approval itself is written by the trusted side (there is no automatic approval). Profile-layer hooks need an approved hash entry only; the project layer (`<workspace>/.fx/hooks.json`, `<workspace>/.mcp.json`) needs the workspace in `folders`.

## `.agents/instructions`

`acp` composes the context for every prompt from the profile home (`<FX_HOME>`, or `<FX_HOME>/profiles/<name>` with `--profile NAME`): `AGENTS.md` in `<profile home>/.agents/instructions/AGENTS.md` and `<profile home>/.fx/AGENTS.md` (bounded to 64 KiB each), workspace `AGENTS.md` files (untrusted guidance), and the skill list from `<profile home>/.agents/skills` plus workspace `.agents/skills`/`.fx/skills`, with explicit-only skill bodies left out. The composed text is the request's system message; when the roots give nothing, the request carries no system message. `tui` composes the same blocks from `$HOME` instead. Other file names in those directories are not read. Nothing in these files is persisted into the session log.
