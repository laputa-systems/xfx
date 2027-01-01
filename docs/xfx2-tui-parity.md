# FX TUI parity: screen model, terminal state and composer (XFX-2)

This describes the renderer and composer that replace XFX's first full-screen
TUI (`src/tui/`), matching the FX 0.0.21 terminal surface captured in
`tests/fx-parity/` ([xfx2-fx-capture.md](xfx2-fx-capture.md),
[xfx2-fx-inventory.md](xfx2-fx-inventory.md)) and compared cell by cell by
`dev/parity/compare.ts` ([xfx2-parity-compare.md](xfx2-parity-compare.md)).
The frozen FX cells are the specification; every rule below is stated with the
FX source it comes from.

## Terminal state

FX runs on the **main screen** (never the alternate screen), with autowrap
off, bracketed paste and paste events on, and the kitty keyboard protocol
enabled through modifyOtherKeys:

| Phase | Sequence (bytes) | Source |
| --- | --- | --- |
| Start | `ESC[>4;2m ESC[>1u ESC[?2004h ESC[?5522h ESC[?7l` then `ESC[?25l` | `src/ui/terminal/terminal.zig` `interactive_mode_enable_sequence`; G01 tape frame 1 |
| Frame | `ESC[?25l ESC[2J`, then per row `ESC[{row};1H` + SGR runs, then `ESC[{row};{col}H`, then `ESC[?25h` (only when the cursor is visible) | cells compared per checkpoint |
| Handoff (Ctrl+G) | the exit sequence, then raw mode restored; on return raw mode and the start sequence again | C04 |
| Exit | `ESC[?2031l ESC[?2026l ESC[?1000l ESC[?1002l ESC[?1004l ESC[?1006l ESC[?1l ESC> ESC[4l ESC[?6l ESC[?2004l OSC 110 ST OSC 111 ST OSC 7501;state=clear ST ESC[?5522l ESC[<u ESC[>4;0m OSC 0; ST ESC[?7h ESC[0m` | T11 tape frames 24–25; `app_lifecycle.zig:1862` |

