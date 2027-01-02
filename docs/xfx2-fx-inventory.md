# FX interactive surface inventory (XFX-2)

Inventory of the interactive surface of the FX the operator runs, for
[roadmap section "Interactive FX replacement"](roadmap.md) item 2 ("Match the
FX TUI exactly") and its four exercise rows:
`G` startup/idle/help/pickers/overlays, `C` compose/paste/edit/history/editor,
`S` stream Markdown/code/diffs/tool calls, `T` steer/cancel/retry/sessions/
resume/resize/quit, plus `M` permission modes and their statusline text.

## Reference

| Item | Value |
| --- | --- |
| Binary | `~/.local/bin/fx` |
| SHA-256 | `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597` (verified 2027-01-01) |
| Version | FX 0.0.21 (`fx --version` → `𝒇x v0.0.21`) |
| Build revision reported by `fx status --json` | `aa4dc93ca90a` ("docs(fx): record the v0.0.21 carry") |
| Source checkout (read-only) | `~/repos/laputa-systems/fx` at `aa1d57ed4964b8cfdc58385926292c485e2e7935` |
| Source vs binary | `aa4dc93ca90a` is an ancestor of `aa1d57ed`; the product-code diff is outside the TUI (`maintainer_footer` in top-level help, doctor/config/CLI text, ACP, `builtins/tools.zig`, `mcp_host/verbs.zig`). The TUI registry (`src/builtins/commands.zig` `slash_specs_src`), renderer, input and session code are identical. The binary is authoritative; captures come from the binary. |
| Terminal | tmux 3.8a pane, `TERM=xterm-256color`, `COLORTERM=truecolor`, `COLORFGBG=15;0`, `LANG=en_US.UTF-8`, pane size from each case |
| Theme | default: settings has no `theme`; value `fx` = `fx_dark` under `COLORFGBG=15;0` (see Themes) |
| Settings fixture | `{"provider":"gateway"}`; `FX_HOME` is a disposable `<run>/home/.fx`; workspace is `<run>/workspace` |
| Provider | loopback fake AI Gateway (`dev/parity/gateway.ts`), model `openai/gpt-5`; scripted SSE `text-delta`/`tool-call`/`finish` |
| Recording | `FX_RECORD=<tape> FX_RECORD_INPUT=1 FX_DEBUG_RECORD_SILENT_BANNER=1` |
| Frozen capture | `tests/fx-parity/` (`manifest.json`, `cases/<id>/tape.fxtape`, `cases/<id>/expected.json`); how to recapture: [xfx2-fx-capture.md](xfx2-fx-capture.md) |

`fx` exits 1 with `fx runs gateway and the configured opencode-go, openrouter,
and omlx connections; set "provider" in ~/.fx/settings.json` when
`settings.json` is `{}` and no provider flag/environment is set on this build
(`src/core/config/config_runtime.zig:592`), so the capture settings file names
`"provider":"gateway"`. FX's own `tests/e2e/real-path-corpus/lib/run.ts` writes
`{}` and does not set `FX_PROVIDER`; on this binary that path needs a provider
setting (recorded under Gaps).

**Verified column**:
- `capture` — behaviour seen in a frozen checkpoint in `tests/fx-parity`
  (case id in the fourth column).
- `capture+source` — captured and matched in the cited source.
- `source` — read from the FX source at `aa1d57ed`; not exercised by a frozen
  tape (listed under Gaps when it matters).

## Summary counts per area

| Area | Items in table | Captured | Source only |
| --- | --- | --- | --- |
| 1 Startup, idle, statusline and footer | 14 | 14 | 0 |
| 2 Help menu, slash completion, pickers and overlays | 20 | 15 | 5 |
| 3 Slash commands | 45 (37 in menu) | 14 exercised in captures | 31 |
| 4 Keybindings | 26 | 13 | 13 |
| 5 Composer: edit, paste, multiline, history, external editor | 13 | 10 | 3 |
| 6 Streaming, Markdown, code, diffs, tool calls | 18 | 17 | 1 |
| 7 Permission prompts, approvals, questions | 13 | 12 | 1 |
| 8 Session lifecycle: steer, cancel, retry, sessions, resume, resize, quit | 17 | 15 | 2 |
| 9 Themes | 10 | 8 | 2 |
| Total | 176 | 118 | 58 |

(Counts are rows in the tables below; a row is counted once even when several
capture cases verify it.)

## 1. Startup, idle composer, statusline and footer

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Boot row | Row 0: `𝒇x v0.0.21 · Run /help for commands`; `𝒇x` bold, version text `fg=245` (`\x1b[38;5;245m`); no border; content starts at the top-left of the pane | `src/ui/render.zig:339` (`"{s}𝒇x{s}{s} {s} · Run /help for commands"`) | `G01-boot-idle-80x24`, `G02-boot-idle-160x40` | capture+source |
| Idle layout | Welcome row 0, blank row 1, composer row 2, blank row 3, statusline row 4, rows below blank; the footer sits directly under the composer and moves down as the transcript grows (not bottom-pinned) | `src/ui/footer/paint_plan.zig:665` (`composeFooterFrame`), `src/ui/render.zig:706` | `G01`, `G02` | capture |
| Wide layout | At 160x40 the same four rows appear at the top; no extra frame, borders or centring | `src/ui/footer/paint_plan.zig` | `G02-boot-idle-160x40` | capture |
| Composer bar | `┃` in `fg=255` at column 0; typed text follows after a space; cursor is a terminal cursor (not a drawn block) at row 2 col 2 when empty, visible | `src/ui/footer/input_presentation.zig` (`appendMessageLayoutRow`), `src/ui/footer/render_input.zig` | `G01`, `C01`, `C02` | capture |
| Statusline segments (idle) | `auto · gpt-5 · ?/256k · auto80%`: permission label, compact model label (`openai/gpt-5` → `gpt-5`), unknown context `?` over model context `256k`, auto-compaction percentage `auto80%` when `context_used == 0` | `src/ui/render.zig:404` (`permissionModeStatusLabel`), `:393` (`statusModelLabel`), `:652`, `:660-670` | `G01`, `G03`, `C03` | capture+source |
| Statusline segments (after a turn) | `0k/256k 0% · CH? · auto80% · in5 · ↓5 · cost?`: context `used_k/total_k pct%`, cache-hit `CH?` when usage input tokens are known but cache hit is not, `auto80%`, session usage `in<count> ↓<count>` (plus `R`/`W` cache tokens when reported), `cost?` when billing is unavailable; separators `" · "` dim | `src/ui/render.zig:428-475` (`appendCacheHit`, `appendSessionUsage`), `:652-680` | `G09`, `S01`, `S02`, `T05` | capture+source |
| Mode label `ask` | Statusline begins `ask` with `statusline_style` `fg=245` (the whole label+model text is one styled run) | `src/ui/render.zig:404-413` (`.ask => "ask"`) | `M03-ask-idle`, `M05`, `M06` | capture+source |
| Mode label `auto` | `auto` in `permission_auto_style` `fg=252`, followed by `fg=245` rest: `auto · gpt-5 · ?/256k · auto80%` | `src/ui/render.zig:404-413` | `G01`, `M04-auto-idle`, `M05`, `M06` | capture+source |
| Mode label `full access` | `full access` in `fg=252`, and the right-aligned danger note `Full access enabled: fx permission checks disabled` in `fg=252` at column `width-50` (col 50 of 100): `full access · gpt-5 · ?/256k · auto80%            Full access enabled: fx permission checks disabled` | `src/ui/render.zig:404-413` (`.yolo => "full access"`), `src/core/permissions/permissions.zig:93` (`yolo_warning_text`), `src/ui/footer/input_presentation.zig:860` (`dangerStatusText`), `paint_plan.zig` | `M01-full-access-idle`, `M02-yolo-alias-idle`, `M05`, `M06`, `S02` | capture+source |
| Default mode of bare `fx` | Bare `fx` with no flags starts in **`auto`** (`permission_mode` defaults to auto; `fx status --json` reports `"permission_mode":"auto"`), not `ask` and not `full-access`. `--ask`, `--auto`, `--full-access` and `--yolo` (= `--full-access`) set the starting mode; `--permission-mode` takes `ask|auto|full-access` | `src/core/config/settings_store.zig` (Settings default), `src/core/shared/types.zig:4163-4190` (`PermissionMode.parse`, `.yolo.label() == "full-access"`), `src/core/cli/cli_surface.zig:6055-6057` | `G01`, `M01`–`M04` | capture+source |
| Statusline right-side notes and cues | The same row shows right-aligned transient text: `Full access enabled: fx permission checks disabled` (full access), `nothing to fork yet`, `permissions: mode set to ask`, `permissions: mode set to auto`, `permissions: permissions reset to ask, session grants cleared`, `effort: openai/gpt-5 has no levels to choose from`, `esc again to interrupt`, `esc again to clear`, `press ctrl+c again to exit`; when a hint row exists it is placed on the hint row instead | `src/ui/footer/input_presentation.zig:546-760` (`composeHintRow`, `dangerStatusText`), `paint_plan.zig:1028-1104` | `M05`, `M06`, `G09`, `T02`, `T03`, `T11` | capture+source |
| `/permissions reset` | Resets the mode to **`ask`** (not the launch default `auto`) and clears session grants; note reads `permissions: permissions reset to ask, session grants cleared` | `src/core/session/session_commands.zig`, `src/ui/render.zig:404` | `M05-permissions-switching` | capture |
| Statusline toggles | `/statusline [context\|session\|workspace]`; Settings menu rows `Status line context`, `Status line session`, `Status line workspace` with `off`/`on`. Fresh-profile defaults captured in `G05`: context `on`, session `off`, workspace `off`; also Slash menu categories `on`, Collapse tool calls `off`, Message background `off`, Permission mode `auto`, Session titles `on`, Sound level `off`, Prompt history `on`, Rex session names `on`. Right on a row saves (`status_line.session: true` in `settings.json`) and shows `» statusline: saved to global settings (scope=global)` plus the note `statusline: <name>: on`; with session on the title joins the statusline (`auto · gpt-5 · first prompt · …`), with context off the `?/256k` and `auto80%` segments leave (`auto · gpt-5 · CH? · in5 · ↓5 · cost?`) | `src/core/config/settings_keys.zig:169-227`, `src/ui/footer/settings_menu_presentation.zig`, `src/core/app/app_commands.zig` (`applyStatuslineItemNow`, `applySettingsCatalogChange`) | `G05-settings-overlay`, `G11-settings-toggle-persists` | capture+source |
| Hint row | Only shown while a surface owns it (menus, approval, question, armed Esc/Ctrl+C); idle composer has no hint row. Hints are dim `fg=245` with `↑↓`, `tab`, `enter`, `esc` words, e.g. `↑↓ navigate     enter use     esc close` | `src/ui/footer/input_presentation.zig:546`, `:888-1130` | `G03`–`G09`, `S04`, `S05`, `T02`, `T11` | capture+source |

## 2. Help menu, slash completion, pickers and overlays

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Slash completion menu (`/`) | Typing `/` opens an inline menu under the composer: divider (`─`×width, `fg=240`), header `commands` (`fg=245`), up to 5 rows `  /help          show available slash commands` with the selected row in `selected_completion_style` (`bold fg=255`) including its description, a `  ↓ 32 more` row, divider, hint `↑↓ navigate     enter use     esc close`; typing filters; Enter submits the selected command (with a trailing space for argument commands) | `src/ui/footer/picker_presentation.zig`, `src/ui/footer/input_presentation.zig:1095-1130`, `src/core/slash_commands/command_specs.zig:1510-1560` (`slashCompletionCount`/`nthSlashCompletion`) | `G03-slash-picker-80x24` | capture+source |
| `/help` menu overlay | `/help` Enter opens a full-width overlay under the composer: header `Commands 37  [All]  General  Session  Account  Model  Appearance  Security  Workspace  Media  …`, then command rows `  /help           show available slash commands` (17 visible at 100x30), bottom divider and hint `↑↓ navigate     tab category     enter open     esc close`; Tab cycles categories (`Commands 5  All  [General]  Session …` shows the General rows); typing searches; Esc closes | `src/ui/footer/help_menu_presentation.zig:260-380`, `src/core/slash_commands/command_specs.zig:855-880`, `src/core/app/app_input_runtime.zig:4385-4430` (`help_menu` keys) | `G04-help-menu` | capture+source |
| `/settings` overlay | `/settings` Enter opens `Settings 15  [All]  Interface  Agent  Notifications  Advanced` with 15 rows (`Status line context`, `Status line session`, `Status line workspace`, `Slash menu categories`, `Collapse tool calls`, `Message background`, `Model`, `Reasoning effort`, `Fast mode`, `Ultrafast mode`, `Permission mode`, `Session titles`, `Sound level`, `Prompt history`, `Rex session names`) each showing its current value (`off`/`on`/`ask`/`auto`/`full access`/model/effort); selected value bold `fg=255`, other values `fg=245`; the Reasoning effort row lists `default` and the model's levels when it declares any (or a non-default effort is in use) and Fast/Ultrafast mode list `off  on` when the model supports the mode (or it is on), their notes on the hint row (`fast: on`, `ultrafast: requested on`); hint `↑↓ navigate     tab category     ←→ change     esc close`; `←→` toggles the row and saves it (`permission_mode`: `full-access` plus `yolo_acknowledged: true`; `prompt_history.enabled`; `sound` switches; `effort` and the speed modes as in their commands; `» <setting>: saved to global settings (scope=global)` in the transcript) | `src/ui/footer/settings_menu_presentation.zig`, `src/core/config/settings_catalog.zig`, `src/core/app/app_commands.zig` (`applySettingsCatalogChange`, `applySettingsCatalogMenuChange`), `input_presentation.zig:950-970` | `G05-settings-overlay`, `G11-settings-toggle-persists` | capture+source |
| `/model` picker | `/model` Enter opens overlay `models   < All >` (provider tab `< All >` bold), the provider catalog's model rows (`  openai/gpt-5`, selected row bold; the profile's declared models then any model only the provider lists), note `  Provider catalog: models from profile settings.`, divider, hint `↑↓ navigate     enter use     esc close`. Enter on a model with reasoning levels closes the overlay and opens the inline effort column under `/model <id> ` (rows `default` and the levels at the composer's cell column, selected bold, six rows reserved with unused rows blank, the statusline previewing the model and level); Enter on an effort row of a model with a speed opens the speed column (`normal`, `fast`, `ultrafast`) under `/model <id> <effort> `, else the pick commits: the model, effort, Fast and Ultrafast state save in one patch (`models.<provider>`, `provider`, `effort`, `fast_mode`/`ultrafast_mode`/`fast_mode_model_bound`), announces `» Switched to <model> (effort: <level>, speed: normal)` and, with `FX_MODEL` set, `» model picker: saved to global settings (scope=global); fresh sessions here use higher-precedence model=process_override`; the statusline shows the new model. The `/model` list is the provider catalog: the gateway's `/coding-agent/v1/models` (entries carry `reasoning_options`, `fast_options`/pricing and the ultrafast tier) or a configured connection's `model_metadata` plus, with `fetch_models`, `GET <base_url>/models` ids | `src/ui/footer/model_menu_presentation.zig`, `src/core/app/model_cache_runtime.zig`, `src/core/session/session_commands.zig` (`finishPickerChoiceFrom`, `announceModelSelectionFrom`), `src/gateway/picker_presentation.zig` (`composePickerOptionRow`), `src/builtins/gateway.zig` (`parseModelCatalogForView`) | `G06-model-picker`, `G10-picker-applies-model`, `G13-model-picker-effort-persist`, `G16-provider-catalog` | capture+source |
| `/theme` argument list and switch | `/theme` Enter keeps `/theme` in the composer and shows an inline completion list of five rows plus `↓ N more`: `off` (`the terminal's own colors`), `fx` (`fx's own colors, the default · current`), `geist` (`grays and teal, only colors from the Geist palette`), `breadbin` (`light blue and lavender, like an 8-bit home computer`), `dotmatrix` (`olive greens, like a handheld game screen`), `beige` (`cream, brown, and olive, like a beige PC`), then the files in `$FX_HOME/themes` (`  mine  your file, dark`; a broken file `  broken  your file is not valid JSON`); current row bold; typed text filters the list; `/theme geist` applies the palette (truecolor runs `#0ac7b4` for `auto`, `#a1a1a1` for statusline text) and shows the right-side note `theme: geist`; `/theme fx` restores the default palette and shows `theme: fx`; `/theme mine` applies the file's slots and saves `theme`; `/theme broken` shows `✗ $FX_HOME/themes/broken.json is not valid JSON, so fx keeps mine · fix the file, or pick another with /theme`; an unknown name shows `✗ no theme named missing; choose off, fx, light, dark, geist, breadbin, dotmatrix, beige, aaa, lighty, or mine` | `src/core/cli/cli_theme.zig`, `src/core/themes/catalog.zig:126-135`, `src/core/themes/source.zig`, `src/core/shared/theme.zig` (`parseNative`), `src/core/app/app_commands.zig` (`handleThemeCommand`), `src/core/app/app_render_runtime.zig` (`applyThemeSetting`) | `G07-theme-picker-and-switch`, `G12-theme-from-file` | capture+source |
| `/agents` menu | Overlay `  Agents 1`, row `  main  new session  idle  gpt-5` (name bold, status words bold), divider, hint `↑↓ preview     enter switch     esc back`; Ctrl+X opens the same list; Down on an empty composer opens it when another agent exists | `src/ui/footer/agents_menu_presentation.zig:38`, `:287` (`hintVariants`), `src/core/app/app_input_runtime.zig:6905` | `G08-overlays-agents-skills-mcp-permissions` | capture+source |
| `/skills` picker | Overlay `skills   < All >`, empty state `  no skills.` / `  add one to ~/.fx/skills.`, divider, `esc close` | `src/ui/footer/skills_menu_presentation.zig:98-129` | `G08` | capture+source |
| `/mcp` panel | Overlay `MCP servers`, empty `  no MCP servers.` / `  add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.`, divider, `esc close` | `src/ui/footer/mcp_host_menu_presentation.zig` | `G08` | capture+source |
| `/permissions` panel | Info panel (cursor hidden, transcript cleared from view): title `Permissions`, rows `Mode auto`, `Configured rules none`, `Session grants none`, `Saved rules none`, `Change mode /permissions ask, auto, full-access, or reset`, `Remember /permissions remember allow\|deny <tool-name> <arguments-json>`, `Revoke /permissions revoke <rule-id>`, divider, `esc close` | `src/core/output/output_contracts.zig:2981`, `src/core/session/session_commands.zig:41`, `src/ui/footer/info_panel_presentation.zig` | `G08`, `F05-v1-rules-permissions` | capture+source |
| `/status` panel | Info panel: title `Status`, rows `Session <id> · not saved yet` (or stored id), `Model`, `Auth`, `Permissions`, `Workspace` (absolute path), `Turns`, `Session grants`, `Step limit`, `Build`, divider, `esc close` | `src/core/output/output_contracts.zig`, `src/ui/footer/info_panel_presentation.zig` | `F07-status-panel` | capture |
| `/resume` picker | Overlay `Sessions N  [Current workspace]  All workspaces` (`[Current workspace]` active bold), rows `<title>    <workspace> · <age> · <N> turn(s)` (age `now`/`5m`/`2h`/`1d`, normalized to `now`), empty `  No sessions found.`, hint `↑↓ navigate     tab scope     enter resume     esc close`; Enter resumes, Tab switches scope | `src/ui/footer/resume_menu_presentation.zig:24`, `:419-432`, `src/core/session/session_catalog.zig:169-172`, `input_presentation.zig:1073` | `G09-idle-command-notices` (empty), `T06-resume-picker`, `F01-v1-plain-resume` (3 fixture sessions listed, newest first, Enter resumes `CONV_FIRST 3`) | capture+source |
| `/fork` menu | With a saved turn: overlay header `Fork 1  Select a prompt to fork before`, rows `  1  <prompt>` and `     Fork at this exact point`, divider, hint `↑↓ navigate     enter fork     esc close`; idle shows statusline note `nothing to fork yet`. Enter forks at the selected row: the new session's screen is its restored transcript plus `» session forked: <title> (fork)`, the raw lines `Resume the original session with:` and `fx --resume <source id>`, and the composer; a row before a prompt restores that prompt's text in the composer; the new session's title is marked ` (fork)` once and `/resume` lists the sessions except the one on screen, newest first (a fork's first line is stamped at the fork, so it lists before its source); the fork's first log line records `forked_from {id, seq}` (source session and its line at the fork point) and a fork of a fork names its fork, `/status` in a fork shows the fork's own id and turns with no origin row. When the source had copyable subagents at the fork point, Enter asks `Bring N subagent(s) into the fork?` (`enter yes     n or esc no`; `Fork` header, the chosen prompt, the question); yes copies each child session up to the fork point's line time (open turn interrupted/cancelled) parented to the fork with `forked_from` naming the child | `src/ui/footer/fork_menu_presentation.zig:26-34`, `src/core/app/app_session_runtime.zig` (`openForkMenu`, `submitForkMenu`, `forkAtSelection`, `writeResumeNotice`), `src/core/session/session_adapter.zig` (`forkPoints`, `fork`), `src/core/session_manager/session.zig` (`openForkWithChildren`, `openChildCopy`), `src/core/subagent/child_state.zig` (`copyableAtFork`, `forkCopy`) | `T08-fork-session`, `T12-fork-enter`, `T16-fork-pinning`, `G09`; the subagent question is source-only | capture+source |
| `/provider` picker | `/provider` Enter opens the sign-in/provider picker with `checking credentials...` while providers are probed; picker hints name providers/categories; signing in needs credentials | `src/ui/footer/picker_presentation.zig`, `src/core/auth/auth_runtime.zig` | none (Gaps) | source |
| `/effort` menu | With a model that has reasoning levels: menu `Effort <N>  <model>`, a blank row, then `default` and each level (`  default  current`, `  low`, …) with the `current` marker at indent + widest label + 2 and the selected row bold, hint `↑↓ navigate     enter use     esc close`; Enter applies the level, saves `effort` (`auto` for `default`) and writes `» Reasoning effort set to <level> for <model>`; `/effort <level>` applies a listed level or shows the statusline note `effort: <level> is not available for <model>; levels: default, …` (or `effort: levels for <model>: default, …` for a word that is not a level name); with a model declaring no levels (the default gateway catalog model `openai/gpt-5` without `reasoning_options`) `/effort` only shows the statusline note `effort: openai/gpt-5 has no levels to choose from` | `src/ui/footer/effort_menu_presentation.zig:20-21`, `:108`, `src/core/session/session_commands.zig` (`handleEffort`, `selectEffort`, `announceEffortSelection`, `writeNoEffortLevelsNotice`) | `G14-effort-command` | capture+source |
| `/fast` | `/fast` toggles and `/fast on\|off` sets Fast mode: a statusline note `fast: on\|off`, on a model that declares no Fast mode the note `fast: This model does not come with a fast mode.`, another argument `✗ usage: /fast [on\|off]`; turning Fast on turns Ultrafast off; the change applies to the run and saves `fast_mode`, `ultrafast_mode` and `fast_mode_model_bound: true` only when the launch model is not a process override (`FX_MODEL`, `--model`, `--provider`), and the request carries `providerOptions.gateway.speed = "fast"` on the gateway route | `src/core/session/session_commands.zig` (`handleFast`, `setFastMode`, `changeFastModeFrom`, `savesModeChange`), `src/core/app/app_input_runtime.zig` | `G15-fast-mode-settings` | capture+source |
| `/ultrafast` | `fleetExcludedSlash` hides `/ultrafast` in the captured 0.0.21 build: typed `/ultrafast on` is submitted to the model as a prompt. Ultrafast mode is reached through the `/settings` Ultrafast mode row (or the hidden `--ultrafast` flag): the note `ultrafast: requested on\|off`, the statusline Ultrafast mark `⚡︎` (yellow `#ffcc00`), and the request's `providerOptions.gateway.only = ["openai"]` with `providerOptions.openai.serviceTier = "ultrafast"`; a model off the route or without the priced catalog tier says `This model does not come with an Ultrafast mode.` | `src/core/slash_commands/command_specs.zig:26` (`fleetExcludedSlash`), `src/core/session/session_commands.zig` (`handleUltrafast`, `setUltrafastMode`, `applyUltrafastModeFrom`), `src/core/config/model_capabilities.zig` (`ultrafastRoute`, `ultrafastSupported`) | `G15-fast-mode-settings` | capture+source |
| `/usage` menu | Provider usage/spend panel with period tabs (`tab period`), detail view, `ctrl+r refresh` | `src/ui/footer/usage_presentation.zig`, `input_presentation.zig:1001-1030` | none (Gaps) | source |
| `/compact` (idle vs with context) | Idle: transcript line `No context to compact.`; with history: status activity `• Compacting 0% (0s)`, then the warning `» context: Compaction can drop the saved thinking of openai/gpt-5, so the next reply may miss some context. Press Esc to cancel.` and `✓ Context compacted (0s)` | `src/core/output/activity_status.zig:57-79` (`compactionFeedbackLabel`, `compactionDoneNotice`), `src/core/compactor/compactor.zig` | `G09` (idle), `T07-compact-with-context` | capture+source |
| `/rename` (idle vs with context) | Idle: transcript system notice `» session: nothing to name yet: send a message first` (label `» session:` bold, text `fg=250`); with context it renames from `<title>` or recent messages | `src/core/output/transcript_presentation.zig` system notice rows, `src/core/app/app_commands.zig` | `G09` | capture+source |
| `/clear`, `/new` | `/new` resets the transcript, usage and window title to the idle screen silently (no notice): welcome row, empty `┃` composer, `auto · gpt-5 · ?/256k · auto80%`; the next prompt starts the new session (`FRESH_REPLY`); `/clear` clears the visible transcript while keeping the session | `src/core/app/app_session_runtime.zig` (`newSession`), `src/builtins/commands.zig:960-1010` | `T09-new-session` | capture |
| `/statusline` menu, `/sound`, `/theme` arg lists | Argument completion pickers for switches (`off`/`on`/`max`) with the selected current value; `/theme` list above | `src/core/slash_commands/command_specs.zig` (`statuslineArgCompletion`, `notificationsArgCompletion`, `themeArgCompletion`) | none beyond `/theme` | source |
| `/login`, `/logout`, `/credits`, `/trace`, `/hook`, `/mods`, `/sandbox`, `/shell`, `/workspace`, `/allowlist`, `/image(s)`, `/paste`, `/mcp` submenus | Command-specific text answers or panels; `/image`/`/paste` attach images; `/allowlist` views workspace/global rules; `/workspace` manages extra directories; `/mcp` has `list/show/add/remove/login/logout/approve/reject`; `/hook` has `list/show/trust/untrust/enable/disable/test/log` | `src/builtins/commands.zig:960-1010`, `src/core/session/session_commands.zig`, `src/core/app/input_submit_runtime.zig` | none (Gaps) | source |

