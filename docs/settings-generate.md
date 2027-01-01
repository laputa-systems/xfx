# Generating profile settings from a policy document

`xfx settings generate` renders one profile `settings.json` object from a shared typed policy file, so profile templates are not maintained by hand. XFX owns the settings semantics; a caller such as usr owns the policy file and the projection into its templates.

## Command

```
xfx settings generate --tier NAME --policy PATH [--endpoint URL] [--json] [--interactive]
```

- `--tier NAME` (`scout`, `mechanic`, `worker`, `expert`): selects `xfxWorker.tiers.<name>` in the policy file.
- `--policy PATH`: path to the policy JSON document (required; XFX never reads a default usr path). Only the `xfxWorker.tiers` object is read; other policy keys are ignored.
- `--endpoint URL`: loopback provider endpoint for the tier's route (`http://127.0.0.1:<port>/v1`). Required for `omlx`, `opencode-go`, `openrouter` and `gateway`; a non-loopback URL is refused.
- `--json`: print the object on one line instead of indented JSON.
- `--interactive`: render an interactive profile instead of a worker profile.

Exit status: `0` with the settings object on stdout; `2` on an unknown option, missing or empty operand, unreadable or malformed policy, unknown tier, missing tier entry, unsupported provider route, unknown effort or non-loopback endpoint.

## Input

```json
{
  "xfxWorker": {
    "tiers": {
      "scout": {"provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "low"},
      "mechanic": {"provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "high"},
      "worker": {"provider": "opencode-go", "model": "deepseek-v4.1-flash", "effort": "high", "tools": ["read_file", "shell"]},
      "expert": {"provider": "subscription", "model": "gpt-5", "effort": "high"}
    }
  }
}
```

Each tier entry needs `provider`, `model` and `effort` (`low`, `medium`, `high`, `xhigh` or `max`). `tools` is optional; when absent the tier default is `["read_file"]` for `scout` and `["read_file", "write_file", "edit_file", "shell"]` otherwise. `runtimeVersion` is ignored (the version is the artifact's).

Provider routes: `omlx`, `opencode-go`, `openrouter` (protocol `openai-chat-completions`, auth `none`), `gateway` (protocol `vercel-ai-gateway`, auth `none`) and `subscription` (protocol `openai-responses`, auth `broker`; with no `--endpoint` its `base_url` is the placeholder `http://127.0.0.1:0/v1` for the caller to substitute).

## Output

```json
{
  "schema": "xfx.settings.generate/v1",
  "provider": "opencode-go",
  "models": {"opencode-go": "deepseek-v4.1-flash"},
  "providers": {"opencode-go": {"protocol": "openai-chat-completions", "base_url": "http://127.0.0.1:4100/v1", "auth": {"type": "none"}}},
  "effort": "high",
  "tools": ["read_file", "shell"],
  "permission": {"*": "deny", "read": "allow", "edit": "allow", "bash": "ask", "shell": "ask", "terminal": "ask", "subagent": "deny", "toolbox": "deny", "web_fetch": "deny", "web_search": "deny"},
  "interactive": false
}
```

- Worker permissions: `scout` denies `edit`, `bash`, `shell` and `terminal`; `mechanic` and `worker` allow `edit` and ask for `bash`, `shell` and `terminal`; `toolbox` and `subagent` stay denied (the generator never adds the `subagent` tool; a profile that opts in adds `"subagent"` to `tools`, allows the `subagent` permission and pins the child with a `subagent` settings block, optionally with ordered fallback `subagent.routes` — see [subagent.md](subagent.md)).
- `--interactive` adds `toolbox` to `tools` and to the permission map as `allow`, makes `edit`, `bash`, `shell` and `terminal` `ask`, and sets `interactive: true`.
- `schema` and `interactive` are metadata for the caller; `ask`, `acp` and `tui` ignore keys they do not read. The generator does not emit a `compaction` block: automatic compaction is on by default using `model_metadata.context_window` and the journal limit; see [compaction.md](compaction.md) for the optional `compaction` settings block.

## Profile files

The generated object is the content of `<FX_HOME>/settings.json` (or `<FX_HOME>/profiles/<name>/settings.json` with `--profile NAME`). Sibling profile files are separate and are not generated here: `hooks.json`, `hooks-trust.json` (written by `xfx trust`), `mcp.json` (profile key `"mcp"`), and `.agents/instructions/AGENTS.md`. Their exact schemas are in [profile-files.md](profile-files.md); hook semantics in [hooks.md](hooks.md).

`effort` in `settings.json` is the default when `--effort` is not passed to `ask`, `acp` or `tui`; the flag still overrides it. `settings` is checked by `tests/settings-gen.xsh` (tier rendering, refusals and the effort default).