The final `ESC[?6l` resets origin mode, which homes the cursor in FX's
terminal engine (T11's final cursor is 0,0); `ESC[<u` clears the kitty
keyboard protocol and `ESC[?2004l` clears bracketed paste, so the replayed
final modes equal FX's. The last frame is not cleared: the exited screen is
the last painted screen. Raw mode is entered before the start sequence and
restored after the exit sequence.

FX writes its trailing `ESC[?7h ESC[0m` after its own recorder stops
(`FX_RECORD`), so the frozen FX tape omits it while FX's live tmux state
reports `wrap_flag=1` after exit. XFX's stdout is recorded by the pane, so
the replayed final screen of an XFX tape shows `autowrap: true` where the
frozen FX tape shows `false`; the live tmux restored modes match FX.

## Screen model

`src/tui/style.xsh` — styled rows. `Style` carries `fg`, `bg`, `bold`,
`faint`, `italic`, `underline` and `reverse` (256-colour indices);
`Row = List[Span]`; word wrap, cell-accurate clipping, SGR encoding
(`ESC[0;...m` … `ESC[0m`) and cell widths through the standard `tui` module's
`cell_width` (Unicode width; CJK and emoji take two cells, `𝒇` one).

`src/tui/screen.xsh` — the pure screen state. Transcript entries are semantic
(`Prompt`, `Reply`, `ToolStart`, `ToolEnd`, `Summary(seconds, inputs, outputs)`,
`Notice`, `Failure`, and the session-history rows `SystemLine(label, text)` for
`» label: text`, `InfoLine(text)` for a dim line at column 0, `CancelLine(text)`
for `▪ Cancelled · <text>`, `FailedLine(text)` for `✗ <text>`, `SuccessLine(text)`
for `✓ <text>` and `ToolLine(text)` for `● <text>`) and rendered at paint time,
so a resize re-wraps the whole transcript (T10, T04). `welcome` is false on a
resumed screen, whose history replaces the welcome header. `Usage` holds the
session totals (`inputs`, `outputs`) and the provider input tokens this run has
used as context (`context`); `note` is the transient right-hand statusline note,
`permission` a pending tool request. `prompt_tokens` is FX's `StreamingEstimator`
(`src/core/shared/token_estimate.zig`): each whitespace-delimited span costs
`ceil(bytes / 4)`, which is the `↑N` of the turn summary row.

`src/tui/view.xsh` — frame composition: welcome header, transcript blocks,
composer, statusline and cursor. `compose` returns a `Frame` (rows + cursor);
it never paints.

`src/tui/term.xsh` — raw mode, window size, the sequences above, frame
encoding and the input read primitive (`read`), which retains incomplete
escape sequences and incomplete UTF-8 characters across reads.

## Layout

Row numbers are 0-based; rules from `src/ui/footer/paint_plan.zig`
(`composeFooterFrame`), `src/ui/render_engine/footer_layout.zig`
(`resolve`) and `src/ui/render_engine/transcript_blocks.zig`
(`footerBoundaryGapRowsForTail`):

- **Row 0** is the welcome header `𝒇x v0.0.21 · Run /help for commands`:
  `𝒇x` bold in the terminal's own colour, the rest `fg=245`
  (`render.zig:339` `welcomeMessage`), followed by a blank row.
- **Transcript blocks** follow at row 2, separated by exactly one blank row.
  Prompt rows are `┃` (`fg=255`) + space + the prompt text **bold**, wrapped
  at `cols - 2`; reply rows are a two-space gutter + the text wrapped at
  `cols - 2`; the turn summary row is `  0s (↑2 ↓5)` in `fg=245`; notices and
  failures are two-space gutter rows. Inline `**bold**` in a reply becomes a
  bold run (paired markers only; unclosed `**` stays literal).
- **Footer band** directly follows the transcript plus its tail gap: the
  composer rows, a blank divider row, and the statusline row. The tail gap is
  one blank row unless the last block is a prompt (or there is none) — so the
  idle screen is welcome, blank, `┃` at row 2, blank, statusline at row 4, and
  a turn adds prompt, reply and summary blocks above it. The footer moves down
  as the transcript grows; when the transcript plus footer exceeds the screen
  the footer stays on the last rows and the transcript scrolls above it.
- **Composer**: `┃` in `fg=255` at column 0, a space, then the draft text from
  column 2 on each visual row. An empty visual row shows only `┃`. The draft
  wraps at `cols - 2` by words within each logical line (Ctrl+J newlines),
  wide characters take two cells, and a word wider than the row breaks at the
  cell limit. Trailing spaces on a logical line stay in the input.
- **Cursor** is the terminal's own cursor: visible at the composer cell after
  the character before the cursor (row 2, col 2 when empty), hidden when a
  surface hides the composer.

## Statusline

`view.statusline` composes FX's statusline row (`render.zig`
`buildHintLine` / `buildSessionStatusLine`, `input_presentation.zig`
`composeHintRow` / `layoutHintRow`):

- Mode label leads: `ask` in `fg=245`, `auto` and `full access` in `fg=252`,
  then ` · ` + the compact model label (`openai/gpt-5` → `gpt-5`, Claude ids
  as `opus 4-7`) in `fg=245`, and the effort label when the model metadata
  declares reasoning effort levels and the effort is not `low`.
- Context: `{used/1000}k/{total/1000}k {pct}%` after a turn's provider inputs
  are known, `?/{total/1000}k` while `context_used` is 0 and
  `model_metadata.context_window` is set (`?/256k`).