## 3. Slash commands

FX's TUI registry has 45 commands (`src/builtins/commands.zig:960-1010`);
the `/help` overlay shows **Commands 37**. Hidden from the menu: entries
skipped while an experiment is off (`/mods`), the monitor entry when
`experimental.monitor` is off, and entries whose prompt credential is missing
(`/credits`, `requires_prompt_credential`); `/login` and `/logout` are
provider-setup paths and `/trace` is a product diagnostic. Aliases: `/exit` →
`/quit`, `/img` → `/image`, `/hooks` → `/hook`, `/clip` → `/copy`, `/balance`
→ `/credits`. All are in `src/builtins/commands.zig:960-1010`.

| Command | Category | UI captured | Behaviour / UI (verified where noted) |
| --- | --- | --- | --- |
| `/help` | general | `G04` | Opens Commands 37 overlay with category tabs |
| `/clear` | general | — | Starts a fresh conversation while keeping managed processes; returns to idle screen |
| `/new` | session | `T09` | Starts a fresh session (clears transcript/usage) |
| `/reset` | session | — | Resets the current session context |
| `/resume` | session | `G09`, `T06` | Sessions picker (`Sessions N [Current workspace] All workspaces`) |
| `/launch [profile]` | session | — | Starts another fx instance on this host |
| `/close` | session | — | Closes the fx instance on screen |
| `/agents` | session | `G08` | Agents menu (`Agents N`) |
| `/rename [title]` | session | `G09` | Names the session; idle notice `nothing to name yet` |
| `/fork` | session | `T08`, `G09` | Prompt fork menu, or status note `nothing to fork yet` |
| `/login` | account | — | Provider and sign-in picker (hidden from menu) |
| `/logout <provider>` | account | — | Signs out of a provider session |
| `/provider` | account | — | Pickers with `checking credentials...` |
| `/stats` | account | — | Terminal rendering counters |
| `/usage` | account | — | Provider usage/spend panel |
| `/status` | general | `F07` | Status info panel |
| `/image <path>` (`/img`) | media | — | Attaches an image by path |
| `/images [clear]` | media | — | Manages pending image attachments |
| `/model [id-or-query]` | model | `G06` | Model picker (`models < All >`) |
| `/effort [level]` | model | — | Effort menu or no-levels note |
| `/permissions [ask\|auto\|full-access\|reset\|remember\|revoke]` | security | `G08`, `M05` | Panel when bare; argument switches mode and shows status note |
| `/allowlist ...` | security | — | Trusted commands/tools/URLs rules |
| `/undo` | session | — | Undoes the latest tracked file operation |
| `/mcp ...` | extensions | `G08` | MCP servers panel / subcommands |
| `/hook ...` (`/hooks`) | extensions | — | Hooks list/show/trust/untrust/enable/disable/test/log |
| `/mods ...` | extensions | — | Mods manager (hidden while `experimental.mods` off) |
| `/skills ...` | extensions | `G08` | Skills picker; `$` opens skill search |
| `/copy [all\|target]` (`/clip`) | session | — | Copies the latest reply or named target |
| `/trace` | product | — | Copies a private diagnostic trace as JSONL |
| `/compact` | session | `G09` | Summarizes context; idle `No context to compact.` |
| `/settings` | appearance | `G05` | Settings 15 overlay |
| `/credits` (`/balance`) | account | — | Gateway credits balance (needs prompt credential) |
| `/paste` | media | — | Attaches a clipboard image when supported |
| `/fast [on\|off]` | model | `G15` | Toggles Fast mode when supported |
| `/ultrafast [on\|off\|status]` | model | — | Requests Ultrafast mode when supported (fleet-excluded from the slash registry in 0.0.21: typed text goes to the model; reached via `/settings` Ultrafast mode, `G15`) |
| `/statusline [context\|session\|workspace]` | appearance | — | Toggles statusline segments |
| `/sound [on\|off\|max]` | appearance | — | Toggles sounds and terminal bells |
| `/theme [name]` | appearance | `G07` | Theme argument list; switches palette (`theme: geist`, `theme: fx`) |
| `/workspace [list\|add\|remove\|clear]` | workspace | — | Additional workspace directories |
| `/shell reload` | workspace | — | Reloads shell startup files for commands |
| `/sandbox setup` | workspace | — | Chooses Vercel team/project for remote commands |
| `/monitor [list\|stop <id>]` | extensions | — | Lists or stops monitors |
| `/trust [yes]` | extensions | — | Trusts folder hooks/.mcp.json servers after a list |
| `/version` | general | — | Shows fx version |
| `/quit` (`/exit`) | general | `T11` | Exits interactive shell (Ctrl+C twice also exits) |

