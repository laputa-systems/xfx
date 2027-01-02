# FX TUI parity: screen model, terminal state and composer (XFX-2)

This describes the renderer and composer that replace XFX's first full-screen
TUI (`src/tui/`), matching the FX 0.0.21 terminal surface captured in
`tests/fx-parity/` ([xfx2-fx-capture.md](xfx2-fx-capture.md),
[xfx2-fx-inventory.md](xfx2-fx-inventory.md)) and compared cell by cell by
`dev/parity/compare.ts` ([xfx2-parity-compare.md](xfx2-parity-compare.md)).
The frozen FX cells are the specification; every rule below is stated with the
FX source it comes from.

## Terminal state

FX's inline screen runs on the **main screen** (never the alternate screen),
with autowrap off, bracketed paste and paste events on, and the kitty keyboard
protocol enabled through modifyOtherKeys. The Ctrl+O full-transcript pager is
the one alternate-screen surface (`ESC[?1049h` to enter, `ESC[?1049l` to leave,
`app_lifecycle.zig` `enterAlternateScreen`/`leaveAlternateScreen`); XFX does
the same for the pager (T15):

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
(`Prompt`, `Reply`, `ToolGroup(List[ToolCall])`, `ToolStart`, `ToolEnd`,
`Summary(seconds, inputs, outputs, recap)`, `Notice`, `Failure`, and the
session-history rows `SystemLine(label, text)` for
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
  the footer stays on the last rows and the transcript scrolls above it. The
  rows left out at the top stay out as the view's scroll offset between frames,
  as FX's scrollback does: after an overlay that made the transcript overflow
  closes, a taller frame still starts at that offset (G11's closed settings
  screen begins at the notice, the welcome header scrolled away), new output
  scrolls the offset further to keep the tail visible, and a wholesale
  transcript replacement (`/new`, `/clear`, resume, fork) resets it. The offset
  only grows when the transcript itself gained rows (`view.compose`
  `rows_before`/`transcript_rows`): an overlay or a taller composer clips the
  view to its tail while open, but closing it without new output returns to
  the prior offset (T14's `closed`), while a notice added under the overlay
  pushes the top row out for good (G11). Inline
  PageUp/PageDown never move this offset: FX maps them to the composer page
  move and to picker paging (`shortcuts.zig:53`, `input_completion_runtime.zig`
  `routeComposerVertical`), so a one-row composer leaves the transcript where
  it is (T14). Ctrl+O opens FX's full-transcript pager over it (see
  "Transcript paging and the full transcript pager").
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
  as `opus 4-7`) in `fg=245`, then in FX's order (`render.zig`
  `appendSessionStatusSegments`): the effort label when the model declares
  reasoning effort levels and the effort in use is not the model's default
  (`effectiveEffort`'s level, so a saved level the model lacks shows the level
  it fits to), the Fast/Ultrafast mark `⚡︎` (`fg=245` for Fast, truecolor
  `#ffcc00` or `fg=220` for Ultrafast, the separator before it in the
  statusline colour), the session title, and the metric segments. The mode
  label gives way first when the row is narrow (the model then starts at
  column 0 with no leading separator), and the Fast mark is measured as two
  cells like FX's `display_width` counts `⚡︎` (`src/tui/style.xsh` `cells`).