- `CH?` when session usage input tokens are known and no cache-hit ratio is
  reported; `auto80%` (FX's default auto-compaction percent); then
  `in{N} · ↓{M} · cost?` from the session's usage totals.
- Right side, placed at `width - right_width` and fitting the left side first:
  the full-access danger note `Full access enabled: fx permission checks
  disabled` in `fg=252` (wins over a note; kept at `width >= 50`, cutting the
  left text with `…` when it does not fit — e.g. `full access · gpt-5 ·
  0k/256…` at 80 columns), otherwise the transient right-aligned note
  (`permissions: mode set to ask`, `permissions: permissions reset to ask,
  session grants cleared`, …) in `fg=245`, dropped whole when it would cut
  the model line below eight columns.
- Metric segments (`?/Nk`, `CH?`, `auto80%`, `in`, `↓`, `cost?`) are only
  appended when they fit the limit; the mode/model/context segments are
  appended first and the row is cut with `…` if they exceed it.
- While a permission prompt is pending the statusline shows
  `allow <key>[ <path>]? [y/n]` in `fg=252`; while the exit cue is armed it
  shows `press ctrl+c again to exit` in `fg=245` and nothing else.

`/permissions` with an argument changes mode and sets the transient note
instead of adding a transcript row, matching M05: `full access` shows the
danger note, `ask` and `auto` show `permissions: mode set to <label>`, and
`reset` shows `permissions: permissions reset to ask, session grants cleared`
(`mode` becomes `ask`). The bare `/permissions` panel and the `/help`,
`/settings`, `/model`, `/theme`, `/agents`, `/skills`, `/mcp`, `/rename`,
`/fork`, `/resume` picker, `/status` and `/compact` overlays are not part of
this lane (see "What remains").

## Composer

`src/tui/input.xsh` (`Composer = {text, cursor, history, position, draft}`) is
multiline: `text` holds the whole draft, `cursor` is a character index.

- `\r` (Enter) submits; `\n` (Ctrl+J) inserts a newline in the draft
  (`shortcuts.zig:26`). Bracketed paste keeps newlines (carriage returns
  normalized to `\n`) and wide characters; the paste markers never appear in
  the draft. A draft submitted as a prompt renders its newlines as separate
  `┃` rows and is sent to the model with them.
- Editing: Left/Right/Home/End (Home/End are logical-line bounds in a
  multiline draft), Backspace/Delete, Ctrl+U (`clear_line`, to the line start),
  Ctrl+K (`kill_line`, to the line end), Ctrl+W (`back_word`: whitespace-
  delimited word left). Ctrl+C on a non-empty draft clears the whole draft and
  arms the exit cue; typing disarms it.
- History: each submitted non-empty prompt is recorded (adjacent duplicates
  dropped). Up on a one-row draft recalls the newest prompt with the cursor at
  its end; the next Up moves the cursor to the draft start with the text
  unchanged; the next Up recalls the older prompt; Down goes newer and then
  restores the saved draft (C03, `composer_history.zig` `navigationTarget`).
  Up/Down in a draft that occupies several visual rows move between rows
  instead; Up at the top row enters history.
- External editor (Ctrl+G): with a plain draft (not browsing history) the TUI
  restores the terminal, runs `VISUAL`/`EDITOR` over a 0600 temp file seeded
  with the draft, re-enters the screen, and replaces the draft with the
  edited text (trailing newline dropped), cursor at its end; the text may be
  multiline (C04).
- Ctrl+C and exit: on an idle or empty composer the first Ctrl+C arms the
  exit cue (`press ctrl+c again to exit`); a second Ctrl+C exits with status
  0 and restores the terminal. Esc dismisses the armed cue. During a turn
  Ctrl+C cancels the turn and arms the cue (C01, T11; `app_input_runtime.zig`
  `ctrl_c_exit_hint_armed`).
- Input reads retain pending state across reads: incomplete escape sequences
  and incomplete UTF-8 characters (2-, 3- and 4-byte sequences, including a
  four-byte emoji split 2+2 or 1+3) are held in `input.Incomplete` and
  reassembled, so a 2-byte read boundary inside a multibyte character does not
  drop input (the C01/C02 `bytes` split defect).
- Kitty keyboard protocol CSI-u keys (`ESC[13u`, `ESC[9;2u`, `ESC[127u`, …)
  are decoded alongside the legacy CSI/SS3 sequences.

## What the comparison covers now

`dev/parity/compare.ts --check --only` on the lane's cases:

| Case | Result before | Result after |
| --- | --- | --- |
| G01-boot-idle-80x24, G02-boot-idle-160x40 | DIFF | PASS |
| M01-full-access-idle, M02-yolo-alias-idle, M03-ask-idle, M04-auto-idle | DIFF | PASS |
| M05-permissions-switching (5), M06-shift-tab-mode-cycle (4) | DIFF | PASS |
| C01-compose-wrap-edit-multiline (6 checkpoints) | 4 DIFF checkpoints, MISSING at `cleared` | every layout checkpoint PASS; `submitted` + final differ only at `in5` vs `in3` |
| C02-bracketed-paste (2) | DIFF (+`bytes` split failure) | `pasted` PASS; `answered` differs only at `in5` vs `in3`; all four chunkings (whole/half/chars/bytes) decode identically |
| C03-prompt-history-recall (6) | DIFF (6) | every checkpoint differs only at `in5` vs `in3` |
| C04-external-editor (2) | DIFF (2) | `editor-returned` PASS; `submitted` differs only at `in5` vs `in3` |
| T10-wide-narrow-reflow (3) | MISSING (wrapped line clipped) | all three widths reflow exactly; differs only at `in5` vs `in3` |
| T11-quit-ctrl-c-restore (2 + final + terminal) | MISSING (exit on first Ctrl+C) | `exit-armed` PASS, exit status 0, restored tmux modes match FX; `turn-done` differs only at `in5` vs `in3`, and the replayed final screen shows `autowrap: true` where FX's tape shows `false` (see "Terminal state") |

The `in5`/`in3` difference was FX's session title-generation request: for a new
session FX asks the model once for a title (`session_title_generation.zig`; the
fake gateway answers `finishOnly` with 2 input tokens and no text) and its
session usage totals include those 2 input tokens (`in5` = 3 from the turn + 2
from the title request; two turns give `in8`). XFX now makes the same one-off
request after the first committed turn (`src/tui/title.xsh`), accounts its
usage in `sessions/v2/<id>/title.json` and the session totals, so C01–C04, T10
and T11 report `in5`/`in8` like FX.

## Overlays, pickers and info panels

`src/tui/overlay.xsh` composes the footer panel FX draws between its two
dividers (`─` × width, `fg=240`), with the composer row above and a hint row
below; the info panels hide the composer and the cursor. `view.compose` takes an
optional `overlay.Activation` (the open `overlay.State` and an
`overlay.Context` with the runtime values) and the palette from
`view.Chrome.theme`; `src/tui/commands.xsh` owns the catalogs and the command
classification.

- **Slash completion** (G03): typing `/` opens FX's inline menu under the
  composer: divider, `commands` title, a blank row, up to five rows of
  `  /help         show available slash commands                        General`
  (name/description/category columns sized over every match and shrunk as
  `menu_frame.fitColumns`: gap 6→2, then the flex description clips and the
  category column drops below 16 cells), the selected row in bold `fg=255`, the
  others `fg=245`, `  ↓ N more` when items follow, divider, hint `↑↓ navigate
  enter use     esc close`. Esc closes the menu and keeps the typed text.
- **/theme argument list** (G07): `/theme` plus Enter keeps `/theme ` in the
  composer and lists the six themes under the argument column (col 9,
  description col 20) with `· current` on the active one; the hint row is the
  statusline. `/theme geist` and `/theme fx` apply the palette (truecolor slots
  from FX's shipped `*-dark.json` themes); the right-hand note reads `theme:
  <name>`.
- **/help** (G04): `Commands N  [All]  General  Session  …` header packed with
  `…` when it overflows, rows `  /help           show available slash commands`
  with the description column at the widest command plus four, Tab cycles the
  category tabs, Esc closes.
- **/settings** (G05): `Settings 15  [All]  Interface  Agent  Notifications
  Advanced`, the 15 rows with their options and the current one bold (values at
  the widest label plus four), hint `↑↓ navigate     tab category     ←→ change
  esc close`.
- **/model** (G06): `models   < All >`, the configured model row, blank,
  `  Provider catalog: models from profile settings.`.
- **/agents**, **/skills**, **/mcp** (G08): `  Agents 1` with the local
  `main  new session  idle  gpt-5` row; `skills   < All >` with `  no skills.` /
  `  add one to ~/.fx/skills.`; `MCP servers` with `  no MCP servers.` /
  `  add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.`.
- **/permissions** (G08, F05): info panel `Permissions` with `Mode`,
  `Configured rules`, `Session grants`, `Saved rules` (each saved rule as a
  `• <n> <decision> <identity>` line under the value column) and the `Change
  mode`, `Remember`, `Revoke` hints; cursor hidden.
- **/status** (F07): `Status` with `Session`, `Model`, `Auth`, `Permissions`,
  `Workspace` (path wrapped at the value column, behind the last `/`), `Turns`,
  `Session grants`, `Step limit`, `Build` (omitted when the build has no
  revision).
- **/resume** (T06, F01, G09): `Sessions N  [Current workspace]  All
  workspaces`, rows `<title>    <workspace> · <age> · <N> turn`, `  No sessions
  found.` when empty; Tab switches scope, Enter resumes.
- **/fork** (T08): `Fork N  Select a prompt to fork before`, numbered prompt
  rows, blank, `     Fork at this exact point` (selected by default).

## Slash commands

`src/tui/commands.xsh` mirrors FX's registry (`src/builtins/commands.zig`
`slash_specs_src`) minus the six fleet-excluded commands (`/login`, `/logout`,
`/usage`, `/credits`, `/sandbox`, `/ultrafast`) and the two hidden ones
(`/mods`, `/monitor`): 37 visible commands with their descriptions, categories
and argument flag. Enter on a line starting with `/` never submits a prompt: it
classifies the line and runs the command, or shows `» command: Unknown command.
Try /help.`. Implemented: `/help`, `/settings`, `/model`, `/theme`, `/agents`,
`/skills`, `/mcp`, `/permissions [ask|auto|full-access|reset]`, `/status`,
`/resume [number|id]`, `/fork`, `/compact`, `/new`, `/rename [title]`,
`/version`, `/clear`, `/reset`, `/quit` (`/exit`). Notices follow FX's wording
(`permissions: mode set to …`, `theme: …`, `nothing to fork yet`, `nothing to
name yet: send a message first`, `No context to compact.`, `» context:
Compaction can drop the saved thinking of <model>, so the next reply may miss
some context. Press Esc to cancel.` and `✓ Context compacted (0s)`). `/compact`
runs the compaction without adding its tokens to the shown session totals and
forgets the context size (`?/256k`) until the next turn. `/new` resets the
transcript, usage and title silently; the next prompt starts a new session.

## Session titles, `-c`, resume and FX v1 fixtures

- **Title generation** (`src/tui/title.xsh`): a new session asks the model once
  for a title after its first committed turn — the title instructions as the
  system message, the first prompt as the user message, no tools, same route and
  model (`src/core/session/session_title_generation.zig`). Its usage (2 input
  tokens against the parity gateway) joins the session totals (statusline
  `in5`), the sanitized title (or the derived first line when the reply is
  empty) is stored in `sessions/v2/<id>/title.json`, and `store.committed` adds
  that record's tokens.
- **`-c` / `--continue`** and **`--resume <id>`** (`tui_options_schema`): `-c`
  resumes the workspace's `continue/<sha256(workspace)>` remembered session when
  FX's `~/.fx/continue` pointer exists, else the newest committed session of the
  workspace (XFX `sessions/v2` or an FX v1 fixture).
- **Restored screens** (`store.turns_of`, `restored_entries`): a resumed screen
  has no welcome header; it starts with `» session resumed: <title>` and one
  block per turn: `┃ prompt` (bold), reply, blank, summary `  0s (↑estimated
  ↓outputs)`, and `▪ Cancelled · What can fx do differently?` or `✗ Failed` for
  an interrupted turn. The summary's `↑` is FX's prompt token estimate and `↓`
  the turn's provider output tokens; a restored session's context size is
  unknown (`?/256k`) until its next turn.
- **FX v1 fixtures** (`src/tui/fixtures.xsh`): `<home>/sessions/<id>/` with
  `session.json` (schema 4), `events.jsonl` (schema 3), `permissions.json` and
  `recovery.json`. The `/resume` picker and `-c` read them; resuming shows the
  converted transcript FX 0.0.21 shows (a context checkpoint hides the turns it
  summarized; an interrupted turn shows its partial text and `▪ Cancelled` /
  `✗ Failed`; a recovered unfinished turn comes from `recovery.json`'s
  checkpoint; a failed `vision` tool call is `● Couldn't inspect images ✗`;
  saved rules appear in /permissions) and imports the committed turns into a
  fresh XFX v2 session so later prompts continue from a real XFX journal.

## What remains

- **Overlays and pickers** (next lane): slash completion under the composer,
  `/help`, `/settings`, `/model`, `/theme`, `/agents`, `/skills`, `/mcp`
  panels, `/permissions` info panel, `/status`, `/resume` and `/fork` menus,
  the hint-row variants for each surface, the top divider when the composer is
  hidden, and cursor hiding on panels. `view.compose` already takes the
  screen's entries, note, permission and exit cue as the only inputs and
  returns rows + cursor, so overlays add footer rows between the composer and
  the statusline.
- **Transcript surfaces** (streaming/tools lane): incremental assistant text
  and the activity row (`• Generating (0s) (↑… ↓…)`), FX's tool-group
  projection (`● Ran …`, `● Edited …`, read/write rows, durations), rendered
  Markdown (`markdown_document.zig`: headings, lists, quotes, code fences,
  links/OSC-8), error and retry rows, cancelled rows, restored turn summaries
  and the scrollback model for transcript larger than the screen. `screen.Entry`
  and `style.Style` (all attributes, links to be added) are the extension
  points; `view.entry_rows` is the single renderer switch.
- **Session titles**: the title request and its usage accounting (above), the
  window title OSC, and the `statusline.session` segment.
- **Statusline toggles** (`/statusline context|session|workspace`) and the
  workspace identity segment (`render.zig` `composeWorkspaceIdentity`), git
  branch, workspace path clipping.
- **Themes**: the palette is currently the `fx_dark` default slots used by the
  composer and statusline as constants in `view.xsh`; `/theme` and the
  `theme` setting are not wired in.
- **Recording fidelity of the reference**: FX's recorder stops before its
  shutdown writes, so the frozen FX tape's final `autowrap` mode differs from
  FX's own live post-exit terminal state (T11).

## Harness changes (dev/parity, not the comparison)

- `xfx_driver.ts`: the exit status is written to `<run root>/exit-<n>` instead of
  a `FX_EXITED=<n>` line printed into the pane. The pane's output is the XFX
  tape, so the shell's marker overwrote row 0 of the final screen (`FX_EXITED=0`
  over `𝒇x v0.0.21…`) and moved the final cursor to row 1, where the FX
  reference tape (recorded by FX itself) has neither. The driver's exit-status
  wait is unchanged.