## 4. Keybindings

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Enter (`\r`) | Submits the composer; while a turn streams it queues a steering message shown as a `┃ <text>` row above the status/composer | `src/ui/input/escape_parser.zig` (`13 => remapped_byte '\r'`), `src/core/app/app_input_runtime.zig` steer routing | `T01-steer-mid-turn`, all turn cases | capture+source |
| Ctrl+J (`\n`) | Inserts a newline in the composer (`insert_newline`); captured joining `second line 世界` onto the previous draft line | `src/ui/input/shortcuts.zig:26` (`'\n' => .insert_newline`) | `C01-compose-wrap-edit-multiline` | capture+source |
| Esc | Cancels/closes the top picker or overlay; in a turn, arms interrupt (`esc again to interrupt`) for 1000 ms, second Esc within that window cancels the turn (later Esc disarms); | `src/core/input/gesture_state.zig:5` (`escape_interrupt_window_ms = 1000`), `escape_parser.zig`, `input_presentation.zig:580`, `app_input_runtime.zig` cancel routing | `G03`–`G09`, `T02-cancel-escape` | capture+source |
| Ctrl+C | With a draft: clears the draft and shows `press ctrl+c again to exit`; with a streaming turn: cancels it and shows the same exit hint; on an empty idle composer: arms exit, second Ctrl+C exits with status 0 | `src/core/app/app_input_runtime.zig:2973` (`ctrl_c_exit_hint_armed`), `input_presentation.zig:567` | `C01`, `T03-cancel-ctrl-c`, `T11-quit-ctrl-c-restore` | capture+source |
| Shift+Tab (`ESC[Z`) | Cycles permission mode: from `auto` → `full access` → `ask` → `auto` (one press per mode) | `src/ui/input/escape_parser.zig:623`, `:784` (CSI Z / kitty shift+tab → `toggle_permission_mode`), `src/core/input/input_action.zig:90` | `M06-shift-tab-mode-cycle` | capture+source |
| Up / Down | With an empty composer: Up recalls the newest prompt (`┃ second prompt`); next Up moves the cursor to the draft start (text unchanged); next Up recalls the older prompt; Down goes newer / returns toward draft; in a multiline draft Up/Down move visually | `src/core/app/input_completion_runtime.zig:319-399` (`routeComposerVertical`), `src/core/input/composer_history.zig` | `C03-prompt-history-recall` | capture+source |
| Ctrl+N | History next (`history_next`) | `src/ui/input/shortcuts.zig:17` | — | source |
| Ctrl+A / Ctrl+E | Move to line start / line end | `shortcuts.zig:11-12` | — | source |
| Ctrl+B / Ctrl+F | Move one character left / right | `shortcuts.zig:13-14` | — | source |
| Left/Right, Home/End, word moves | Character/word/line motion; Ctrl+Left/Right word moves; Alt/Ctrl arrows paragraph or word moves; Shift+arrows extend selection | `escape_parser.zig:74-110` (`modifiedArrowAction`), `shortcuts.zig:50-63` | `C01` (left arrows, Ctrl+W) | capture+source |
| Ctrl+D | Delete forward | `shortcuts.zig:19` | — | source |
| Ctrl+K / Ctrl+U | Delete to line end / line start | `shortcuts.zig:20-21` | — | source |
| Ctrl+W | Delete whitespace-delimited word left (`delete_whitespace_word_left`) | `shortcuts.zig:22` | `C01` | capture+source |
| Ctrl+Y / Ctrl+_ (31) | Yank / undo | `shortcuts.zig:23-24` | — | source |
| Ctrl+L (12) | Redraw screen | `shortcuts.zig:25`, `app_input_runtime.zig` redraw | — | source |
| Backspace / Delete | Delete backward / forward | `shortcuts.zig:27`, `escape_parser.zig` | — | source |
| Ctrl+O (0x0f) | Toggles the full transcript screen (`toggle_full_transcript`), an alternate-screen diagnostic view with timestamped system/provider/tool lines; Ctrl+O again returns | `escape_parser.zig:113` (kitty ctrl+o), `:271` (`15 => .toggle_full_transcript`), `src/ui/full_transcript_screen.zig` | probe only (Gaps) | source |
| Ctrl+P (0x10) | Opens the model catalog (`open_model_catalog`) | `escape_parser.zig:272` | — | source |
| Ctrl+T (0x14) | Cycles reasoning effort (`cycle_effort`) | `escape_parser.zig:273`, `input_action.zig:95` | — | source |
| Ctrl+X (0x18) | Opens the agent list (`open_agent_list`) | `escape_parser.zig:274`, `input_action.zig:98` | — | source |
| Ctrl+G (0x07) | Runs the external editor over the composer (`VISUAL` then `EDITOR`); returns edited text into composer | `src/core/app/app_input_runtime.zig:6`, `:2338` (`routeCtrlG`), `src/core/hosts/native_external_editor.zig:27-28`, `src/main.zig:1765` | `C04-external-editor` | capture+source |
| Bracketed paste (`ESC[200~` … `ESC[201~`) | Pasted body becomes composer text; multi-line paste keeps newlines; wide characters preserved; markers never appear as text | `escape_parser.zig:680-681`, `src/ui/input/terminal_action_decoder.zig`, `src/core/input/paste_framing.zig` | `C02-bracketed-paste` | capture+source |
| Mouse wheel / SGR mouse | Wheel scrolls the transcript; SGR mouse reports pointer press/drag/release | `escape_parser.zig:487-517` (`sgrMouseAction`), `:915-916` | — | source |
| Kitty keyboard / CSI-u / modifyOtherKeys | Decodes kitty CSI u, keypad codes, modifyOtherKeys; sends keyboard protocol enable at startup (`\x1b[>4;2m` in tape frame 0) | `escape_parser.zig:186-265` (`kittyUnicodeKeyAction`), `terminal_action_decoder.zig` | tape frame 0 (`G01`) shows mode bytes | capture+source |
| Escape timeout | A lone Esc resolves after FX's escape timeout (30 ms in tests); paste start marker split across reads is held for the paste stall window | `escape_parser.zig`, `src/core/input/paste_framing.zig` | FX corpus C21–C23 (reference corpus), not ours | source |
| `?` | Not a help shortcut: `?` types a `?` into the composer (the welcome row says `/help`) | escape path: plain byte | probe (Gaps note) | capture from probe |

