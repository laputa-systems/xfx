# Interactive permission modes (XFX-2 item 1)

`xfx`, `xfx tui`, `xfx stencil tui`, `xfx --profile NAME tui` and `xfx tui --resume ID` start in FX's
`full-access` mode: every tool action runs without a permission prompt. Headless `ask`, ACP, subagent
children (under an `ask`/`auto` parent), `xfx stencil ask` and `xfx stencil acp` keep their existing
settings-driven permissions.

FX 0.0.21 is the reference (`--help` flags `--permission-mode <ask|auto|full-access>`, `--ask`, `--auto`,
`--full-access`, `--yolo`; `/permissions [ask|auto|remember|revoke|full-access|reset]`; Shift+Tab cycles).
That source is read-only for XFX; the behaviour below was derived from
`src/core/app/app_permission_runtime.zig`, `src/core/tooling/tool_admission.zig`,
`src/core/shared/types.zig` (`PermissionMode`), `src/core/session/session_commands.zig`
(`handlePermissions`) and `src/ui/render.zig` (`permissionModeStatusLabel`, `buildSessionStatusLine`).

## Modes

| Mode | FX | XFX interactive TUI |
| --- | --- | --- |
| `ask` | Flags `--ask` / `--permission-mode ask`. Rules decide: an explicit allow runs, a deny denies, and everything else prompts the person (unattended: refused as `permission_required`). | `--ask`, `/permissions ask`, `/permissions reset`, Shift+Tab. The settings `permission` map decides each call and the settings `tools` list is the tool set: `allow` runs, `deny` and every unset key deny, `ask` prompts in the footer (`allow <key>[ <path>]? [y/n]`; `y` allows once, `n`/Esc denies). This is the pre-existing TUI behaviour. |
| `auto` | Flags `--auto` (FX's own default) / `--permission-mode auto`. Rules still apply (deny wins, allow runs). Unset actions: read-only tools and read-only terminal calls run; reversible workspace-local file edits run without review (sensitive paths and outside-workspace edits go to the safety-review model); known-reversible shell commands run; shell commands needing approval, MCP/dynamic tools and `ask_only` tools prompt. | `--auto`, `/permissions auto`, Shift+Tab. Settings rules still apply (deny wins, allow runs, ask prompts). An unset (or `*`-unset) `read` or `edit` runs — `read_file` and the workspace-relative `write_file`/`edit_file`, which XFX already confines to relative workspace paths. Every other unset key prompts: `shell`, `toolbox`, `subagent` and MCP tool names. |
| `full-access` | Flags `--full-access`, `--yolo`, `--permission-mode full-access`. Permission checks are disabled: every tool action runs with no prompt and rules are ignored. A PreToolUse hook asking for a person still prompts, and control files (authority-key settings changes) still need a person. Statusline leads with `full access`. | **Default for every interactive TUI launch.** Every tool action runs with no prompt, the settings `permission` map is ignored (including `deny` and `ask` entries), and the tool set is the full built-in set (`read_file`, `write_file`, `edit_file`, `shell`, `toolbox`, `subagent`) plus configured MCP tools, whatever the profile's `tools` list holds. The stencil launcher shares a four-tool, restrictive-permission profile with `stencil ask`/`stencil acp`; only the TUI launch widens it. Subagent children inherit the parent's mode and run their leaf tools allowed. PreToolUse hooks still deny and still turn an `ask` verdict into a denial, as before. |

XFX has no safety-review model, no read-only shell classifier and no reversible-command table, so `auto`
leaves shell commands and MCP tools prompting where FX's auto mode may auto-approve them; configure
`permission` `allow` entries (or use full access) for those. `toolbox` nested runs (`run`) follow the same
mode: full access allows every nested built-in and MCP tool; `ask`/`auto` allow a nested tool only when the
rule resolves to `allow` (the toolbox cannot prompt, so an `ask` or unset nested action is denied).

## Statusline

FX leads its statusline with the mode: `ask`, `auto` or `full access` (`permissionModeStatusLabel`,
`buildSessionStatusLine`). XFX's one-line footer leads with the same label:

```
full access | ready | in 0 out 0 | scroll 0
ask | end_turn | in 13 out 5 | scroll 0
auto | ready | in 0 out 0 | scroll 0
```

`src/tui/screen.xsh` `footer(screen, mode)` renders it; `render`/`render_input` take the active mode.

## Command line

`xfx tui --help` (from `identity.tui_options_schema`) lists:

| Flag | Effect |
| --- | --- |
| `--permission-mode MODE` | `ask`, `auto` or `full-access` (also `full access`, `yolo`, case-insensitive) |
| `--ask` | start in ask mode |
| `--auto` | start in auto mode |
| `--full-access` | start in full-access mode (the default) |
| `--yolo` | alias for `--full-access` |
| `--resume ID` | resume a committed session (same default or explicit mode) |

Giving two mode flags (for example `--ask --auto`, `--yolo --full-access`, or `--permission-mode ask --auto`)
exits 2 with `conflicting permission mode options`; an unknown mode exits 2 with `unknown permission mode`.
The flags are `tui` options only: `acp` and `ask` reject them as unknown options, and `stencil tui` passes
them through to the TUI while `stencil ask`/`stencil acp` keep the generated settings.

## In-session switching

FX's composer command and shortcut, matched in `src/tui/app.xsh` and `src/tui/input.xsh`:

- `/permissions` shows `permissions: <label>`, the configured `permission` rule map JSON and the usage line.
- `/permissions ask|auto|full-access` (also `yolo`, `full access`; case-insensitive) sets the mode and
  prints FX's notice: `mode set to ask`, `mode set to auto`, `mode set to full access`.
- `/permissions reset` sets ask mode with `permissions reset to ask` (XFX has no session grants).
- `/permissions remember|revoke ...` and other arguments show
  `usage: /permissions [ask|auto|full-access|reset]`; session grants do not exist in XFX.
- Shift+Tab (`CSI Z` or `ESC Z`, FX's `toggle_permission_mode`) cycles full access → ask → auto → full
  access with no notice; the footer label changes. The key is ignored while a permission prompt waits, as in
  FX.

Switching changes the mode for the next submitted turn (a turn's permission decisions are fixed in its
`step.Config` when it starts); FX applies a change to live checks immediately. `/permissions` and Shift+Tab
do not write `settings.json`: FX persists the chosen mode to its user settings, while XFX profiles are
shared with `ask`/`acp`, so the mode stays in the TUI process. The session log never records the mode.

## Where the mode is enforced

- `src/permission/mode.xsh`: `Mode { Ask, Auto, FullAccess }` (wire names `ask`, `auto`, `full-access`),
  `mode_of`, `mode_name`, `mode_label`, `mode_cycle`.
- `src/permission/rules.xsh`: `rule_of` (explicit rule or null) and `decide_mode(mode, permission, key, path)`.
  `decide` (headless/ACP) is unchanged: unset keys deny.
- `src/config/identity.xsh`: `Ask.permission_mode` and `AcpConfig.permission_mode`; `parse` (ask) and
  `parse_acp` fix `ask`, `parse_tui` parses the flags and defaults to `full-access`.
- `src/turn/step.xsh`: `step.Config.permission_mode`; `advance` resolves each tool call through
  `decide_mode`; the toolbox effect payload carries the mode.
- `src/composition/toolbox.xsh` and `src/composition/mcp_call.xsh`: mode-aware `offered`, nested `run` and
  `xfx mcp call` bridge decisions.
- `src/turn/runtime.xsh`: subagent children inherit `cmd.permission_mode`; the toolbox menu and shell MCP
  bridge are built with the mode.
- `src/tui/app.xsh`: full access builds the turn with `rules = Scope(workspace: true)` and
  `tools = identity.TOOLS`; `turn_decide` prompts whenever the reducer asks for a person.

## Tests

## Gaps against FX

- `auto` has no safety-review model, read-only shell classifier or reversible-command table, so shell commands and
  MCP tools prompt where FX's auto mode can approve them automatically.
- Mode changes apply from the next turn (a turn's `step.Config` is fixed when it starts); FX applies them to live
  checks.
- The chosen mode is not persisted to `settings.json` (profiles are shared with `ask`/`acp`); FX saves it to its
  user settings. FX also lists the mode in `/status` and its settings menu; XFX has neither surface.
- `/permissions remember|revoke`, session grants and the `/permissions` info panel rows are absent; bare
  `/permissions` is a transcript notice.
- A `PreToolUse` hook's `ask` verdict still ends the call as a denial, in full access too, where FX prompts a
  person. Hook inputs keep the documented constant `permission_mode: "auto"` field `docs/hooks.md` records.

## Tests

`tests/tui-permissions.xsh` (real PTY + scripted loopback provider + stdio MCP fixture, disposable temp home):

- `permission_modes_parse_and_decide`: mode parsing/labels/cycle, `decide_mode` for ask/auto/full-access,
  `identity.parse_tui` default and flags, `parse_acp` and headless `parse` fixed to ask.
- `tui_defaults_to_full_access_tools_and_no_prompts`: stencil-shaped restrictive settings (`tools` four
  names, `subagent: deny`, `toolbox: deny`, `shell: ask`) and a profile MCP server. One prompt turns
  `write_file`, `shell`, a `toolbox` `run` of the MCP tool and a `subagent` spawn, all with no prompt; the
  request tool list is the six built-ins plus the MCP tool, the MCP menu is in the system message, the child
  runs with the four leaf tools, files and MCP result are checked, the footer leads with `full access`. A
  second prompt in the same session and a `tui --resume` launch both stay full access with no prompt, and the
  log contains no mode string.
- `tui_ask_mode_follows_settings_and_prompts`: `--ask` prompts for a configured `ask` rule, denies with `n`
  (file not created), allows with `y` on the next turn, allows a settings `allow` read and denies an unset
  key without a prompt.
- `tui_auto_mode_follows_fx_defaults`: `--auto` with an empty permission map allows read/edit/write,
  prompts for shell (denied, file not created).
- `tui_permissions_command_and_shift_tab_switch_modes`: `/permissions` display, `/permissions ask` changes
  the next turn to settings tools and prompts, `/permissions yolo` restores full access, unknown argument
  usage, Shift+Tab cycling and `/permissions reset`.
- `headless_ask_keeps_configured_permissions`: `xfx ask --json` with the same stencil-shaped settings
  denies the `shell` call without a prompt and creates no file.
- `tui_help_lists_permission_mode_flags`: `tui --help` lists the flags and usage lines; invalid mode,
  conflicting flags and mode flags on `ask`/`acp` exit 2.

Existing TUI tests updated for the new default: `tests/tui-session.xsh` launches its permission-prompt test
with `--ask`; `tests/tui-qualification.xsh` expects the six-tool full-access request and no prompt;
`tests/tui.xsh` covers the mode footer and Shift+Tab decoding.