- `xfx_driver.ts` / `gateway.ts`: the fixture model is `openai/gpt-5` (as in
  FX's capture) with `model_metadata.context_window = 256000` and no
  `reasoning_efforts`, so the statusline renders the captured
  `gpt-5 · ?/256k` and no effort label. (Effort is shown only when the metadata
  declares levels and the effort is not `low`.)
- `compare.ts`: the M05/M06 wait overrides were removed; XFX now emits FX's
  own text (`Full access enabled: fx permission checks disabled`,
  `permissions: mode set to ask`, `permissions: permissions reset to ask,
  session grants cleared`, and the `·`-separated statusline the M06 waits
  match). T02/T03/S04 overrides remain for behaviour outside this lane.

## Reproduce

```sh
cd ~/repos/xfx/.work/wt/xfx2-tui-screen
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --check \
  --only G01-boot-idle-80x24,G02-boot-idle-160x40,M01-full-access-idle,M02-yolo-alias-idle,M03-ask-idle,M04-auto-idle,M05-permissions-switching,M06-shift-tab-mode-cycle,C01-compose-wrap-edit-multiline,C02-bracketed-paste,C03-prompt-history-recall,C04-external-editor,T10-wide-narrow-reflow,T11-quit-ctrl-c-restore
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --splits-only
XSH_MODULE_PATH="$PWD/src:$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a" \
  XSH_PREPARED_CACHE=off .work/tmp/xsh/target/debug/xsht test --jobs 2 tests/tui.xsh
```

`tests/tui.xsh` unit-tests the style, composer, screen, view and terminal
modules; `tests/tui-qualification.xsh`, `tui-permissions.xsh`,
`tui-session.xsh`, `tui-navigation.xsh`, `tui-compaction.xsh`,
`auto-compaction-surfaces.xsh` and `journal-segments-surfaces.xsh` drive the
real TUI over a PTY with scripted loopback providers and were updated for the
FX statusline (`<mode> · <model> · … · inN · ↓M · cost?`), `┃` prompt rows,
the welcome header as the readiness marker, ANSI-stripped pane text (the mode
label is its own styled span), a 140x40 pty where the full-access danger note
would hide session usage at 80 columns, the context total `?/131k` for
`context_window: 131072` (integer thousands), and the two-press Ctrl+C exit;
`tests/compaction.xsh` and `tests/tui-editor.xsh` follow the new `screen`
entry/usage types and composer API.