## 5. Composer: edit, paste, multiline, history, external editor

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Wrapping | Long drafts wrap inside the composer at the terminal width with the `┃` rail repeated on each row (`┃ alpha … nu xi` / `┃ omicron …`); rows use one space after the rail | `src/ui/footer/input_presentation.zig` (`measureRawInputGeometry`, `composeVisibleInputRows`), `visual_layout.zig` | `C01` | capture+source |
| Cursor editing | Left/right arrows move within the wrapped draft; inserting `X` before `phi` gives `upsilon Xphi`; cursor column tracked per row | `src/ui/input/visual_layout.zig`, `input_presentation.zig` | `C01` | capture+source |
| Word delete | Ctrl+W removes the word left of the cursor (`upsilon Xphi` → `upsilon phi` with cursor after space) | `shortcuts.zig:22` | `C01` | capture |
| Multiline | Ctrl+J inserts a newline; the composer grows (`┃ second line 世界phi` row); wide characters occupy two cells | `shortcuts.zig:26`, `input_presentation.zig`, `display_width.zig` | `C01` | capture+source |
| Draft clear | Ctrl+C on a non-empty draft clears it and arms `press ctrl+c again to exit`; typing disarms the hint; the next prompt is clean | `app_input_runtime.zig:2973` | `C01` | capture |
| Unicode width | Wide CJK (`世界`) and emoji (`😀`) occupy two cells and never split across rows; pasted wide text wraps whole | `src/core/shared/display_width.zig` | `C01`, `C02` | capture |
| Bracketed paste | Pasting `héllo 世界\nsecond line 😀` fills the composer as two rows `┃ héllo 世界` / `┃ second line 😀`; Enter submits; transcript prompt keeps both rows; no `[200~`/`[201~`/`�` leaks | `escape_parser.zig:680-681`, `paste_framing.zig` | `C02` | capture+source |
| Prompt history recall | Each committed prompt is recorded; Up on empty recalls newest; subsequent Up moves cursor to start, then older entry; Down moves newer; prompts dedupe adjacent equals; history is stored in `~/.fx/history.jsonl` | `src/core/input/composer_history.zig` (`record`, `navigationTarget`), `src/core/session/prompt_history_store.zig`, `prompt_history_provider.zig` | `C03` | capture+source |
| History storage | `~/.fx/history.jsonl` + `history.lock`; history setting `Prompt history off/on` default on | `src/core/session/prompt_history_store.zig`, `settings_menu_presentation.zig` | `G05` shows toggle; probe runs created `history.jsonl` | source |
| External editor | Ctrl+G runs `$VISUAL` else `$EDITOR` on a temp file seeded with the draft; editor writes `edited from editor\nsecond line`; the composer shows `┃ edited from editor` / `┃ second line` (trailing newline removed); Enter submits edited text | `src/core/app/app_lifecycle.zig:1417` (`runExternalEditor`), `native_external_editor.zig`, `app_input_runtime.zig:2338` | `C04-external-editor` | capture+source |
| Editor validation errors | Missing editor → `set VISUAL or EDITOR to use Ctrl+G`; shell operators refused → `VISUAL or EDITOR must name an executable and arguments without shell operators` | `src/main.zig:1765-1766` | — | source |
| Paste placeholders / skill tokens | Large pastes collapse to placeholders in prepared input; `$skill` tokens and image badges have layout units | `src/ui/footer/input_presentation.zig` (`paste_placeholder`, `skill_token`, `image_badge`) | — | source |
| Selection / copy / cut | Selection extends with Shift+arrows; copy/cut actions exist in the composer input model | `input_action.zig:34-70` (`ShortcutAction`), `escape_parser.zig:74-110` | — | source |

