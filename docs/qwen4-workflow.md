# qwen4 local workflow

qwen4's `fx/` directory is an FX home: `settings.json` selects the `omlx`
provider on the loopback oMLX server (`http://127.0.0.1:8000/v1`, auth `none`),
the `Muse-Glimmer-1.5-30B-oQ4e` model and three agent profiles under
`agents/scout`, `agents/mechanic` and `agents/worker`. `xfx` can use the same
home, model and loopback endpoint for a local turn.

## Settings

`xfx` reads `FX_HOME` (qwen4's `fx/` directory) or `--profile NAME` under
`profiles/NAME`. A qwen4 `settings.json` loads as-is when it includes the
xfx permission surface; without `"permission"` every tool is denied (the
default policy is deny-all and the default tool list is `["read_file"]`).
Add the explicit keys to the profile's `settings.json`:

```json
{
  "tools": ["read_file", "write_file", "edit_file", "shell"],
  "permission": { "read": "allow", "edit": "allow", "shell": "ask", "*": "deny" }
}
```

The other qwen4 fields (`effort`, `permission_mode`, `yolo_acknowledged`,
`auto_upgrade`, `context`, `max_agent_steps`, `model_metadata`, `timeouts`,
`agents/`) are accepted and ignored where they do not map to an xfx option.
The default effort is `low`, matching qwen4's settings. `permission_mode:
"full-access"` is an FX toggle; xfx does not infer approval from it, so name
each allowed tool and its rule explicitly.

## Running

Start the local server as qwen4 does (`make serve`), then run any xfx
projection against the profile:

```sh
FX_HOME=~/repos/qwen4/fx FX_PROVIDER=omlx xfx ask --no-save -- 'summarize the current folder'
```

`FX_PROVIDER=omlx` matches qwen4's `bin/fx` launcher. The model comes from
`models.omlx` (`Muse-Glimmer-1.5-30B-oQ4e`) and cannot be overridden to an
unlisted model. Because `base_url` must be loopback, the endpoint stays on
`127.0.0.1`.

## Profiles and agents

The qwen4 `agents/*/profile.json` files are read-only data for FX's subagent
feature; xfx does not implement subagents, so their presence is harmless and
their `tools`/`effort` values do not change an xfx turn. Use xfx's own tools
list and permission map to give a session read-only access: with only
`"read_file"` in `tools` and `"edit": "deny"`, `"shell": "deny"` the model can
inspect files and nothing else.

`tests/qwen4.xsh` starts a loopback Chat Completions server, seeds an
FX home in the qwen4 layout (`settings.json`, `agents/scout/profile.json`,
`agents/scout/prompt.md`, `AGENTS.md`), runs `xfx ask` with `FX_HOME` and
`FX_PROVIDER=omlx`, checks the request carries the qwen4 model, `reasoning_effort:
"low"`, the configured tool list and the `read_file` result, and checks that
stock qwen4 settings without an xfx permission map load and deny the tool.