- The saved `status_line` toggles drive the optional segments as FX's do
  (`render.zig` `appendSessionStatusSegments` and `app_render_runtime.zig`
  `buildStatuslineItems`): `status_line.session` (default off) appends the
  session title (capped at 32 cells) after the model and effort;
  `status_line.context` (default on) gates the context segment (`?/256k`,
  `0k/256k 0%`) and the `auto80%` auto-compaction percent together; with it
  off the statusline after a turn reads `auto · gpt-5 · CH? · in5 · ↓5 ·
  cost?`;
  `status_line.workspace` (default off) appends the workspace identity last:
  the workspace path, followed by ` (branch)` when the workspace is in a Git
  repository (`statusline_identity.zig`, `render.zig`
  `composeWorkspaceIdentity`), clipped to the remaining cells with a leading
  `…` on the path tail and a trailing one on the branch, and dropped whole
  when fewer than four cells remain.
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
- While the exit cue is armed the statusline shows `press ctrl+c again to
  exit` in `fg=245` and nothing else. While an approval or question panel is
  open the panel replaces the composer and statusline entirely (see "Approval
  and question panels"); `view.statusline` keeps its `allow <key>[ <path>]?
  [y/n]` fallback for direct callers.
- Every row renderer takes the active theme's `commands.Palette` (the fx
  default maps each slot to the fx_dark numbers above); `/theme` recolours the
  welcome header, prompt rail, composer rail, statusline, dividers, notices,
  Markdown (inline code, syntax keywords/strings/numbers/comments) and tool
  rows, while the two-cell gutters and body text keep the terminal's own
  foreground.

`/permissions` with an argument changes mode and sets the transient note
instead of adding a transcript row, matching M05: `full access` shows the
danger note, `ask` and `auto` show `permissions: mode set to <label>`, and
`reset` shows `permissions: permissions reset to ask, session grants cleared`
(`mode` becomes `ask`). The bare `/permissions` command opens FX's info panel
(see "Overlays, pickers and info panels"), as do `/status` and the other
overlay surfaces.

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

## Streaming, activity, steer and cancel

The provider stream reports progress to the interactive projection by appending `{op: …}`
records to the turn's `events.jsonl` beside the turn loop's own `{kind: …}` events
(`src/provider/wire.xsh` `note_progress`, written only for `mode == Interactive` turns, so the
single append-only stream keeps their order; the turn event contract is in
[turn-contract.md](turn-contract.md#interactive-projection-and-streaming)):

- **Partial reply**: each `delta` record appends to a streaming `Reply` entry, rendered with the
  same Markdown renderer as a finished reply, so `First **part**` shows as `  First part` with
  `part` bold before the stream ends (S06, T04). A `step` event from the turn loop settles the
  reply (its provider-reported output tokens replace the partial estimate) and bumps the token
  progress. `src/tui/screen.xsh` holds the streaming state: `Tokens{inputs, outputs_settled,
  estimate}`, with `estimate = prompt_tokens(partial)` using FX's `StreamingEstimator`
  (`src/core/shared/token_estimate.zig`).
- **Activity row**: while a turn runs and no panel is open, a block above the composer reads
  `  Generating (0s) (↑3 ↓4)` — `• ` marker and phase (`Working` before the first delta,
  `Generating` while text streams, `Working` again between steps or while a tool runs) in
  `fg=252`, the elapsed seconds `(Ns)` in the same colour, and the token suffix `(↑N ↓M)` in
  `fg=245` (`render_input.zig:1557`, `activity_status.zig`). The marker blinks like FX's: lit at
  the start, dark on the next edge, lit again when the seconds digit advances (each 500 ms edge
  alternates the marker and every second edge advances the second, `activity_status.zig`
  `activityBlinkVisible`). The first edge is held to 650 ms (anchored at the first streamed
  frame) so each checkpoint's 400/350 ms quiet window ends clear of an edge and the captured FX
  frame — hidden on the first post-stream checkpoint, lit on a later one — reproduces
  deterministically; a resize restarts the clock.
- **Turn clock**: the summary's `0s` excludes time spent waiting on the approval or question
  panel (FX `turn_clock` / `syncWaitingClock`).
- **Steer**: Enter on a non-empty draft while a turn runs writes `<turn dir>/steer` and pushes a
  `┃ steer message` prompt row, banking the partial reply's estimate. The turn loop aborts the
  in-flight provider request (`wire.watch` reports `.Steered`), appends the partial assistant
  text and a `<user_steering>` user message (FX's `execution_memory.zig` envelope) and resubmits
  inside the same turn (T01). Deltas that arrive before the next request starts are ignored.
- **Esc cancel**: the first Esc while a turn runs arms `esc again to interrupt` in the statusline
  for 1000 ms (`gesture_state.escape_interrupt_window_ms`); the right note replaces the
  full-access danger note and appears at the next animation edge. A second Esc inside the window
  cancels the turn (T02). **Ctrl+C** cancels at once and arms the quit cue (T03). A cancelled
  turn keeps its partial reply and shows the `▪ Cancelled · What can fx do differently?` row
  (`▪` `fg=252`, `Cancelled` `fg=255`, the rest plain, `tool_group_projection.zig:521`) with no
  summary and the statusline back to its normal mode line.
- **Mid-turn resize**: a `WINCH` repaints at the new width, re-wrapping partial replies and the
  activity row through the same `view.compose` path as any transcript (`T04`). The blink clock
  restarts at the repaint.

## Markdown replies

`src/tui/markdown.xsh` renders a reply at the terminal width following
`markdown_document.zig`/`assistant_wrap.zig` (the inline-code, link and syntax
colours come from the active theme's palette: `hint`, a fixed `fg=75` link slot,
`accent`, `notice_text` and `statusline`):

- Every row carries the two-cell gutter; blocks are separated by one blank row.
- Headings (`# …`) are bold and underlined (`fg` default); paragraphs wrap at `cols - 2`.
- Inline: `**bold**` bold, `*italic*` italic, `` `code` `` `fg=255`, `[label](url)` `fg=75`,
  underlined, wrapped in an OSC 8 hyperlink to `url` (S01's `[link](https://example.com)`).
- Bullets `  • bullet` (`• ` faint, no colour), ordered items `    1. item` (`N.` faint),
  blockquotes `  │ text` (`│ ` faint); continuations align under the item text.
- Fenced code draws a faint panel as wide as its widest line or language label plus four cells
  (clamped to the terminal): `  ─ zig ───────────`, code rows with the theme's syntax colours
  (`fg=252` keywords and builtin types, `fg=250` numbers and strings, `fg=245` comments for
  `zig`), and a closing rule of the panel width (`transcript_blocks.zig`
  `renderCodeBlockForTranscript`).

## Tool rows

`src/tui/story.xsh` projects a turn's tool calls the way FX's `tool_group_projection.zig` does:

- A lone call is its own header row: `● Ran printf ✓` (`●` `fg=255`, `Ran ` `fg=245`, each
  command step `fg=252`, ` ✓` `fg=245`), `● Running printf, echo` while it runs, and a failed
  command `● Exited 3 printf · out-lineerr-line ✗`-style row (the failure reason follows ` · `).
- Several calls in a group get a story header naming what the group did, edits first:
  `● Edited a file, ran a command ✓` (phrases: `edited a file(s)`, `ran a command(s)`,
  `read a file(s)`; `✓` when every command finished, `✗` when the last command failed), with
  `├ ` / `└ ` child rows: `├ Edited note.txt +4/-1 · 2 changes` (the path carries an OSC 8
  `file://<workspace>/<path>` link; writes and edits of one file join into one row with summed
  `+N/-M` and a `· N changes|writes|edits` suffix), `└ Ran wc, cat`, `├ Exited 3 printf ·
  out-lineerr-line`, `└ Couldn't read missing.txt · Path not found: missing.txt` (XFX's
  `file_not_found` read error shown in FX's wording), `● Read note.txt`.
- Command steps come from the shell's short form (`shortCommand`): split on `;`, `&&`, `||`,
  `|` and newlines outside quotes, skip setup commands (`cd`, `exit`, …), wrappers and output
  filters after a pipe, name plain programs alone (`printf`, `wc`) and multi-word programs by
  program and subcommand (`git status`, `npm run build`, `sh script.sh`), collapse consecutive
  repeats, keep three then `+N more`, and show the whole command when it is one short step.
- The turn summary leads with FX's recap (`formatTurnRecap`): `1 file changed +4 -1 · ran 1
  command · 0s (↑8 ↓20)` (additions/removals from write/edit arguments; failed commands still
  count as ran). The `Ran N command · ` lead of a command-only recap is normalized by the
  compare's duration rule.
- Restored history uses the same projection (`story.history_entries`, `story.history_calls`,
  `story.stored_status`; T13): a stored turn's assistant `tool_calls` pair with the following
  `tool` messages by `tool_call_id`, consecutive calls with no reply between them form one
  group, and the call status is read from the stored result text — an `error` object, a shell
  exit code other than 0 or a signal, or a file tool result outside its success form (`<path>`
  for reads, `wrote `/`edited ` for writes and edits) — because the journal keeps only the
  result text. `ask_user_question` calls and calls without a stored result are left out. A
  restored turn's reply renders through the Markdown renderer and its summary carries the
  recap of its calls, as FX's `computeTurnRecap` does over replayed tool entries.

## Provider error and retry rows

- A non-retryable rejection (S07's 400) is reported as `{op: "reject", status, body}` in the
  progress file; when the turn ends `Refused`, the TUI shows `! {"error":"bad request fixture"}`
  (`! ` bold `fg=252`, body `fg=250`) and `⚠ The provider rejected this request · press Esc`
  (`fg=252`) with no summary, and the statusline returns to normal with the rejection counted
  as a known-usage session.
- A transient rejection (408, 429, 5xx) in an interactive turn retries twice with 1 s and 2 s
  backoff (`provider.client.exchange_request`), reporting `{op: "retry", label, seconds, try}`
  which paints `⚠ Provider error · retrying in 1s (try 2)` in place of the activity row until
  the retry starts (S08). Headless, ACP and compaction requests keep their old behaviour.

## Approval and question panels

`src/tui/panels.xsh` renders the footer panels that replace the composer and statusline while a
turn waits; the cursor is hidden at the hint row.

- **Approval** (`approval_ui.zig`): rule (`─` × width, `fg=240`), `  Permission needed · Choose
  one` bold with the right-aligned tag `Command` (`fg=245`, at `width - 9`), the bold question
  `  Would you like to run the following command?`, the shell line `  $ # runs in your shell
  (/bin/zsh)` and command rows in bold `fg=255`, three choices (`  ❯ 1. Yes` selected bold
  `fg=255`, `    2. Yes, and don't ask again for this exact command`, `    3. No`), rule and the
  hint `1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel` (`fg=245`).
  Keys `1`–`3` (and `y`/`n`, ↑↓/Enter/Esc) answer the existing permission request file; the
  running tool row above turns `● Ran printf, echo ✓`. Other non-file tools show the same panel
  with their target (`Would you like to allow <key>?`).
- **File-change review** (`approval_screen.zig` `paintFileApproval`, `approval_ui.zig`
  `composeFileApproval*`, S12): a `write_file` or `edit_file` permission request in `ask` or
  `auto` mode renders FX's full-screen review instead of the footer panel. The turn's permission
  request carries the tool arguments as `raw_input` (`path`/`content` for write_file,
  `path`/`old_string`/`new_string` for edit_file); the TUI reads the file's current content from
  the workspace at approval time (`src/tui/app.xsh` `approval_of`, `file_at`, `file_after`) and
  stores the before/after content, the action `Write` or `Edit` and the path on
  `screen.Permission`. A pending running write/edit call is omitted from the transcript, as FX
  shows no tool row until the change is approved (the earlier completed calls stay).
  The document (`panels.file_review_rows`) is: the transcript rows, a blank row and a solid
  `─` divider (`fg=240`), the diff rows, then the chrome — dotted `┄` divider (`fg=240`), the
  bold header `  Permission needed · Review change` with the right-aligned action (`Write`/`Edit`
  `fg=245`) and stats ` · +N  -M` (`fg=252`, shown only when the change has any addition or
  deletion; the ` · ` and two-space separator are unstyled, two-column right margin), a blank
  row, the question `  <bold path>  ·  Apply this change?` (the path shortened from the left
  with `…` when it does not fit), a blank row, choices `  ❯ 1  Apply once` (selected bold
  `fg=255`), `    2  Apply + allow workspace file access for this session` (ordinal `fg=245`,
  label default), `    3  Don't apply`, a blank row, the solid divider and the hint
  `  1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel` (`fg=245`, two-space
  inset). At 8–14 rows the spacers drop; under 8 rows only the choices show. The diff comes from
  FX's LCS line diff (`diff.zig compute`): `  2 spaces + right-aligned number (at least 5 cells)
  + space + sign + space + text`, number `fg=245`, a deletion `-` or addition `+` sign and text
  `fg=252`, a context line dim `fg=245`, continuation rows indented 10 cells; equal runs keep
  five context lines at each side of a change and elide the rest as `        ⋯ N unchanged lines ⋯`;
  `No content changes` (nine-space prefix, dim) is the single row when both contents match;
  trailing-newline-only changes add FX's `(trailing newline added)`/`(trailing newline removed)`
  marker lines. Files too large for the LCS table fall back to FX's prefix/suffix diff
  (`FallbackReview`). While the review is open the terminal switches to FX's alternate screen
  with mouse tracking (`ESC[?1049h` then `ESC[?1000h ESC[?1006h`; `app_lifecycle.zig`
  `enterAlternateScreen` / `setAlternateScreenMouseTracking`) and leaves it
  (`ESC[?1000l ESC[?1006l ESC[?1049l`) before the next normal frame; the cursor is hidden on the
  last row. Keys: `1`–`3` pick and answer at once (1 and 2 allow, 3 denies), ↑↓ move the choice,
  Enter confirms it, Esc denies, Ctrl+C cancels the turn, Page Up/Down scroll the document when
  it is taller than the terminal (the window shows the last `height` rows by default). FX's
  `Review file` title, `Reveal once` choices and `equality_disclosure` intent are unreachable
  in XFX because editable paths stay relative to the workspace, so a review always reads
  `Review change` / `Apply`. Edit preview is the first unique `old_string` replacement applied to
  the current content (a missing or ambiguous `old_string` leaves the content unchanged and
  shows `No content changes`; FX refuses such an edit before asking).
- **Question** (`question_ui.zig`, `question_prompt.zig`, `question_freeform_layout.zig`,
  S05/S10/S11): the `ask_user_question` tool takes FX's batch schema (`questions: [{question,
  options: [{label, description?}]}]`, 1–20 questions, 2–6 options each; unknown fields,
  duplicate labels and malformed JSON refusal texts match FX, and a model-supplied `Other`
  label is dropped because the panel appends the freeform slot last in every question). The
  panel shows one page at a time: rule, the bold question title (`  Pick one?`), options
  `    1) Alpha` with the description in its column (37 for width ≥ 72, 29 for ≥ 52), the
  selected option bold `fg=255`, others `fg=245`; the last option is `Other`. Selecting `Other`
  turns that row into the draft: prefix (`    3) `) and text bold `fg=255`, the cursor as an
  inverse cell at the cursor position (an inverse space at the end), wrapped at the cell width
  with a 7-cell continuation indent and a continuation row when the cursor ends a full row.
  Typing inserts at the cursor (digits are text while `Other` is selected), Backspace/Delete,
  ←/→, Home/End and the word/line kill keys edit the draft; Backspace never leaves the slot.
  Up/Down wrap the selected option (moving off `Other` keeps its draft); ↑↓ over a multiline
  draft move the cursor within it. Non-freeform `1`–`9` select immediately: a normal option is
  stored as the answer and the panel advances to the next unanswered page, `Other` only selects
  the freeform slot; Enter answers the current selection (a blank freeform draft is ignored).
  Tab cycles the pages without answering, BackTab/Left (outside freeform) retreat to the
  previous page, and a page revisited can be answered again. The hint row uses FX's widest
  fitting variant: `1–N choose now    ↑↓ options    enter answer    esc cancel` for a single
  predefined question, with `tab questions    ` inserted for a batch, the freeform variants
  `type answer    ↑↓←→ cursor    shift+↑↓ options    …` and the compact
  `↑↓ cursor · shift+↑↓ options · tab questions · enter answer · esc cancel`, and a batch
  right-aligns `Question N of M` on the same `fg=245` row (gap padded in `fg=245`, flush to the
  terminal width). When every page is answered the panel closes and the transcript gains one
  block of resolution rows, `  1) First pick?` / `     Alpha` for each question in order with no
  blank row between pairs; the answer row is dim `fg=245`. Esc cancels the turn (the tool returns
  FX's `(user cancelled the question)`), Ctrl+C cancels and arms exit. The protocol is one
  `question.json` for the whole batch (`{id, call_id, questions}`) and one `answer.json` written
  when the last page is answered (`{id, answers: [Str]}` aligned with the questions); the tool
  result is FX's compact JSON array `[{"question": ..., "answer": ...}]`.

## Auto safety review

In `auto` mode, an action that would otherwise ask the person first sends FX's
`permission_decision` review request (`src/turn/classifier.xsh`, tool name and `{risk, decision,
rationale}` arguments as in `auto_classifier.zig`). Only an explicit `clear` decision runs the
action without a prompt (M07); `caution`, an error or a malformed reply falls back to the
approval panel.

## What the comparison covers now

`dev/parity/compare.ts --check --only` on the screen lane's cases (the title lane later moved C01–C04, T10 and T11 to PASS; see the paragraph after the streaming table):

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

Streaming/tools lane (13 cases, 24 checkpoints; merged with the title lane):

| Case (checkpoints) | Result after |
| --- | --- |
| S01-markdown-rendering (1) | PASS |
| S02-coding-turn-full-access (1) | PASS |
| S03-tool-error-and-shell-output (1) | PASS |
| S04-approval-shell-ask (2) | PASS |
| S05-question-tool (2) | PASS |
| S06-streaming-partial (2) | PASS |
| S07-provider-error (1) | PASS |
| S08-retry-recovers (1) | PASS |
| M07-auto-classifier-shell (1) | PASS |
| T01-steer-mid-turn (3) | PASS |
| T03-cancel-ctrl-c (2) | PASS |
| T02-cancel-escape (3) | PASS |
| T04-resize-mid-turn (4) | PASS |

Restored-history lane (1 case, 1 checkpoint):

| Case (checkpoints) | Result before | Result after |
| --- | --- | --- |
| T13-restored-tool-history (1) | MISSING (restored turns rendered `ToolStart`/`ToolEnd` rows) | PASS (restored tool groups, failed calls, Markdown reply, recap and statusline; effects, sessions and terminal match) |

Because the title request starts at prompt submission alongside the turn (see
"Session titles" below), its two input tokens join the statusline while the
turn still streams: T02's `esc-armed` and T04's `resized-140x36` show
`in2 · ↓0 · cost?` exactly as FX does.

Panels lane (3 cases, 11 checkpoints; see [xfx2-parity-compare.md](xfx2-parity-compare.md) for the capture table):

| Case (checkpoints) | Result after |
| --- | --- |
| S10-question-freeform (4) | PASS (`question`, `other`, `typed`, `final`) |
| S11-question-batch (4) | PASS (`first`, `second`, `second-typed`, `final`) |
| S12-approval-file-review (3) | PASS (`write-review`, `edit-review`, `final`; alternate screen + mouse tracking modes included) |

Lane run (`compare.ts --check --only S04…,S05…,S10…,S11…,S12… --no-splits`):
5 PASS, 15/15 checkpoints, both negative controls detected; S04 and S05 stay
PASS with the new panel code.

Full 46-case run on the merged tree (`bun dev/parity/compare.ts --check`):
**45 PASS, 1 DIFF (F07), 0 MISSING/TIMEOUT/ERROR; 105 checkpoints compared,
104 passed**; both negative controls detected; input-chunking splits (C01, C02,
M06) identical. Every case passes except F07, which differs only at the
`/status` value rows (Auth, Step limit, Build).

Pickers/theme/fork lane (4 cases, 17 checkpoints, macOS manifest now 50 cases /
122 checkpoints). Full run on the rebased tree with
`bun dev/parity/compare.ts --check --accepted dev/parity/accepted.json`
(`a4ab451` + the lane): **50 cases = 49 PASS + 1 ACCEPTED (F07), 0
DIFF/MISSING/TIMEOUT/ERROR; 122 checkpoints = 121 PASS + 1 accepted**; both
negative controls detected; splits C01/C02/M06 identical:

| Case (checkpoints) | Result |
| --- | --- |
| G10-picker-applies-model (3) | PASS |
| G11-settings-toggle-persists (5) | PASS |
| G12-theme-from-file (3) | PASS |
| T12-fork-enter (6) | PASS |

Nav/settings lane (6 cases, 36 checkpoints, macOS manifest now 56 cases /
158 checkpoints, sha256 `07087bc9…`; targeted
`compare.ts --check --accepted dev/parity/accepted.json --wait-ms 30000` over
these six plus G01, G05, G11, T05, T06 and T10: **12 cases PASS, 51
checkpoints PASS**, accepted manifest unchanged with 0 applicable entries;
`capture.ts --check` replays all 56 cases / 158 checkpoints with 0 failed):

| Case (checkpoints) | Result |
| --- | --- |
| T14-transcript-pageup-pagedown (8) | PASS |
| T15-full-transcript (8) | PASS |
| G17-settings-prompt-history-off (7) | PASS |
| G18-settings-message-background (5) | PASS |
| G19-settings-sound-level (5) | PASS |
| G20-settings-rex-session-names (3) | PASS |
Nav/settings lane (6 cases, 36 checkpoints, macOS manifest now 56 cases /
158 checkpoints, sha256 `07087bc9…`; targeted
`compare.ts --check --accepted dev/parity/accepted.json --wait-ms 30000` over
these six plus G01, G05, G11, T05, T06 and T10: **12 cases PASS, 51
checkpoints PASS**, accepted manifest unchanged with 0 applicable entries;
`capture.ts --check` replays all 56 cases / 158 checkpoints with 0 failed):

| Case (checkpoints) | Result |
| --- | --- |
| T14-transcript-pageup-pagedown (8) | PASS |
| T15-full-transcript (8) | PASS |
| G17-settings-prompt-history-off (7) | PASS |
| G18-settings-message-background (5) | PASS |
| G19-settings-sound-level (5) | PASS |
| G20-settings-rex-session-names (3) | PASS |

Restored-history lane (`T13-restored-tool-history`, 2 checkpoints): T13 compares **PASS** (checkpoint and final screen, effects, session and terminal); each lane's regression subsets stay PASS and F07 keeps its recorded three `/status` value lines as the only DIFF. After merging the lanes the macOS manifest is 58 cases / 167 checkpoints (sha256 `24bf3bf5…`).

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
- **/theme argument list** (G07, G12): `/theme` plus Enter keeps `/theme ` in
  the composer and lists the themes under the argument column (col 9,
  description col 20) with `· current` on the active one: `off`, `fx`, the
  shipped themes, then the files in `<settings home>/themes` sorted by name
  (`src/tui/themes.xsh`; FX's `themes/catalog.zig`). A theme file lists as
  `your file, dark`/`your file, light`, or `your file is not valid JSON` /
  `your file is not a theme fx can read` / `your file has a name fx keeps for
  its own values` / `your file has a name /theme can't take`; a file named
  after a shipped theme replaces its row. The list shows five rows plus
  `↓ N more` at 30 rows (FX's six-row list cap `max_model_picker_rows`), and a
  typed argument is the theme named on Enter (an exact or matched completion
  otherwise). `/theme geist`, `/theme fx`, `/theme off` and `/theme <file>`
  apply the palette (truecolor slots from FX's shipped `*-dark.json` themes or
  the file's `colors` slots, `src/core/shared/theme.zig` `parseNative`), save
  `theme` in `settings.json`, and the right-hand note reads `theme: <name>`.
  A file that does not load shows FX's failure notice and keeps the current
  theme: `✗ $FX_HOME/themes/broken.json is not valid JSON, so fx keeps mine ·
  fix the file, or pick another with /theme`; a name with no theme shows `✗ no
  theme named <name>; choose off, fx, light, dark, geist, …`; a light-only file
  says it is not a dark theme and fx shows its own colours. The saved `theme`
  applies at the next launch when it loads.
- **/help** (G04): `Commands N  [All]  General  Session  …` header packed with
  `…` when it overflows, rows `  /help           show available slash commands`
  with the description column at the widest command plus four, Tab cycles the
  category tabs, Esc closes.
- **/settings** (G05, G11): `Settings 15  [All]  Interface  Agent
  Notifications  Advanced`, the 15 rows with their options and the current one
  bold (values at the widest label plus four), hint `↑↓ navigate     tab
  category     ←→ change     esc close`. The rows read the profile's
  `settings.json` with FX's fresh-profile defaults (`src/tui/settings_file.xsh`).
  Left/Right changes and saves the status line rows (context/session/workspace
  → `status_line.<name>`), Slash menu categories (off hides the category
  column in the slash completion menu, FX's `include_metadata`), Collapse tool
  calls (the tool story header stays and its child rows are dropped), Message
  background (the message fill behind prompt rows), Session titles (no title
  request is sent), Sound level (off/on/max), Prompt history (composer history
  recording) and Rex session names (persisted; no XFX runtime effect) and
  Permission mode (`permission_mode`, plus `yolo_acknowledged: true` for full
  access); the Model row opens the `/model` picker. Right on a status line row
  shows FX's note `statusline: <name>: on|off` and a `» statusline: saved to
  global settings (scope=global)` line; the other toggles add their own `» slash
  menu categories: saved…` / `» collapse tool calls: saved…` / `» message
  background: saved…` / `» session titles: saved…` / `» history: saved…` /
  `» Rex session names: saved…` line, Sound level sets the right-hand note
  `sound: <level>` without a `»` line, and the permission row the standard
  `permissions: mode set to …` note. PageUp/PageDown move the selection by a
  page (`(rows - 3) / 2 + 1` rows, wrapping to the first/last row as FX's
  `advanceSelectionWithin` does). Reasoning effort, Fast mode and Ultrafast
  mode are shown with their current value but do not change on Left/Right yet
  (their controls belong to the model-controls lane).
- **/model** (G06, G10, G13, G16): `models   < All >`, the provider catalog's
  model rows — the profile's declared models in settings order, then any model
  only the provider lists (see "Model controls" below) — blank, `  Provider
  catalog: models from profile settings.`. Enter on a model with reasoning
  levels opens the inline **effort column** under `/model <id> ` (rows
  `default` and the model's levels at the composer's cell column, the
  highlighted one bold, the statusline previewing the picked model and level);
  a model with no levels but a speed opens the **speed column** (`normal`,
  `fast`, `ultrafast`) under `/model <id> default `; Enter on the effort row of
  a model with a speed advances to the speed column, otherwise it commits. A
  model with neither applies directly:
  it saves `models.<provider>` and `provider` in `settings.json`, updates the
  statusline model and context window from the model's metadata, and shows FX's
  announcement `» Switched to <model> (effort: default, speed: normal)` and,
  when `FX_MODEL` is set, `» model picker: saved to global settings
  (scope=global); fresh sessions here use higher-precedence
  model=process_override`. Later turns and restarts use the new model; a
  session with committed turns is continued in a copy under the new model,
  because an XFX journal is bound to one model (see "Fork").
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
  `Session grants`, `Step limit`, `Build` (`identity.VERSION`). FX's frozen
  F07 screen reports FX's own values (`Auth credential`, `Step limit
  unlimited`, `Build aa4dc93ca90a`), so XFX's panel differs on those three
  rows by design (`none`, `2000`, `0.0.21`): XFX has no keychain credential
  (`auth: none` in the parity profile), caps agent steps at 2000 and carries
  no build revision.
- **/resume** (T06, F01, G09): `Sessions N  [Current workspace]  All
  workspaces`, rows `<title>    <workspace> · <age> · <N> turn`, `  No sessions
  found.` when empty; Tab switches scope, Enter resumes.
- **/fork** (T08, T12, T16): `Fork N  Select a prompt to fork before`, numbered
  prompt rows, blank, `     Fork at this exact point` (selected by default).
  The prompts are the stored session's turns (`store.fork_prompts`, each
  turn's user message; the transcript's prompts before any turn exists). Enter
  forks with `store.fork`: a new 32-hex session holds the source's committed
  journal records up to that point (sealed segments and active segment replayed
  under fresh sequence numbers, split like any session at `MAX_LOG`), the
  source's model, provider and workspace, and a `title.json` whose title is
  marked ` (fork)` once; the source journal is not touched. A row before prompt
  `i` (`at = i - 1` selected, FX's `before_turn`) copies the turns before that
  prompt and puts the prompt text back in the composer; `Fork at this exact
  point` copies every committed turn. A fork point ends a turn: a pending turn
  at the source's end stays out (FX's `.now` excludes a turn that still runs),
  an interrupted turn counts, a compaction record before the fork point is
  copied with its `through_seq` remapped to the fork's numbering, and one after
  the point stays with the source (so a fork taken before a compaction starts
  with the full conversation). The screen becomes FX's: the fork's restored
  transcript, then `» session forked: <title> (fork)`, the raw block `Resume
  the original session with:` / `fx --resume <source id>`, and the composer.
  `/fork` while a turn runs answers `/fork is available once the current turn
  finishes`; `/resume`'s picker lists the other sessions without the one on
  screen, as FX's does (`sessions.picker_page` skips `current`).
- **Fork pinning** (T16): the fork's first journal line records `forked_from:
  {id, seq}` — the source session id and the source journal seq of the fork
  point — as FX's `openNew(.{ .forked_from = ... })` does
  (`src/core/session_manager/session.zig` `openForkWithChildren`/`openChildCopy`,
  `schema.zig` `Created.forked_from`). `store.fork` returns `store.Forked`
  (`origin` and the line's timestamp `cut_ts`), `store.fork_point` computes it
  without writing (so `/fork` can ask about subagents first), and
  `store.fork_origin` reads it back. A fork before the first prompt pins seq 1
  (the source's first line); a fork of a fork names the fork it came from (FX's
  `stateAt`/`forkSeq` follow the same chain) and its title keeps one ` (fork)`
  mark (`forkTitle`). The fork's own first line is stamped now (FX's `created =
  env.nowMs()`) while its copied lines keep the source's times, and the journal
  reader takes the newest stamp as `updated`, so `/resume` lists the newest fork
  before its source as FX's picker does (T16's `resume-lists-original-and-fork`).
  FX shows the origin only in the fork notice (`session forked` +
  `fx --resume <source id>`) and through the ` (fork)` title in `/resume`;
  `/status` in a fork shows the fork's own session id, `saved` and its turn
  count with no origin row (T16 opens and closes `/status` in the fork; its
  panel is not checkpointed there because its Auth, Step limit and Build rows
  carry F07's known differences, accepted only for F07).
- **Forking with subagents**: FX's `/fork` Enter asks `Bring N subagent(s) into
  the fork?` (`enter yes     n or esc no`) when the source had copyable children
  at the fork point (`app_session_runtime.zig` `submitForkMenu`,
  `forkChildren`/`forkCopy`, `subagent/child_state.zig` `copyableAtFork`); yes
  copies each child with `openForkWithChildren`/`openChildCopy` into a new child
  session whose lines run to the fork point's line time (an open turn ends
  `turn_interrupted`, reason cancel), registered in the fork as a finished work
  item that owes no report and with `forked_from` naming the source child; a
  child closed for good or lost is not copied. XFX's children are sidecar
  records (`sessions/v2/<child>/child.json` with `parent`), not parent-log
  lines, so the equivalent is: `child.children_at(home, parent, cut_ts)` lists
  the child records whose `parent` is the source and whose `created_at` is at or
  before `cut_ts`; `child.fork_children` gives each a new child session id whose
  journal `store.fork_child_journal` copies from the source child's records
  written at or before `cut_ts` (open turn ends `turn_interrupted` with
  `reason: cancelled`; a child with no journal is skipped like FX's lost child),
  line 1 recording `forked_from {id, seq}` of the source child, and writes a
  child record with `parent`/`owner` = the fork, the source's workspace, prompt,
  model, effort, mode, attempts, result and scope metadata. Work still open at
  the fork is `cancelled` with no question, steers, run, lease or worker, and
  owes its new parent no report. The source's children and journals are
  untouched; the fork's copies are its children in `children_at(fork, cut)` and
  in the workspace's `subagent list`/`status`, and a fork of the fork copies its
  copies. The menu draws FX's question in place of the prompt list
  (`fork_menu_presentation.zig` `QuestionLayout`: `Fork`, blank, the chosen
  prompt dim, blank, the bold question; hint `enter yes     n or esc no`); Enter
  or `y` brings the copies, `n` or Esc forks without them, other keys are
  dropped. XFX forks synchronously at Enter, so there is no window for the point
  to move while asking. The `/model` continuation fork also copies the session's
  subagents under the new model. A child copy that fails after the fork journal
  is written leaves the fork without copies and shows FX's wording on a system
  line (`Unable to bring the subagents into the fork: ...`); FX makes the copies
  before publishing the fork and discards them on failure (all or none).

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
`/permissions <mode>` and `Shift+Tab` also save `permission_mode` (full access
adds `yolo_acknowledged: true`) and the next launch starts in that mode unless
a flag overrides it (`identity.service_permission_mode`, matching FX's
`settings.json` `permission_mode` read); `/permissions reset` saves `ask`.

## Session titles, `-c`, resume and FX v1 fixtures

- **Title generation** (`src/tui/title.xsh`): a new session asks the model once
  for a title alongside its first turn — the title request is queued when the
  first prompt is submitted and runs concurrently with the turn (`serve`'s work
  queue runs `par-map(jobs: 3)`), so its two input tokens show on the statusline
  while the turn still streams (T02 `esc-armed`, T04 `resized-140x36`), as FX's
  `maybeStartSessionTitleGeneration` does (`app_session_runtime.zig`). The
  title instructions are the system message, the first prompt as the user
  message, no tools, same route and model
  (`src/core/session/session_title_generation.zig`). Its usage joins the
  session totals (statusline `in5`), the sanitized title (or the derived first
  line when the reply is empty) is stored in `sessions/v2/<id>/title.json`, and
  `store.committed` adds that record's tokens.
- **`-c` / `--continue`** and **`--resume <id>`** (`tui_options_schema`): `-c`
  resumes the workspace's `continue/<sha256(workspace)>` remembered session when
  FX's `~/.fx/continue` pointer exists, else the newest committed session of the
  workspace (XFX `sessions/v2` or an FX v1 fixture).
- **Restored screens** (`store.turns_of`, `restored_entries`): a resumed screen
  has no welcome header; it starts with `» session resumed: <title>` and one
  block per turn: `┃ prompt` (bold), Markdown replies and tool groups rendered
  through the same story projection as live turns (see "Tool rows"), blank,
  summary `<recap>0s (↑estimated ↓outputs)`, and `▪ Cancelled · What can fx do
  differently?` or `✗ Failed` for an interrupted turn. The summary's `↑` is
  FX's prompt token estimate and `↓` the turn's provider output tokens; a
  restored session's context size is unknown (`?/256k`) until its next turn.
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

- **Restored history leftovers**: restored turns now render through the FX tool-group projection (`T13`); an interrupted restored turn's unanswered tool call has no `● Tool completion was not reported: <name>` row (calls without a stored result are left out), and stored question resolutions are not replayed. The Ctrl+O pager covers the inline transcript's prompt, reply, turn and notice rows (T15), but not FX's full-only startup notices (session assembly, skills, the FX_RECORD recording notice), full tool output and diff expansion, or model-call rows for restored turns (see "Transcript paging and the full transcript pager").
- **File review edge cases**: the `Review file` / equality-disclosure path (external
  targets) is unreachable in XFX; approval choice 2 grants only the same one-time
  allow as choice 1 (no session workspace-grant rule is stored, as with the shell
  panel); Tab amendment of the choice labels is not implemented; the diff falls back
  to FX's prefix/suffix form above 40,000 LCS cells or 8,000 lines; a file whose
  content is identical to the new text still opens the review (`No content changes`)
  where FX's `ask` mode answers "No changes to <path>; it already contains the
  requested content" without asking; scrolling uses PageUp/PageDown where FX also
  scrolls with the mouse wheel and arrow keys.
- **Question panel edge cases**: the compact freeform hints mention `shift+↑↓
  options`, but only Tab (forward, wrapping) and BackTab/Left (back) change pages;
  question titles and descriptions are drawn as written (no terminal-safe escaping
  of model control bytes); freeform drafts are edited in one logical line beyond
  pasted newlines, the cursor moves by the current row's column (no preferred
  column across rows), and FX's tall-panel option window with `↑ N more` /
  `↓ N more` markers is not implemented.
- **Statusline**: the `/statusline [context|session|workspace]` command itself
  is not implemented (the `/settings` rows change and save the same
  `status_line` keys); `/status` differs from FX's frozen F07 screen at the
  Auth, Step limit and Build rows (see above). The workspace identity reads
  `.git/HEAD` directly and handles worktree `gitdir:` files and a repository
  above the workspace, but not packed refs or a detached HEAD length other than
  12 hex characters.
- **Model controls**: the `/model` picker columns filter by case-insensitive
  characters in order where FX's `fuzzy_match` ranks by tier (exact, prefix,
  substring, words, letters in order); the provider catalog is listed in the
  profile's declared order and then the server's order, without FX's
  `compareModelCatalogEntries` tier/provider ranking; `/model <query>` with an
  argument still opens the picker instead of resolving the query directly; an
  Esc in the inline effort/speed column clears the composer instead of
  restoring the stashed draft; `/provider` (FX's credential sign-in picker)
  and the Token Pass model handling are not implemented; the unconfirmed
  Ultrafast warning row (`Ultrafast was requested, but Gateway did not confirm
  it was served…`) is not shown when a gateway reply carries no confirmed
  `serviceTier`; a launch `--effort` level a model does not list is not
  checked against the catalog with FX's notice. The `/settings` overlay's
  Model row replaces the overlay with the `/model` picker and closes it on
  Enter where FX keeps the settings overlay open with a nested model list; the
  `/settings` category tabs only cycle with Tab (the rows are not filtered by
  the tab) and typing does not search the rows. A model switch after committed
  turns continues in a fork of the session under the new model rather than
  keeping the source journal open, and the saved `models` map is read back at
  the next launch only through `models.<provider>`.
- **Theme files**: the native `colors`/`syntax` slot schema is parsed and
  validated with FX's error wording; the renderer paints the slots it has
  (`statusline`, `dim`, `divider`, `hint`, `user_card_marker`, `accent` /
  `permission_auto`, `selected_completion`, `system_notice_label`,
  `system_notice_text`, `warning`, `green`, `red`), while diff, agent, syntax,
  `background` and `foreground` slots parse but are not painted. VS Code
  (`tokenColors`) theme files, the `light`/`dark` reserved values, `-light`-
  sibling files and mod theme folders are not implemented; a file whose type is
  `light` reports `not a dark theme`. Tracked as XFX-3 (P4).
- **Fork**: fork pinning (`forked_from` origin, fork-of-fork chain, newest-first
  `/resume` order) and the subagent copy question are implemented (above);
  FX's instance opens (`opensForksInInstances`: a fork while the source's turn
  waits for sign-in opens in its own instance), capture retention copies and
  preference snapshots at the fork point (XFX's journal carries model/provider
  and workspace, no per-session permissions record to copy) are not. The fork
  question's panel text is shaped from FX's source (`fork_menu_presentation.zig`
  `QuestionLayout`) because no frozen case spawns a subagent (the parity gateway
  scripts none); the PTY test drives it. XFX's `subagent list` is workspace-wide
  (the source's children and the fork's copies both appear, distinguished by
  `parent`), where FX's agent list is per session; XFX's `/agents` panel still
  shows only the local `main` agent; XFX child sessions are ordinary v2
  sessions and appear in `/resume` (FX marks children `role: child` and the
  catalog lists only roots). A fork's continuation after a model switch uses
  the fork copy as described under `/model`.
- **Recording fidelity of the reference**: FX's recorder stops before its
  shutdown writes, so the frozen FX tape's final `autowrap` mode differs from
  FX's own live post-exit terminal state (T11).

## Settings writes, theme files and forks (XFX-2 pickers lane)

- **`src/tui/settings_file.xsh`** is the one typed settings updater the pickers
  and switches use. It re-reads `<settings home>/settings.json` (an absent file
  reads as `{}`), applies the named keys into the decoded object with nested
  paths created as needed, leaves every other key — including unknown ones —
  as it was, and replaces the file atomically with mode 0600
  (`FsRoot.write_atomic`), as FX's settings store does
  (`src/core/config/settings_store.zig` `applyUserPatchToRoot` /
  `durableReplaceVerifiedWithRename`). A file that is not JSON fails the write
  and is left alone. `load` reads the TUI-visible keys with FX's fresh-profile
  defaults (`settings_catalog.zig` `Snapshot`): `status_line.context` true,
  `session` and `workspace` false, `slash_menu_categories` true,
  `collapse_tool_calls` false, `message_background` false, `session_titles`
  true, `prompt_history.enabled` true, `rex_session_rename` true, the sound
  switches to `off`/`on`/`max`/`custom` (`notificationLevel`), and `theme`,
  `permission_mode`, `effort` as saved.
- **`src/tui/themes.xsh`** scans `<settings home>/themes/*.json` in name order,
  validates names (`validThemeName`: 1–64 letters, digits, `-`, `_`, `.`, not
  `.`/`..`) and reserved names (`off`, `fx`, `light`, `dark`), parses the native
  schema (`type`, `name`, `background`, `colors`, `syntax`; slot values are
  `#rgb`/`#rrggbb` or `{fg, bg, bold, italic}`, single-colour slots take one
  colour, `syntax` may be `false`), reports FX's first parse error
  (`colors.divider "red" is not a color: use "#RGB", "#RRGGBB", or {"fg", "bg",
  "bold", "italic"}`), maps the palette slots the renderer paints onto
  `commands.Palette` (with `accent` following `permission_auto` when the file
  sets only that), and builds FX's `/theme` choices list and unknown-name
  choices text.
- **`src/tui/workspace.xsh`** reads the workspace identity for the statusline:
  `.git` is a directory or a `gitdir:` file in the workspace or an ancestor;
  `HEAD` names a branch (`ref: refs/heads/<name>`), or a detached commit
  (`detached:<12 hex>`).
- **`src/session/store.xsh`** adds `fork_prompts`, `fork_title` and `fork`:
  `fork` replays the source's sealed and active segments, keeps the records up
  to `keep_turns` committed turns (`turn_compacted` maps through `through_seq`),
  writes fresh sequence numbers with the new session's identity header (rolling
  at `MAX_LOG`), copies the source title's token counts into a new
  `title.json` with the title marked ` (fork)`, and refuses an existing id.
- **`src/config/identity.xsh`**: `FX_MODEL`, `FX_PROVIDER`, `FX_MAX_AGENT_STEPS`
  and `FX_HOME` are read as FX reads them (`envOverrideText`: trimmed, blank is
  unset); `FX_MODEL` is a process override that wins over the profile's
  configured model, while `--model` still has to equal the configured model;
  a TUI launch without an explicit mode flag starts in the saved
  `permission_mode` when the profile sets one and in full access otherwise
  (`service_permission_mode`, FX's settings precedence on a fresh profile).
- **`src/tui/app.xsh`** wires the above: `/settings` Left/Right, the `/model`
  picker's Enter, `/theme` (`PickTheme` and the argument list), the `/fork`
  menu's Enter, `/permissions` and Shift+Tab saving the mode, the saved theme
  applied at launch, the `status_line` toggles and session title in
  `view.Chrome`, workspace identity in the statusline, and `collapsed` tool
  rows (`story.group_rows` keeps the story header when Collapse tool calls is
  on). `identity.AcpConfig` gains `settings_home` (the profile home) so the
  stencil broker's separate state home still reads and writes the profile's
  `settings.json` and themes.

## Transcript paging and the full transcript pager (XFX-2 nav/settings lane)

- **Inline PageUp/PageDown** (`src/ui/input/escape_parser.zig` `ESC[5~`/`ESC[6~`;
  `shortcuts.zig:53-54` maps them to `move(.page_up/.page_down)`;
  `app_input_runtime.zig:646-672` routes them through `routeComposerVertical`
  with `page = true`): FX moves the composer cursor a page in a multiline draft
  and pages an open picker/menu, and never scrolls the inline transcript or
  recalls history (a one-row draft is unchanged:
  `if (page or extend_selection) return`). XFX does the same: the page step is
  `inputRowLimit(content_bottom)` = `(rows - 3) / 2 + 1` (`input_presentation.zig:296`;
  `(24-3)/2+1 = 11`, `(30-3)/2+1 = 14`), matching the captured FX steps at
  80x24 and 100x30; a multiline draft moves the cursor that many visual rows,
  clamped to the first/last row at the same cell column
  (`input.page_vertical`); an open picker, `/help`, `/settings`, the slash
  completion list or `/theme` list moves its selection that many rows,
  wrapping to the opposite end as `list_window.advanceSelectionWithin` does
  (`overlay_step`); a one-row composer is unchanged and the composer keeps
  every other key (T14 freezes inline PageUp/PageDown leaving the overflowed
  transcript in place, then paging the `/settings` picker).
- **Ctrl+O full transcript** (`toggle_full_transcript`, `escape_parser.zig:113`
  and kitty `CSI 111;5u`): FX opens a full-screen pager on the alternate
  screen (`input_full_transcript_runtime.zig`, `full_transcript_screen.zig`)
  showing the whole transcript in full detail. XFX enters the alternate
  screen like FX (`ESC[?1049h`, leaving with `ESC[?1049l`, and restoring the
  main screen on exit if a signal quits while the pager is open) and paints
  the same screen there: `height - 2` content rows
  (22 at 80x24, 28 at 100x30), one blank gap row, then the one-row key footer
  `  esc close · pgup/pgdn scroll` (`fg=245`, two plain leading spaces) with a
  status note right-aligned when four cells or more separate it; the cursor is
  hidden at the last row (`cursor_row = height - 1`, `cursor_col = 0`). It opens
  at the tail (`open_full` resets follow); PageUp/PageDown scroll a page
  (`height - 2` rows), Up/Down three rows (FX's wheel step,
  `full_transcript_wheel_rows = 3`), clamped at the top and following the tail
  again at the bottom (`State.scroll`/`select_visual_offset`); Esc, Ctrl+C and
  Ctrl+O close it (`input_full_transcript_runtime.zig` `keyForAction`), the
  inline screen and its `view_scroll` offset returning unchanged. The full
  projection renders each block as FX does for the captured rows: prompt rows
  (with the message fill when on) plus a dim date line `  Mon D HH:MM:SS`
  (`appendPromptTime`), reply rows plus the dim model-call row
  `  HH:MM:SS · <model> · <S> s · in <N> · out <M>` (`appendDetailContent`,
  `formatTurnRecap`), summaries as `  Turn · HH:MM:SS · <summary>` (gray,
  `appendTurnTotals`), and system notices as gray time-led rows
  `  HH:MM:SS · <label>: <text>` (`appendNoticeLines`). Model-call rows come
  from the turns settled in this run (`view.CallInfo`); restored turns carry
  no call row yet. T15 freezes the pager opening at the tail, a PageUp, an Up
  and a PageDown, Esc closing, Ctrl+O reopening and closing it.

## Functional settings rows (XFX-2 nav/settings lane)

- **Message background** (`message_background`; FX `ui_render.setMessageBackground`,
  `user_message_card.zig`): with the setting on, sent prompt rows carry FX's
  message fill after the `┃` rail — the guessed dark fill `fg=255, bg=236` on
  the space and prompt text (bold kept) and `bg=236` trailing cells out to one
  cell before the right edge (99 cells at 100 columns), the rail staying
  `fg=255` with no fill; the `off` palette (terminal's own colours) draws no
  fill. Left/Right toggles it, saves `message_background` in `settings.json`
  and adds `» message background: saved to global settings (scope=global)`
  (G18: the existing prompt is redrawn filled and a later turn's prompt is
  filled too). FX's truecolor tint (`cardFillStyle` toward white/black from
  the terminal's background) is not detected; XFX paints the 256-colour
  fallback FX uses when the terminal background is unknown.
- **Prompt history** (`prompt_history.enabled`; FX `prompt_history_runtime.zig`
  `recordAccepted` `.skipped_disabled`, `input_submit_runtime.zig`
  `recordComposerHistory` and `composerHistoryEnabled`, `input_history_runtime`
  `loadRecent`): with it off, accepted prompts and slash commands are not
  recorded in composer history; entries recorded before turning it off stay
  recallable (`composer_history.navigate` is unchanged, matching FX: `↑`
  after a hidden prompt recalls the earlier `/settings`). Left/Right saves
  `prompt_history.enabled` and adds `» history: saved to global settings
  (scope=global)` (G17: hidden prompt not recalled, then the setting turned
  back on and the next prompt recalled). XFX keeps composer history in memory
  for the run (no on-disk prompt-history store), so the cross-run `loadRecent`
  half of the setting has nothing to gate.
- **Sound level** (`sound.turn_end`, `sound.attention_required`, `sound.max`;
  FX `applySoundLevelNow`): Left/Right cycles `off` → `on` → `max` → `off`
  (wrapping, as `cycleChange`), saves the three `sound.*` switches, and shows
  the right-hand note `sound: <level>` without a `»` line; the note stays on
  the statusline after the overlay closes. XFX sounds the terminal bell (`BEL`)
  when a completed turn settles with the level not `off` — FX's portable cue
  (its `sound.zig` emits the bell on Linux/unsupported and plays an embedded
  chime through `afplay` on macOS); XFX carries no chime, and `max` has no
  extra cue because XFX has no max-only notification site. The saved level and
  note are what the capture checks (G19); the bell is not a screen cell.
- **Rex session names** (`rex_session_rename`; FX `app_commands.zig`
  `applyRexSessionRenameNow`, `app_session_runtime.zig` `requestRexRename` →
  `src/core/rex_rename/renamer.zig`): FX only uses it to ask the external `rex`
  CLI to rename the Rex session after the chat title when FX runs in a Rex tab
  (`REX_BIN_DIR`/`REX_BLOCK`/`REX_SERVER` present and Rex allows agent renames);
  it is not a model request. XFX has no Rex integration: Left/Right toggles
  and saves `rex_session_rename` and adds `» Rex session names: saved to
  global settings (scope=global)` (G20); the value has no runtime effect until
  a Rex integration exists, and is documented here as such rather than left
  silently inert.
## Model controls: reasoning effort, Fast/Ultrafast and the provider catalog (XFX-2 model controls lane)

`src/tui/catalog.xsh` holds the provider model catalog the TUI lists and the capability
rules FX applies to a model (`src/core/config/model_capabilities.zig`,
`src/core/gateway/model_catalog.zig`):

- **Catalog sources.** The profile's declared models come first, in `model_metadata` key
  order (`json.declared_keys` on the settings text keeps the written order), each with
  the reasoning levels its `reasoning_efforts` object lists (also its key order) and its
  `context_window`. The provider's own list is merged in: on the AI Gateway route
  (`vercel-ai-gateway`) the gateway catalog `GET <base_url origin>/coding-agent/v1/models`
  (FX's `models_path`; entries carry `reasoning_options[].values` for levels, a
  `fast_options` toggle or `pricing` for Fast mode, and an OpenAI-priced
  `pricing.service_tiers.ultrafast` for Ultrafast mode), and on a configured connection
  with `fetch_models: true` the OpenAI-style `GET <base_url>/models` id list
  (`{data:[{id}]}` or a bare array, deduplicated in the server's order), appended after
  the declared models as FX's `load_models` does. A failed or refused request leaves the
  declared models (FX's `ConfiguredCatalog` fallback), so the picker still opens.
- **Capabilities.** Levels drive `/effort`, the `/model` effort column, the settings
  Reasoning effort row and the statusline effort label through FX's `effectiveEffortIn`:
  the saved wish when the model lists it, else the highest listed level at or below it
  on FX's ladder `none<minimal<low<medium<high<xhigh<max`, else the lowest listed level,
  else the model's default (no effort sent). Fast mode is offered only for a model whose
  catalog entry declares it, so never on a configured chat-completions connection (as in
  FX); Ultrafast only on the gateway route for an `openai/` model whose entry is priced
  for the tier (`ultrafastSupported`). A `-fast` model shows the Fast mark always and a
  pick's speed reads `fast`. On the gateway route a model with no declared context window
  takes FX's built-in size (`vercel_model_policy.contextWindowSize`: OpenAI GPT-5+ 256K,
  the o-series 200K, other OpenAI ids 128K, Anthropic Opus/Sonnet/Fable 4.6+ 1M and
  other Anthropic ids 200K, xAI 131072, Google 1M).
- **Wire.** `identity.Effort` gains `Auto` (FX's `auto`/`adaptive`/`default`: no effort
  sent on the gateway and subscription routes; the chat-completions route keeps XFX's
  `low` default) and `Named(level)` for a level a catalog declares. A saved `effort`
  setting or turn config parses through `effort_of_any`; CLI flags stay strict
  (`unknown --effort`). `identity.Ask` and `step.Config` carry `fast_mode` and
  `ultrafast_mode` (`step.ask_of` round-trips them for replay). The AI Gateway request
  body now carries FX's fields: top-level `reasoning` only for a named effort,
  `providerOptions.gateway.speed = "fast"` for Fast mode, and for Ultrafast
  `providerOptions.gateway.only = ["openai"]` with
  `providerOptions.openai.serviceTier = "ultrafast"` (and no `speed`); `providerOptions`
  is omitted when neither mode is on. Chat Completions keeps `reasoning_effort` (the
  level, or `low` for auto); the subscription route names `reasoning.effort` only when
  the effort is not automatic.
- **`/effort`** (G14). With no argument it opens FX's effort menu: `Effort N  <model>`,
  a blank row, then `  default  current` and the model's levels with `current` on the
  effort in use (at indent + widest label + 2), the selected row bold `fg=255`, the
  hint `↑↓ navigate     enter use     esc close`. A model that declares no levels shows
  the status note `effort: <model> has no levels to choose from`. Enter applies the
  selected row, saves `effort` (`default` saves `auto`) and announces
  `» Reasoning effort set to <level> for <model>` (FX's `selectEffort`; no extra saved
  line when the write succeeds). `/effort <level>` applies a listed level, or shows FX's
  note: `effort: <level> is not available for <model>; levels: default, …` for a level
  the model lacks, and `effort: levels for <model>: default, …` for a word that is not a
  level name.
- **`/model`'s effort and speed columns** (G13). Enter in the `/model` overlay on a
  model with reasoning levels closes the overlay, writes `/model <id> ` into the
  composer and opens the inline effort column: `default` and the model's levels at the
  composer's cell column, the selected row bold, no header or hint row (six rows
  reserved as FX's `max_model_picker_rows`, unused rows blank between the column and the
  bottom divider); Up/Down move, PageUp/PageDown page the rows (FX's picker page
  step), typing filters by the tail of the composer text, Esc closes; a key the column
  does not use (Ctrl+O and other shortcuts) closes it and keeps its own meaning. The
  statusline previews the picked model and the highlighted level. Enter on an effort
  row of a model with a speed advances to the speed column (`normal`, `fast`,
  `ultrafast`) under `/model <id> <effort> `; otherwise it commits the pick as FX's
  `finishPickerChoiceFrom` does: the model, effort (the saved wish is kept when the
  person did not move off the highlighted level, FX's `untouched_effort`), Fast and
  Ultrafast state apply, save in one patch (`models.<provider>`, `provider`, `effort`,
  `fast_mode`, `ultrafast_mode`, `fast_mode_model_bound: true`) and announce
  `» Switched to <model> (effort: <effective level>, speed: <normal|fast|ultrafast>)`; a
  model with no levels and no speed applies directly. When the launch model came from a
  process override (`FX_MODEL`, `--model`, `--provider`) the picker's save adds FX's
  `» model picker: saved to global settings (scope=global); fresh sessions here use
  higher-precedence model=process_override` line.
- **Fast and Ultrafast modes** (G15). `/fast [on|off]` toggles or sets Fast mode with
  FX's status note `fast: on|off` (a model without Fast mode:
  `fast: This model does not come with a fast mode.`; anything else: `✗ usage: /fast
  [on|off]`). The settings overlay's Fast mode and Ultrafast mode rows offer `off`/`on`
  when the model supports the mode or it is on, and Left/Right toggles them. Fast on
  turns Ultrafast off and Ultrafast on turns Fast off; Ultrafast shows FX's note
  `ultrafast: requested on|off`. Both apply to the run at once and save
  `fast_mode`/`ultrafast_mode` (with the bound flag) only when the launch model is not a
  process override (FX's `savesModeChange`). The statusline shows `⚡︎` after the model
  and effort, `fg=245` for Fast and truecolor `#ffcc00` (or `fg=220` without truecolor)
  for Ultrafast. The fake gateway confirms the tier a request asked for in its finish
  event's `providerMetadata.gateway.serviceTier`, so FX's unconfirmed-Ultrafast warning
  row is not triggered.
- **Settings and persistence.** `src/tui/settings_file.xsh` gains `ultrafast_mode` in
  `Values`, `set_model_pick` (the picker/speed patch above, unknown keys kept) and
  `set_effort` (`auto` or the level name).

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
- `compare.ts`: every wait and key override is gone. The M05/M06 overrides were
  removed by the screen lane (XFX emits FX's own text: `Full access enabled: fx
  permission checks disabled`, `permissions: mode set to ask`, `permissions:
  permissions reset to ask, session grants cleared`, and the `·`-separated
  statusline the M06 waits match); the streaming/tools lane removed the
  T02/T03 cancelled-row override (`cancelled |` → `Cancelled · What can fx do
  differently?`) and the S04 approval-panel override (`allow shell? [y/n]` and
  key `y` → `Permission needed · Choose one` and key `1`).
- `gateway.ts`: the chat fake answers a request whose body names the
  `permission_decision` tool with the same `clear` classifier reply FX's
  capture gateway serves (`permission_decision_1`, `{risk, decision:
  "clear", rationale}`), and counts it in `classifierCount()`; before, the fake
  answered 500 because XFX had no classifier.
- `xfx_driver.ts`: `resize` no longer settles after sending `WINCH`. The
  checkpoint that follows takes its own quiet window, as FX's capture resize
  does, so a mid-turn resize checkpoint lands on the first repaint at the new
  size (T04) instead of a later blink frame.
- `cases.ts` / `capture.ts` / `compare.ts` / `gateway.ts` / `driver.ts` /
  `xfx_driver.ts` (pickers lane): a case may name the provider catalog its fake
  serves (`models`); the FX gateway lists it at `/coding-agent/v1/models`, the
  XFX chat gateway at `/v1/models`, and XFX's profile `model_metadata` declares
  every listed model so both programs see the same model rows. No wait or key
  overrides were added for the four new cases.
- `cases.ts`/`capture.ts`/`compare.ts`: `preSession` accepts `turns` (a list of
  `{prompt, replies, waitFor}`) so a case can seed a multi-turn session with
  tool calls through each program's own session interface (T13); a seed passing
  `--full-access` runs XFX's bare full-access default. `--wait-ms` also raises
  the launch-readiness wait for the seeded session, as it does for a case run.
- `expect.ts`: the turn-summary duration rule also zeroes the duration digits
  of a recap-led restored summary (`  1 file changed +4 -1 · ran 1 command · 1s
  (↑8 ↓20)` → `… · 0s (…)`, recap kept): FX's restored summary shows the
  stored turn duration, which varies from run to run.

- `cases.ts` / `gateway.ts` / drivers (model controls lane): a case may name each
  catalog model's capabilities (`catalog`: reasoning levels, Fast, Ultrafast),
  which the fake serves as AI Gateway catalog entries at
  `/coding-agent/v1/models` (FX and XFX's gateway route) and echoes in
  `/v1/models`; a case may also run XFX on a loopback AI Gateway connection
  (`xfxProvider: "gateway"`: profile `provider: "gateway"`,
  `protocol: "vercel-ai-gateway"`, loopback `base_url`) whose chat endpoint is
  `/v4/ai/language-model`, the same fake and protocol FX runs on. The gateway
  route's reply echoes the tier a request asked for in its finish event
  (`providerMetadata.gateway.serviceTier`), so FX's unconfirmed-Ultrafast warning
  does not depend on how fast the host is. The new cases assert on
  `settings.json` and the recorded request bodies inside the case script (the
  same assertions run during the FX recording and the XFX compare): the pick's
  saved `effort`/`models.<provider>`/`fast_mode_model_bound`, the override run's
  unsaved `fast_mode`, and the gateway body's `reasoning`,
  `providerOptions.gateway.speed`/`only` and `providerOptions.openai.serviceTier`.
  No wait or key overrides were added.


## Reproduce

```sh
cd ~/repos/xfx/.work/wt/xfx2-streaming-tools
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --check \
  --only S01-markdown-rendering,S02-coding-turn-full-access,S03-tool-error-and-shell-output,S04-approval-shell-ask,S05-question-tool,S06-streaming-partial,S07-provider-error,S08-retry-recovers,M07-auto-classifier-shell,T01-steer-mid-turn,T02-cancel-escape,T03-cancel-ctrl-c,T04-resize-mid-turn
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --check \
  --only G01-boot-idle-80x24,G02-boot-idle-160x40,M01-full-access-idle,M02-yolo-alias-idle,M03-ask-idle,M04-auto-idle,M05-permissions-switching,M06-shift-tab-mode-cycle,C01-compose-wrap-edit-multiline,C02-bracketed-paste,C03-prompt-history-recall,C04-external-editor,T10-wide-narrow-reflow,T11-quit-ctrl-c-restore
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --check \
  --only G10-picker-applies-model,G11-settings-toggle-persists,G12-theme-from-file,T12-fork-enter
PATH=$HOME/.local/bin:$PATH bun dev/parity/compare.ts --check \
  --only G13-model-picker-effort-persist,G14-effort-command,G15-fast-mode-settings,G16-provider-catalog
XSH_MODULE_PATH="$PWD/src:$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a" \
  XSH_PREPARED_CACHE=off .work/tmp/xsh/target/debug/xsht test --jobs 2 tests/tui.xsh tests/tui-pickers.xsh tests/tui-permissions.xsh tests/tui-session.xsh tests/tui-qualification.xsh tests/tui-model-controls.xsh
```

`tests/tui.xsh` unit-tests the style, composer, screen, view and terminal
modules plus the settings updater, theme scanner/parser, workspace identity and
`store.fork`; `tests/tui-pickers.xsh` drives `/settings`, `/model`, theme files
and `/fork` over a PTY and checks `settings.json` (unknown keys kept), the
provider requests' model and the fork's journal; `tests/tui-qualification.xsh`, `tui-permissions.xsh`,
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

The streaming/tools lane updated `tests/tui.xsh` (36 tests: streaming/steer
screen events, Markdown/story/view/panel rendering), `tests/tui-permissions.xsh`
(approval panel text and keys, `ask_user_question` in the tool list, the
auto-mode safety-review request, and a fresh panel wait for the second prompt)
and `tests/tui-session.xsh` (the approval panel replaces `allow read note.txt?
[y/n]`). Every PTY-reading TUI test (`tui-compaction`, `tui-navigation`,
`tui-permissions`, `tui-qualification`, `tui-session`,
`auto-compaction-surfaces`, `journal-segments-surfaces`) now decodes pty reads
with `tui.input.utf8_split`, carrying an incomplete UTF-8 tail between reads:
a read that ends inside a multi-byte character used to drop the whole chunk
(`bytes.utf8() ?? ""`), which lost the approval panel rows deterministically
once the panel's frame aligned a character across the 1 KiB pty reads.