## 6. Streaming, Markdown, code, diffs and tool calls

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Streaming activity row | While a reply streams, a row above the statusline: `  Generating (0s) (↑3 ↓4)` (without bullet in first frame; `• Generating (1s) (↑1 ↓2)` with bullet in later frames), elapsed seconds and streaming token counts dim | `src/ui/footer/render_input.zig:1557`, `:1775`, `src/core/output/activity_status.zig` | `S06-streaming-partial`, `T02`, `T03` | capture+source |
| Turn summary row | After a completed turn: `  0s (↑3 ↓5)` (`fg=245`, two-space gutter); with tool calls `  Ran 1 command · 0s (↑2 ↓10)` or `  1 file changed +4 -1 · ran 1 command · 0s (↑8 ↓20)` | `src/ui/transcript/tool_group_projection.zig:8440-8450`, `:15592`, `:18328` | `S01`, `S02`, `M07` | capture+source |
| Markdown heading | `# Heading one` renders as `  Heading one` bold + underline (gutter 2 spaces) | `src/ui/render_engine/markdown_document.zig` | `S01` | capture+source |
| Markdown inline styles | `**bold**` bold; `*italic*` italic; `` `inline` `` `fg=255`; `[link](https://example.com)` `fg=75` + underline + OSC-8 `link=https://example.com` | `markdown_document.zig`, theme `inline_code_open`/`link_style` | `S01` | capture+source |
| Lists | Bullets `  • bullet` (`• ` faint); ordered `    1. first` (`1.` faint, 4-space indent); wrapped continuation aligns under text `    eighty column width` | `markdown_document.zig` | `S01` | capture+source |
| Block quote | `  │ quoted text` (`│ ` faint) | `markdown_document.zig` | `S01` | capture+source |
| Fenced code block | Opening `  ─ zig ───────────` (`fg=245`) with language label, code lines with syntax colors (`const`/`fn`/`void` `fg=252`, `1` `fg=250`), closing `  ─────────────────` (`fg=245`) | `markdown_document.zig`, theme `syntax` slots (`src/core/shared/theme.zig:149-160`) | `S01` | capture+source |
| Reply gutter | Assistant text rows start with two spaces (`  Some bold and …`); prompt rows start `┃ ` in `fg=255` | `src/ui/assistant/user_message_card.zig`, `src/ui/transcript/painter.zig` | all turn captures | capture+source |
| Shell tool row | `● Ran printf ✓` (`●` bold `fg=255`, `Ran ` dim, command summary `fg=252`, ` ✓` dim); a group with several commands shows `● Ran printf, echo ✓`; running state `● Running printf, echo` | `tool_group_projection.zig:2477`, `:3562`, `:12295`; tests at `:15592` | `S02`, `S04`, `M07` | capture+source |
| Edit/write tool rows | `● Edited note.txt +4/-1 · 2 changes` with an OSC-8 link on the path to `file://<workspace>/note.txt`; a multi-edit group renders `● Edited a file, ran a command ✓` with tree rows `├ Edited note.txt +4/-1 · 2 changes` / `└ Ran wc, cat`; write+edit collapsed to `+4/-1 · 2 changes` | `tool_group_projection.zig:7807` (`writes`/`edits`/`changes`), `:8440` | `S02-coding-turn-full-access` | capture+source |
| Read tool row | `● Read <path>` or folded `└ Couldn't read missing.txt · Path not found: missing.txt` | `tool_group_projection.zig:4893`, `:6264-6265` | `S03` | capture+source |
| Failing command row | Exit code shown: `● Ran a command ✗`, child row `├ Exited 3 printf · out-lineerr-line` (stdout/stderr concatenated, clipped); error colour from theme `warning`/`red` slot (`fg=252` in fx_dark) | `tool_group_projection.zig`, `tool_result_display.zig` | `S03-tool-error-and-shell-output` | capture |
| Diffs | `FileChangePreview`/diff rows use `diff_added`/`diff_removed` and word slots plus truecolor markers `#30a46c`/`#e5484d` in fx_dark; approval screen previews use the same diff model | `src/ui/approval_screen.zig`, `src/ui/render_engine/terminal_diff.zig`, theme `.diff_added_style`/markers (`theme.zig:132-137`) | approval row is captured in `S02` edit summary; expanded diff lines not captured (Gaps) | source |
| Folding/collapse | `Collapse tool calls` setting (default `off` in fresh Settings); tool groups fold repeated read/edit results into one summary row `● Ran … ✓` / `● Edited … · N changes` | `settings_menu_presentation.zig`, `tool_group_projection.zig` | `G05` (setting row), `S02` (folded group) | capture+source |
| Streamed partial reply | A partial Markdown reply renders as it arrives (`  First part` with `part` bold); once the stream ends, the summary row replaces the activity row | `pacer.zig`, `assistant_wrap.zig`, `render_engine.zig` | `S06` | capture+source |
| Restored tool history | Resuming (`-c`/`/resume`) a session with tool calls replays each stored call into the same tool-group rows as live turns: `● Edited a file, ran a command ✓` with `├ Edited note.txt +4/-1 · 2 changes` / `└ Ran wc, cat`, a lone `● Read note.txt`, a failed group `● Ran a command ✗` with `├ Exited 3 printf · out-lineerr-line` / `└ Couldn't read missing.txt · Path not found: missing.txt`; restored replies render as Markdown (`**TURN**` → bold `TURN`) and each turn's summary carries its recap and stored duration (`  1 file changed +4 -1 · ran 1 command · 1s (↑8 ↓20)`, `  Ran 1 command · 0s (↑11 ↓15)`); the statusline keeps the session totals (`in23 · ↓35`) with context unknown (`?/256k`) | `resume_projection.zig` (`appendToolStatus`, `appendAssistantText`), `tool_group_projection.zig` (`computeTurnRecap`), `app_session_runtime.zig` (`replayHistoryToSinkIncremental`) | `T13-restored-tool-history` | capture+source |
| Provider error notice | A non-retryable 400 rejection renders `! {"error":"bad request fixture"}` (`! ` bold `fg=252`, body `fg=250`) and `⚠ The provider rejected this request · press Esc` (`fg=252`) | `src/core/recovery/recovery.zig:1091`, `trace_report.zig:6871`, `wait_card.zig:191` | `S07-provider-error` | capture+source |
| Retry row | A 500 reply shows `⚠ Provider error · retrying in 1s (try 2)` and retries; a later successful reply completes with the normal summary | `recovery.zig:982` (`Provider error`), `:1012` (`"{s} · retrying in {s} (try {d})"`) | `S08-retry-recovers` (final state; retry row normalized in T-cases probe) | capture+source |
| Error/recovery status variants | `Offline · retrying in 2s (try 3)`, `Rate limited · retrying`, `Gateway error · retrying`, `Connection lost · retrying`, `Conversation too long · compacting/retrying`, `Waiting for safety review · retrying in 1s (try 2)` | `recovery.zig:982-1030`, `review_retry.zig:199`, `auto_classifier.zig:5732` | none (only `Provider error` captured) | source |

## 7. Permission prompts, approvals, questions

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Default permission mode | Bare interactive FX = `auto`; `/permissions reset` = `ask`; `--ask`/`--auto`/`--full-access`/`--yolo` set the session; `permission_mode` setting accepts `ask|auto|full-access|yolo` (`yolo` older name) | `settings_store.zig`, `types.zig:4163-4190`, `settings_keys.zig:212` | `G01`, `M01`–`M06` | capture+source |
| Ask-mode shell approval panel | Inline panel replaces the composer area under the tool row: `● Running printf, echo`; rule; `  Permission needed · Choose one` with right `Command` tag; `  Would you like to run the following command?`; `  $ # runs in your shell (/bin/zsh)` (normalized to `<SHELL>`; FX picks `/bin/zsh` when present else `/bin/bash`); `    printf hello > approved.txt; echo done`; choices `  ❯ 1. Yes` (selected bold `fg=255`), `    2. Yes, and don't ask again for this exact command`, `    3. No`; rule; hint `1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel` | `src/ui/footer/approval_ui.zig:25`, `:1670`, `:1883`, `:2215`, `src/core/execution/command_environment.zig:279`, `src/core/execution/command_runner.zig:2492` | `S04-approval-shell-ask` | capture+source |
| Approval keys | `1`–`3` choose immediately; ↑↓/Tab move options; Enter confirms selection; Tab amends; Esc cancels; wheel scrolls in the full-screen approval view | `approval_ui.zig:25-30`, `approval_decision.zig` | `S04` | capture+source |
| Approval outcomes on screen | Choosing 1 closes the panel, tool row turns `● Ran printf, echo ✓`, then reply rows and the turn summary appear (`  0s (↑3 ↓10)`), statusline returns to `ask · …` | `approval_ui.zig`, `tool_group_projection.zig` | `S04` | capture |
| Auto mode classifier | Bare/auto mode asks the gateway a `permission_decision` safety review for tool actions; a `clear` decision runs the action with no prompt (`M07` captured: `● Ran printf ✓`, `AUTO_TOOL_DONE`, summary `0s (↑4 ↓10)`); a `caution` with evidence holds it for review; a retry shows `Waiting for safety review · retrying in 1s (try 2)` | `src/core/permissions/auto_classifier.zig:5732`, `permission_gate.zig`, `src/gateway/client.zig` (permission_decision tool) | `M07-auto-classifier-shell` | capture+source |
| Full access | No approval prompt for shell/edit/write/MCP/subagent; statusline note `Full access enabled: fx permission checks disabled` | `permissions.zig:93`, `permission_gate.zig` | `M01`, `M02`, `S02`, `S06`, `T01`–`T04` | capture+source |
| File change review (approval screen) | Write/edit approvals show a full-screen file review: title `Permission needed · Review change` or `Permission needed · Review file`, diff preview with `No content changes`, path shortened `…/external/private.txt`, choices `1. Apply once`, `2. Apply + allow workspace file access for this session`, `3. Don't apply` (or `Reveal once` for external paths); hints `file_approval_screen_hint` | `src/ui/approval_screen.zig:899-901`, `approval_ui.zig:27`, `:2302-2312`, `approval_screen.zig:858` | `S12-approval-file-review` (Review change write + edit review; alt screen + mouse modes); `Review file`/`Reveal once` (external equality disclosure) not captured | capture+source |
| MCP/subagent approval | MCP tool approvals name `mcp docs.search`; choices `1. Allow once`, `2. Allow this MCP tool for this session`, `3. Deny`; subagent asks appear as `Subagent <name> needs permission` | `approval_ui.zig:2048`, `:2210`, `:2292` | none (Gaps) | source |
| Remember/revoke rules | Approval choice 2 remembers a rule for the saved session; `/permissions remember allow\|deny <tool-name> <arguments-json>` and `/permissions revoke <rule-id>` manage rules; `/permissions` panel lists Configured rules, Session grants, Saved rules | `session_commands.zig:41`, `output_contracts.zig:2981`, `session_permission_state.zig` | `G08`, `F05` | capture+source |
| Question panel (`ask_user_question`) | Panel under the prompt: rule; `  Pick one?` (bold); options `    1) Alpha                         first` (selected bold `fg=255`, description `fg=245`), `    2) Beta`, `    3) Other` (freeform option appended automatically); rule; hint `1–3 choose now    ↑↓ options    enter answer    esc cancel` | `src/ui/footer/question_ui.zig:98`, `:542`, `input_presentation.zig:188`, `src/core/agent/question_prompt.zig:59` | `S05-question-tool` | capture+source |
| Question resolution | After choosing 1: transcript shows resolution `  1) Pick one?` / `     Alpha` then reply and summary (`  0s (↑2 ↓10)`); cancelled questions show `▪ Cancelled` | `question_ui.zig:847-900`, `question_resolution.zig` | `S05` | capture+source |
| Question hint variants / freeform | Freeform answers use a text editor in the panel; hint variants include `type answer    ↑↓←→ cursor    shift+↑↓ options    tab questions    enter answer    esc cancel`; `Other` replaces its label with the draft and an inverse cursor, and the batch hint right-aligns `Question N of M` | `input_presentation.zig:188`, `question_freeform_layout.zig` | `S10-question-freeform`, `S11-question-batch` | capture+source |
| Full-screen approval view | A narrow terminal promotes inline approval to the full-screen review with `wheel scroll` in the hint; file reviews always use the full-screen alternate screen with mouse tracking | `approval_ui.zig:27`, `approval_screen.zig`, `app_lifecycle.zig:57-58` | `S12-approval-file-review` (file review modes); narrow inline promotion not captured | capture+source |

## 8. Session lifecycle: steer, cancel, retry, sessions, resume, resize, quit

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| Steering mid-turn | Typing `steer message` and Enter while a reply streams takes it as steering: the text appears as a `┃ steer message` prompt row between the partial reply (`  PARTIAL_STEER`) and the next reply (`  AFTER_STEER_PARTIAL`), the in-flight provider request is superseded and the new request carries the steering, all inside one turn that ends with one summary row | `src/core/agent/worker_runtime.zig:1078-1230` (steering queue), `src/core/agent/runtime/orchestrator.zig:663-790` (`observe_steering_boundary`, `append_steering_guidance`), `src/ui/footer/input_presentation.zig:57` (`composeSteeringMessageRows`) | `T01-steer-mid-turn` | capture+source |
| Esc cancel | First Esc while streaming shows right-side cue `esc again to interrupt` on the statusline row; second Esc cancels: activity row is replaced by `▪ Cancelled · What can fx do differently?` (`▪` `fg=252`, `Cancelled` bold, rest dim) and the statusline returns to mode text | `input_presentation.zig:580`, `tool_group_projection.zig:34`, `:521-523` | `T02-cancel-escape` | capture+source |
| Ctrl+C cancel | One Ctrl+C during a streaming turn cancels immediately (`▪ Cancelled · What can fx do differently?`) and shows `press ctrl+c again to exit`; a second Ctrl+C exits | `app_input_runtime.zig` cancel/exit, `input_presentation.zig:567` | `T03-cancel-ctrl-c` | capture+source |
| Cancel during tool calls | Running shell commands are signalled and others never start; cancelled calls end once, without a checkmark | `tool_group_projection.zig:14414-14504`, session corpus C26/C27 | none (Gaps) | source |
| Retry | Transient 500/offline retries with `⚠ Provider error · retrying in Ns (try K)`; a later successful reply renders normally; backoff grows 1s,2s,...; non-retryable 400 shows `! body` and `⚠ The provider rejected this request · press Esc` | `recovery.zig:982-1030`, `:1091` | `S08-retry-recovers`, `S07-provider-error` | capture+source |
| Continue (`-c`) | `fx -c` resumes the remembered workspace session: opens with `» session resumed: <title>` (system notice), restored transcript rows (`┃ alpha prompt`, `  ALPHA_REPLY`, summary) and restored usage in the statusline (`in5 ↓5`); a session with tool calls restores them as FX's tool-group rows with their ✓/✗ marks, Markdown replies and the per-turn recap (`1 file changed +4 -1 · ran 1 command · 0s (↑8 ↓20)`), and a long restored transcript scrolls the notice off the top; with no remembered pointer FX exits 1: `fx: no remembered session for this workspace; choose one with fx -r or fx --resume <id>` | `src/core/app/app_bootstrap_runtime.zig`, `session_adapter.zig` (`continue`), `session_store.zig:231`, `src/ui/transcript/resume_projection.zig`, `src/ui/transcript/tool_group_projection.zig` | `T05-continue-session`, `T13-restored-tool-history` | capture+source |
| Resume picker | `/resume` lists sessions; Enter on the selected row resumes it with the same `» session resumed: <title>` banner and restored transcript; statusline shows the resumed usage | `resume_menu_presentation.zig`, `session_catalog.zig` | `T06-resume-picker` | capture+source |
| Compact | `/compact` with two committed turns: `• Compacting 0% (0s)` in the transcript, then `» context: Compaction can drop the saved thinking of openai/gpt-5, so the next reply may miss some context. Press Esc to cancel.` and `✓ Context compacted (0s)`; the session log gains a `compacted` record; with one turn it says `No context to compact.` | `src/core/output/activity_status.zig:57-79`, `src/core/compactor/compactor.zig:280`, `src/ui/transcript/*` | `T07-compact-with-context` | capture+source |
| Fork | `/fork` opens the fork menu (`Fork N  Select a prompt to fork before`) listing prompts and `Fork at this exact point`; Enter forks the session (T12, T16: notice, composer prompt, `/resume` rows, fork of a fork); a source with subagents asks `Bring N subagent(s) into the fork?` first (source-only: no capture spawns a child) | `src/ui/footer/fork_menu_presentation.zig`, `src/core/app/app_session_runtime.zig` (`submitForkMenu`), `src/core/session_manager/session.zig` (`openForkWithChildren`) | `T12-fork-enter`, `T16-fork-pinning` | capture+source |
| New session | `/new` clears the transcript, usage and window title back to the idle screen silently; the next prompt creates a new session (`FRESH_REPLY` on the same screen) | `src/core/app/app_session_runtime.zig` (`newSession`), `src/core/session/session_commands.zig` | `T09-new-session` | capture |
| Resize mid-turn | Resizing the pane while a reply streams (80x24 → 140x36) reflows the partial reply text and activity row to the new width; the transcript and footer re-layout with no lost text; a later shrink (to 80x24) reflows the completed reply again | `src/ui/resize_runtime.zig`, `render_engine/frame_layout.zig`, `assistant_wrap.zig` | `T04-resize-mid-turn` | capture+source |
| Resize after turn | A finished Markdown reply reflows from 120x32 to 60x20 and back to 120x32; transcript rows wrap at the new width and the footer follows | `resize_runtime.zig`, `assistant_wrap.zig` | `T10-wide-narrow-reflow` | capture+source |
| Quit via Ctrl+C | On idle, first Ctrl+C shows `press ctrl+c again to exit` on the statusline row; second Ctrl+C exits with status 0 | `app_input_runtime.zig:2973`, `input_presentation.zig:567` | `T11-quit-ctrl-c-restore` | capture+source |
| Terminal restore at exit | After exit, tmux reports `wrap_flag=1`, `cursor_flag=1`, `alternate_on=0`, `mouse_any_flag=0`, `keypad_flag=0`, `keypad_cursor_flag=0`, `insert_flag=0`, `origin_flag=0`, `pane_key_mode=VT10x`; replay modes end with alternate screen/mouse/focus/sync off; stderr empty | `src/ui/terminal/*`, `src/core/workspace/record_tape.zig`, FX corpus `exitAndCheckTerminal` | `T11`, `T02`, `T03` (stored in `expected.json` `terminal`) | capture |
| `/quit` and `/exit` | Exit the interactive shell from the command line; same restore path as Ctrl+C | `src/builtins/commands.zig:1005`, `cli_surface` quit handler | — | source |
| Session storage side effects | Each run writes `~/.fx/sessions/v2/<id>/log.jsonl` (+ `blobs/`, `lock`) with kinds (`session_created`, `set`, `input_accepted`, `turn_started`, `item`, `input_delivered`, `turn_committed`); counts stored in `expected.json` `sessions` | `src/core/session/session_store.zig`, `session_layout.zig` | all turn cases (`expected.json` `sessions`) | capture+source |
| Workspace effects | `S02` edits `note.txt` on disk (content `hello\nfx world\nsecond line\n`); `S04` writes `approved.txt` (`hello`) after approval; `M07` writes `auto.txt` (`auto-classified`); hashes/content in `expected.json` `effects` | tool execution (`file_mutation_execution.zig`, shell) | `S02`, `S04`, `M07` | capture |

## 9. Themes

| Area | FX behaviour | Source ref | Capture case id | Verified |
| --- | --- | --- | --- | --- |
| `theme` setting / `FX_THEME` | `theme` values: `off`, `fx` (default), `light`, `dark`, a shipped theme (`geist`, `breadbin`, `dotmatrix`, `beige`), or a JSON file name under `~/.fx/themes` or an enabled mod; `FX_THEME` beats the setting; project settings ignore `theme` | `src/core/config/settings_keys.zig:228`, `src/core/themes/themes.zig:104-145` (`parseValue`, `activeValue`) | `G07` (picker list, geist, fx) | capture+source |
| `/theme` list | Lists `off`, `fx` (current), shipped themes with descriptions; marks current (`· current`) | `src/core/themes/catalog.zig:126-135`, `src/core/cli/cli_theme.zig` | `G07` | capture+source |
| Default `fx` dark palette (used by every capture) | `divider` `fg=240`, `hint` `fg=255`, `statusline`/`dim` `fg=245`, `tag`/`subtitle`/`system_notice_label` bold `fg=255`, `system_notice_text` `fg=250`, `warning`/`green`/`red`/`diff_added`/`diff_removed` `fg=252`, `approval_button_inactive` `bg=239 fg=255`, `selected_completion` bold `fg=255`, `permission_auto`/`accent` `fg=252`, `user_card_marker` `fg=255`, `user_card_accent` `fg=252`, `inline_code` `fg=255`, `tool_stdout` `fg=245`, `tool_stderr` `fg=252`, `link` `fg=75`, syntax keyword/function/variable/operator `fg=252`, string/number/constant `fg=250`, comment `fg=245`; diff markers truecolor `#30a46c` / `#e5484d` (256-color fallback 71/167) | `src/core/shared/theme.zig:118-160` (`fx_dark`), `withDistinctSlotEscapes` | every capture; style runs in `expected.json` | capture+source |
| Default `fx` light palette | Same slots with light values: statusline `fg=241`, dim `fg=247`, selected bold `fg=235`, permission_auto `fg=238`, link `fg=25`, divider `fg=250`, hint `fg=235`, etc. Selected when the terminal reports light (COLORFGBG light or OSC 11) | `src/core/shared/theme.zig:162-204` (`fx_light`), `theme.zig:643-680` (`noteTerminalMode`) | none (COLORFGBG fixed `15;0` dark) | source |
| `off` theme | Terminal's own colors: SGR 39, `1;39`, 90, 33 etc mapping in `offParams`; no theme background | `src/core/shared/theme.zig:212-240` (`off`, `offParams`) | `G07` lists it | source |
| Shipped `geist` | grays and teal (Geist palette); JSON `src/core/shared/themes/geist-dark.json` / `geist-light.json`: link `#52A8FF`, inline_code `#A1A1A1`, dim `#A1A1A1`, hint `#EDEDED`, divider `#878787`, selected_completion `#0AC7B4` bold, warning `#F2A20D`, green `#62C073`, red `#FF6166`, diff markers `#62C073`/`#FF6166`; `/theme geist` renders `auto` in truecolor `#0ac7b4` and the rest `#a1a1a1` | `src/core/shared/themes/geist-*.json` | `G07-theme-picker-and-switch` | capture+source |
| Shipped `breadbin`, `dotmatrix`, `beige` | 8-bit light blue/lavender; olive greens; cream/brown/olive; dark and light JSON files in `src/core/shared/themes/` | `src/core/shared/themes/{breadbin,dotmatrix,beige}-{dark,light}.json`, `catalog.zig` | `G07` lists them | capture+source |
| Custom theme files | `~/.fx/themes/<name>.json` and enabled mods; schema at `fx theme schema`; unknown keys load and are listed by `fx theme check`; reserved names `off/fx/light/dark` refused; `type: dark/light`, `background`, `colors` slots as `#rgb`/`#rrggbb` or `{fg, bg, bold, italic}`, `syntax` slots or `false`; a file named after a shipped theme replaces it; a broken file reports its path and first parse error | `src/core/themes/source.zig`, `src/core/themes/catalog.zig`, `src/core/shared/theme.zig` (`parseNative`, `parseSlotSpec`), `src/core/themes/schema.zig` | `G12-theme-from-file` | capture+source |
| Theme colours in styles | `fx replay --cells` emits indexed SGR colours as numbers (`fg=245`) and truecolor as `#rrggbb`; attributes `bold`, `faint`, `italic`, `underline`, `inverse`, `strikethrough`, `link` | `src/core/cli/cli_replay.zig:378-400` (`writeRun`) | all captures; `expected.json` runs | capture+source |
| Theme switch effect | `/theme geist` persists the setting, re-renders footer/transcript with the new palette and shows `theme: geist`; `/theme fx` restores the default palette and shows `theme: fx` | `src/core/app/app_render_runtime.zig` (`applyThemeSetting`), `src/core/themes/themes.zig` | `G07-theme-picker-and-switch` | capture+source |

## Shared terminal engine

`fx replay <tape> --cells` is FX's own VT engine
(`src/core/terminal/engine.zig`) driven by the tape reader
(`src/core/workspace/record_tape.zig`). The comparison lane can decode XFX's
output with the SAME engine by writing an `FXTP\x01` tape whose stdout records
are the bytes XFX wrote (and resize records are the test's resizes) and running
`fx replay <synth.fxtape> --cells`.

**Experiment (proved 2027-01-01 on this host):**
`dev/parity/fxtape.py encode` wrote a three-frame tape (10x3): stdout
`\x1b[1;1Hhello \x1b[38;5;196mred\x1b[0m`, a resize frame to 12x4
(`0c 00 04 00`), and stdout `\x1b[2;1Hafter resize \x1b[1;4mbold-under\x1b[0m`.
`~/.local/bin/fx replay synth.fxtape --cells` printed a 12x4 screen:
`hello red` with run `{col:6,width:3,text:"red",fg:196}` and `after resize` on
row 1, ` bold-under` on row 2 with `{col:1,width:10,bold:true,underline:true}`,
cursor `{row:2,col:11,visible:true}`, modes
`{alternate_screen:false,autowrap:true,bracketed_paste:false,...}`. The resize
frame was applied to the grid. `fx replay ... --json` printed the same frames
as metadata (`frame_count:3`, `resize_count:1`, `stdout_bytes:69`), and
`fxtape.py info` decoded the header (`cols:10, rows:3, version:"corpus"`).

**Tape format notes** (from `record_tape.zig` and `cli_replay.zig`):

| Part | Layout |
| --- | --- |
| Header | 5-byte magic `FXTP\x01`, `u16 LE cols`, `u16 LE rows`, `i64 LE epoch_ms`, `u8 version_len`, `version_len` bytes of version text (the parser gives `version` back as a string; `version_len` is the byte count, clamped at 255 when FX writes a longer one, and the writer keeps the full tail) |
| Frame | `i32 LE delta_ms`, `u8 kind`, `u32 LE payload_len`, payload |
| Kinds | 1 stdout (fed to the grid), 2 stdin (ignored), 3 resize (`u16 LE cols, u16 LE rows`, payload shorter than 4 ignored), 4 sigint (ignored), 5 marker (payload collected, ignored by terminal), unknown kinds ignored |
| Replay output (`--cells`) | One JSON line: `{"cols","rows","cursor":{"row","col","visible"},"modes":{"alternate_screen","autowrap","bracketed_paste","mouse_tracking","focus_tracking","application_cursor_keys","keyboard_protocol","synchronized_updates"},"lines":[{"text","runs":[{"col","width","text","fg"?,"bg"?,"bold"?,"faint"?,"italic"?,"underline"?,"inverse"?,"strikethrough"?,"link"?}]}]}`; rows/cols 0-based, `col`/`width` in cells (wide characters take 2), runs only cover cells with a style or link, `fg`/`bg` are a 256-color index number or a `"#rrggbb"` string |
| Other flags | `--json` (frame metadata only, incompatible with `--cells`), `--frames` (each frame's snapshot as ANSI text, incompatible with `--cells`), `--frames-dir <path>` (writes `frames/NNNN.json` and `NNNN.grid.txt` plus `manifest.json`), `--golden <path>` (writes the final snapshot/cells to a file), truncated final frame is ignored with a stderr note |
| Limits | grid bounded at 262144 cells and at most 65534 rows/columns; CSI parameter/intermediate overflow, oversized synchronized updates and invalid sizes refuse the replay with an error |

**Tools**: `dev/parity/fxtape.py` (`info`, `decode`, `slice TAPE N -o OUT`,
`encode OUT --cols C --rows R --version V --frames JSONL`, `stdout TAPE`) writes
and slices these tapes from Python or shell; the capture driver uses the same
format in TypeScript. `fx replay` ships in the FX binary, so the comparison lane
needs no second VT implementation; the remaining caveat is that a synthetic
tape must be replayed with the same FX build whose engine produced the
reference cells (`tests/fx-parity/manifest.json` records the binary sha256 and
build revision).

## Session storage and FX v1 fixture mapping

**Storage formats.** FX 0.0.21 writes sessions under
`~/.fx/sessions/v2/<id>/log.jsonl` with `blobs/` and `lock` siblings
(`src/core/session/session_layout.zig`, `session_store.zig`). Its journal
records are `{v:1, seq, ts, kind, crc}` with kinds `session_created`, `set`
(`prefs`, `permissions`, `language`), `input_accepted`, `turn_started`,
`item` (types `user`, `toolbox_menu`, `sent_rules`, `assistant`, tool calls
and results, …), `input_delivered`, `turn_committed` — an item/event log with
per-record `crc`. Session ids are 12-character URL-safe ids (for example `rtXn8_Z6_NNt`, `1iZ_PIb-tzxD`).

XFX writes `sessions/v2/<id>/log.jsonl` (plus optional sealed
`segments/NNNNNN.jsonl`) in a different v1 journal format
([journal.md](journal.md)): records `{v:1, seq, ts, kind, turn, messages}`
with kinds `session_created`, `turn_pending`, `effect_pending`,
`turn_interrupted`, `turn_committed`, `turn_compacted`; ids are 32-hex;
the active segment is bounded at 524288 bytes and sealed segments are
validated on read. Both live under a `sessions/v2/<id>/` root, but the record
schemas, ids, segment rules and retention differ, so FX session files are not
readable by XFX and vice versa; equivalent histories must be recreated through
each program's session interface (FX captures: continue/resume/`/resume` from
FX-written or converted v1 sessions; XFX: `tui --resume`, `ask --resume`,
`/resume` after writing its own journal).

**FX v1 fixtures** (`tests/fixtures/v1-sessions/manifest.json` at `aa1d57ed`):
v0.0.14 sessions in `~/.fx/sessions/<12-char id>/` with `session.json`
(`schema_version: 4`), `events.jsonl` (`schema_version: 3`, records
`{schema_version, seq, timestamp_ms, event:{user|assistant|turn_completed|...}}`),
`permissions.json` (`schema_version: 2` rules), plus side folders (`images/`,
`terminal/`, `subagent/`, `logs/`, `history-cache.bin`, `owner.live`). All
fixtures use workspace `/private/tmp/fx-v1-fixtures/workspace` and model
`spacexai/grok-4.7`. Families and their mapping to capture cases:

| Fixture family | Sessions (ids) | What it holds | Capture case | How an equivalent XFX history is recreated |
| --- | --- | --- | --- | --- |
| `plain` | `cb1PK0RGxCmY`, `ipnFQgSw1AoO`, `dnWzuZBsSKm5` (3 roots, one turn each) | Three single-turn conversations with distinct prompts/titles (`CONV_FIRST 1..3`) | `F01-v1-plain-resume` (copied 3; `/resume` lists `Sessions 3`, `CONV_FIRST 3/2/1`, candidate resume shows `CONV_FIRST 3` and answer) | Create three XFX sessions with `tui --resume`/fresh prompts or `ask` in the same workspace; `/resume` lists them newest first |
| `cancelled` | `IerT7Kltrcr8` | A finished turn then a turn cancelled while a reply streamed (`CONV_MORE` cancelled event) | `F02-v1-cancelled-resume` (restored screen shows `┃ CONV_MORE`, partial reply, `▪ Cancelled · What can fx do differently?`) | Start a second turn in XFX against a held scripted reply and press Esc/Esc (or Ctrl+C) so a `turn_interrupted` record is committed; `tui --resume` restores it |
| `family` | `7hLXblLzOjbv` root + child sessions `dvAUvp8xcGs3`, `CnPJVDFTOape` (`subagent/`) | Root with two turns delegating to two subagent children with their own logs | none captured (Gaps) | XFX subagent tool turns write child sessions through the same store; resume root with `tui --resume` and list children via `/sessions`/observation |
| `image` | `arwP9DL8vAJq` | Prompt with one attached PNG (`images/image-1-….bin`, vision tool call) | `F06-v1-image-history` (`-r arwP9DL8vAJq`; restored `┃ CONV_FIRST look`, `● Couldn't inspect images ✗`, answer) | Attach an image in an XFX turn (`tui` image attach / `ask --image` if present); XFX image storage differs (settings/image blobs) — the visual transcript prompt marks the image badge |
| `remembered` | `rtXn8_Z6_NNt`, `eUKLM4jhvCEZ` + `continue/<hash>` → `rtXn8_Z6_NNt` | Two sessions plus the `-c` pointer for the workspace | `F04-v1-remembered-resume` | XFX `tui -c`/`ask --resume last` selects the workspace's latest committed session (no separate pointer file; XFX derives from log) |
| `empty` | `FzuGY45exSVO` (`owner.live`, empty log) | Pending/empty session with no committed turn | none captured (Gaps) | XFX session dir with only an identity/empty log (or pending journal) — resume refuses pending/unusable; `/sessions` lists committed only |
| `rules` | `DgckAHRFSHfz` + `continue/<hash>` | Saved permission rules in `permissions.json` | `F05-v1-rules-permissions` | XFX `/permissions remember allow <tool> <args>` writes session grants; `/permissions` panel lists rules; XFX has no `permissions.json` file, rules live in the session journal |
| `acp` | `I_hlCQa-PcYV` | Session created by an ACP client | none captured (Gaps) | XFX `acp` `session/prompt`, then `session/resume` or `tui --resume` on the same journal |
| `terminal` | `NGasEM_htwlS` (`terminal/proofs`, `terminal/state`) | Sessions with terminal-managed command proofs/logs | none captured (Gaps) | XFX shell tool results live in committed `messages`; recreate a shell tool turn with `tui` full-access or `ask` |
| `unfinished` | `ckpGrV2Zj6ZA` (`owner.live`, logs) | Turn left pending by a crash | `F03-v1-unfinished-resume` (`-r ckpGrV2Zj6ZA`; restored `┃ CONV_STALL`, `CONV_PARTIAL_REPLY`, `✗ Failed`) | XFX: kill the TUI mid-turn (pending journal) then resume with `tui --resume` (recovery) or `acp session/resume` (appends `turn_interrupted`); headless resume refuses pending |
| `side` | `SaeSsHA48SP6` (`logs/commands/`) | Side command log directory | none captured (Gaps) | XFX command outputs/handles live in journal messages and result stores; no side directory |
| `many-images` | `hrxGxCPw3U2p` | One prompt with 20 images (needs vision model) | none captured (Gaps) | XFX attach loop in one prompt; same difference as `image` |

Captures `F01`–`F07` copy the fixture into a disposable `FX_HOME` with
`workspace_root` rewritten to the run's workspace and the `continue` pointer
re-keyed to `sha256(workspace)` (`dev/parity/fixtures.ts`), matching FX's own
`copyV1Fixture` helper; FX 0.0.21 converts the v1 fixture on open and the
captured screens are the converted histories. The frozen expectations record
the FX conversion; XFX recreates the same histories in its own format, and a
later differential comparison checks the rendered result, not the file bytes.

## Gaps and recorded blockers

- **FX provider setting**: with `settings.json` `{}` and no provider flag,
  FX 0.0.21 exits 1 (`FleetProviderUnavailable`). The capture settings are
  `{"provider":"gateway"}`. FX's `real-path-corpus/lib/run.ts` writes `{}` and
  would hit this on this binary unless a provider setting/env is present.
- **Not captured** (source-read only): `/provider`, `/effort` with levels
  (the no-levels statusline note `effort: openai/gpt-5 has no levels to choose
  from` was seen in a probe, not frozen), `/usage`, `/allowlist`, `/workspace`,
  `/hook`, `/mods`, `/image(s)`, `/paste`, `/login`, `/logout`, `/credits`,
  `/trace`, `/sandbox`, `/shell`, the `Review file` / `Reveal once` external
  equality-disclosure review and its expanded diff variants, MCP/subagent approvals, the retry row at
  a checkpoint (only the recovered final state is frozen; the countdown/try
  token is normalized in `expect.ts`), full transcript screen (`Ctrl+O`
  alternate screen with timestamps; a probe shows its timestamped
  system/provider/tool diagnostic rows), `Ctrl+P`/`Ctrl+T`/`Ctrl+X`, mouse
  wheel, `light`/`off` palettes, `?` as a literal character (probe only).
- **FX binary vs source revision**: captures come from FX 0.0.21 built at
  `aa4dc93ca90a`; the source inventory cites `aa1d57ed` whose product diff is
  outside the TUI (listed above).
- **FX on Linux**: this capture ran on macOS arm64 because the operator's
  reference binary is macOS arm64. On Linux the same `dev/parity/capture.ts`
  runs against a Linux FX 0.0.21 build (same CLI/env/tape format);
  FX's `tests/e2e/real-path-corpus/run.ts` is Linux-only by design. The only
  host-specific values recorded are the user shell path in the approval
  panel (`<SHELL>` normalization), the `/resume` age token (`now`), and the
  disposable run root (`<RUN>`/`<RUNS>`/`<RUN_LEAF>` etc.); `manifest.json`
  records the host, tmux version, binary sha256 and build revision.
