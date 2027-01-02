use fs
use json
use permission.mode as pmode
use session.store as store
use tui.commands as commands
use tui.input
use tui.overlay
use tui.screen
use tui.settings_file as settings_file
use tui.story
use tui.style
use tui.term
use tui.themes as themes
use tui.view
use tui.workspace as workspace

proc chrome(mode: pmode.Mode) -> view.Chrome {
  view.Chrome(mode:, model: "openai/gpt-5", context_window: 256000, effort: null)
}

proc texts(frame: view.Frame) -> List[Str] {
  [style.row_text(row) for row in frame.rows]
}

test tui_style_wraps_and_clips_by_cells {
  let draft = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi"
  let rows = style.wrap(draft, 78, style.plain())
  assert style.row_text(rows[0]) == "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi"
  assert style.row_text(rows[1]) == "omicron pi rho sigma tau upsilon phi"
  assert style.cells("世界") == 4 and style.cells("héllo") == 5 and style.cells("😀") == 2
  assert style.cells("𝒇x") == 2
  # a word wider than the row breaks at the cell limit
  let broken = style.wrap("abcdefghij", 4, style.plain())
  assert [style.row_text(row) for row in broken] == ["abcd", "efgh", "ij"]
  # clipping cuts spans at the cell boundary
  let row = style.append(style.span("┃", style.colour(255)), " hello", style.plain())
  assert style.row_text(style.clipped(row, 4)) == "┃ he"
  assert style.row_width(style.clipped(row, 4)) == 4
  # SGR encodes attributes and 256-colour foregrounds
  let styled = style.append(style.span("hi", style.strong()), " there", style.colour(245))
  assert style.ansi(styled) == "\u{1b}[0;1mhi\u{1b}[0m\u{1b}[0;38;5;245m there\u{1b}[0m"
}

test tui_view_idle_layout_matches_fx {
  let frame = view.compose(screen.empty(), "", 0, 80, 24, chrome(pmode.Auto), false)
  let rows = texts(frame)
  assert rows[0] == "𝒇x v0.0.21 · Run /help for commands"
  assert rows[1] == ""
  assert rows[2] == "┃"
  assert rows[3] == ""
  assert rows[4] == "auto · gpt-5 · ?/256k · auto80%"
  assert frame.rows.len() == 5
  assert frame.cursor_row == 2 and frame.cursor_col == 2 and frame.cursor_visible
  assert frame.rows[0][0].text == "𝒇x" and frame.rows[0][0].style == style.strong()
  assert frame.rows[0][1].style == style.colour(245)
  assert frame.rows[2][0].style == style.colour(255)
  assert frame.rows[4][0].text == "auto" and frame.rows[4][0].style == style.colour(252)
  assert frame.rows[4][1].style == style.colour(245)
}

test tui_view_mode_labels_and_notes {
  let ask = view.compose(screen.empty(), "", 0, 100, 24, chrome(pmode.Ask), false)
  assert texts(ask)[4] == "ask · gpt-5 · ?/256k · auto80%"
  assert ask.rows[4].len() == 1 and ask.rows[4][0].style == style.colour(245)

  let full = view.compose(screen.empty(), "", 0, 100, 24, chrome(pmode.FullAccess), false)
  assert texts(full)[4] == "full access · gpt-5 · ?/256k · auto80%            Full access enabled: fx permission checks disabled"
  assert full.rows[4][-1].style == style.colour(252)

  # a transient note is right-aligned; the full-access banner keeps its place over it
  var noted = screen.apply(screen.empty(), .ShowNote("permissions: mode set to ask"))
  let auto = view.compose(noted, "", 0, 100, 24, chrome(pmode.Auto), false)
  let note_row = "auto · gpt-5 · ?/256k · auto80%" + " ".repeat(41)? + "permissions: mode set to ask"
  assert texts(auto)[4] == note_row
  let covered = view.compose(noted, "", 0, 100, 24, chrome(pmode.FullAccess), false)
  assert texts(covered)[4].ends_with("Full access enabled: fx permission checks disabled")

  # the armed quit cue owns the statusline row
  let armed = view.compose(screen.empty(), "", 0, 80, 24, chrome(pmode.Auto), true)
  assert texts(armed)[4] == "press ctrl+c again to exit"

  # the danger banner keeps its place at narrow widths and the statusline fits beside it
  let narrow = view.compose(screen.empty(), "", 0, 80, 24, chrome(pmode.FullAccess), false)
  assert texts(narrow)[4] == "full access · gpt-5 · ?/256k  Full access enabled: fx permission checks disabled"
  var credited = screen.apply(screen.empty(), .Submitted("hello"))
  credited = screen.apply(credited, .Replied("replies settle the turn"))
  credited = screen.apply(credited, .Settled(screen.EndTurn, 0, 3, 5, ""))
  let narrow_used = view.compose(credited, "", 0, 60, 20, chrome(pmode.Auto), false)
  assert texts(narrow_used)[-1] == "auto · gpt-5 · 0k/256k 0% · CH? · auto80% · in3 · ↓5 · cost?"
  let narrow_full = view.compose(credited, "", 0, 80, 24, chrome(pmode.FullAccess), false)
  assert texts(narrow_full)[-1] == "full access · gpt-5 · 0k/256… Full access enabled: fx permission checks disabled"
}

test tui_view_composer_wraps_multiline_with_cursor {
  let draft = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi"
  let frame = view.compose(screen.empty(), draft, draft.count_chars(), 80, 24, chrome(pmode.Auto), false)
  let rows = texts(frame)
  assert rows[2] == "┃ alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi"
  assert rows[3] == "┃ omicron pi rho sigma tau upsilon phi"
  assert rows[4] == ""
  assert rows[5] == "auto · gpt-5 · ?/256k · auto80%"
  assert frame.cursor_row == 3 and frame.cursor_col == 38
  assert frame.rows[3][0].style == style.colour(255)

  # Ctrl+J grows the composer and the statusline moves down with it
  let multiline = "┃ first"
  let second = "first\nsecond line 世界"
  let grown = view.compose(screen.empty(), second, second.count_chars(), 80, 24, chrome(pmode.Auto), false)
  let grown_rows = texts(grown)
  assert grown_rows[2] == multiline
  assert grown_rows[3] == "┃ second line 世界"
  assert grown_rows[5] == "auto · gpt-5 · ?/256k · auto80%"
  assert grown.cursor_row == 3 and grown.cursor_col == 18
}

test tui_view_prompt_reply_summary_and_statusline {
  var state = screen.empty()
  state = screen.apply(state, .Submitted("hello"))
  state = screen.apply(state, .Replied("replies settle the turn"))
  state = screen.apply(state, .Settled(screen.EndTurn, 0, 3, 5, ""))
  let frame = view.compose(state, "", 0, 80, 24, chrome(pmode.Auto), false)
  let rows = texts(frame)
  assert rows[0] == "𝒇x v0.0.21 · Run /help for commands"
  assert rows[2] == "┃ hello"
  assert rows[4] == "  replies settle the turn"
  assert rows[6] == "  0s (↑2 ↓5)"
  assert rows[8] == "┃"
  assert rows[10] == "auto · gpt-5 · 0k/256k 0% · CH? · auto80% · in3 · ↓5 · cost?"
  assert frame.rows[2][0].style == style.colour(255)
  assert frame.rows[2].len() == 3 and frame.rows[2][1].text == " " and frame.rows[2][2].style == style.strong()
  assert frame.rows[6][0].style == style.colour(245)
  assert frame.cursor_row == 8 and frame.cursor_col == 2
}

test tui_view_reply_wraps_and_styles_at_narrow_width {
  var state = screen.empty()
  state = screen.apply(state, .Submitted("reflow"))
  state = screen.apply(state, .Replied("A paragraph with **bold** words and a long sentence that wraps at one twenty columns and then again when the terminal narrows to sixty columns."))
  state = screen.apply(state, .Settled(screen.EndTurn, 0, 3, 5, ""))
  let wide = view.compose(state, "", 0, 120, 32, chrome(pmode.Auto), false)
  let wide_rows = texts(wide)
  assert wide_rows[4] == "  A paragraph with bold words and a long sentence that wraps at one twenty columns and then again when the terminal"
  assert wide_rows[5] == "  narrows to sixty columns."
  assert wide_rows[7] == "  0s (↑2 ↓5)"
  assert wide_rows[9] == "┃"
  assert wide_rows[11] == "auto · gpt-5 · 0k/256k 0% · CH? · auto80% · in3 · ↓5 · cost?"
  # the bold run covers exactly `bold`
  let bold = [span for span in wide.rows[4] if span.style.bold]
  assert bold.len() == 1 and bold[0].text == "bold"

  let narrow = view.compose(state, "", 0, 60, 20, chrome(pmode.Auto), false)
  let narrow_rows = texts(narrow)
  assert narrow_rows[4] == "  A paragraph with bold words and a long sentence that wraps"
  assert narrow_rows[5] == "  at one twenty columns and then again when the terminal"
  assert narrow_rows[6] == "  narrows to sixty columns."
  assert narrow_rows[8] == "  0s (↑2 ↓5)"
  assert narrow_rows[10] == "┃"
  assert narrow_rows[12] == "auto · gpt-5 · 0k/256k 0% · CH? · auto80% · in3 · ↓5 · cost?"
}

test tui_view_scrolls_transcript_when_it_overflows {
  var state = screen.empty()
  for index in range(40) {
    state = screen.apply(state, .ShowNotice(f"line {index}"))
  }
  let frame = view.compose(state, "", 0, 40, 10, chrome(pmode.Auto), false)
  assert frame.rows.len() == 10
  # the footer stays and the last transcript rows scroll above it
  assert style.row_text(frame.rows[7]) == "┃"
  assert style.row_text(frame.rows[9]).starts_with("auto · gpt-5")
  assert frame.cursor_row == 7
}

test tui_view_keeps_scrolled_transcript_after_room_returns {
  var state = screen.empty()
  state = screen.apply(state, .ShowSystem("k", "v"))
  # 4 transcript rows (welcome, blank, notice, blank); 5 rows high leaves 2 for them.
  let small = view.compose(state, "", 0, 80, 5, chrome(pmode.Auto), false)
  assert small.scroll_top == 2, f"{small.scroll_top}"
  assert style.row_text(small.rows[0]) == "» k: v"
  # A taller frame keeps the offset: the welcome header stays above the view.
  let tall = view.compose(state, "", 0, 80, 24, chrome(pmode.Auto), false, null, small.scroll_top)
  assert tall.scroll_top == 2
  assert style.row_text(tall.rows[0]) == "» k: v"
  assert style.row_text(tall.rows[1]) == ""
  assert style.row_text(tall.rows[2]) == "┃"
  assert style.row_text(tall.rows[4]).starts_with("auto · gpt-5")
  assert tall.cursor_row == 2
  # Without the offset the whole transcript shows from row 0 again.
  let fresh = view.compose(state, "", 0, 80, 24, chrome(pmode.Auto), false)
  assert style.row_text(fresh.rows[0]).starts_with("𝒇x v0.0.21")
  # New output still scrolls the tail into view.
  for index in range(20) {
    state = screen.apply(state, .ShowNotice(f"line {index}"))
  }
  let grown = view.compose(state, "", 0, 80, 10, chrome(pmode.Auto), false, null, 2)
  assert grown.scroll_top > 2
  assert style.row_text(grown.rows[7]) == "┃"
  assert style.row_text(grown.rows[9]).starts_with("auto · gpt-5")
  assert grown.cursor_row == 7
}

test tui_input_decodes_text_and_controls {
  let decoded = input.decode("", "hi\r\u{7f}\u{3}\u{4}\u{7}")
  assert decoded.rest == ""
  assert decoded.keys == [input.Insert("h"), input.Insert("i"), input.Enter, input.Backspace, input.Interrupt, input.Eof, input.Editor]
  let controls = input.decode("", "\u{1}\u{5}\u{2}\u{6}\u{10}\u{e}\u{15}\u{b}\u{17}")
  assert controls.keys == [input.Home, input.End, input.Left, input.Right, input.Up, input.Down, input.ClearLine, input.KillLine, input.BackWord]
  # Ctrl+J inserts a newline; Enter submits
  assert input.decode("", "\n").keys == [input.Newline]
  assert input.decode("", "\r").keys == [input.Enter]
}

test tui_input_decodes_escape_sequences {
  let esc = "\u{1b}"
  let arrows = input.decode("", esc + "[A" + esc + "[B" + esc + "[C" + esc + "[D" + esc + "[H" + esc + "[F" + esc + "[3~" + esc + "[5~" + esc + "[6~" + esc + "OH" + esc + "OF")
  assert arrows.rest == ""
  assert arrows.keys == [input.Up, input.Down, input.Right, input.Left, input.Home, input.End, input.Delete, input.PageUp, input.PageDown, input.Home, input.End]
  let partial = input.decode("", esc + "[")
  assert partial.keys.is_empty()
  assert partial.rest == esc + "["
  let finished = input.decode(partial.rest, "A")
  assert finished.keys == [input.Up] and finished.rest == ""
  let lone = input.decode("", esc)
  assert lone.keys.is_empty() and lone.rest == esc
  let flushed = input.flush(lone.rest)
  assert flushed.keys == [input.Escape] and flushed.rest == ""
  # kitty keyboard protocol CSI-u keys
  assert input.decode("", esc + "[13u").keys == [input.Enter]
  assert input.decode("", esc + "[9;2u").keys == [input.BackTab]
  assert input.decode("", esc + "[127u").keys == [input.Backspace]
}

test tui_input_decodes_bracketed_paste_multiline {
  let esc = "\u{1b}"
  let first = input.decode("", esc + "[200~hello\nwor")
  assert first.keys.is_empty()
  let done = input.decode(first.rest, "ld" + esc + "[201~")
  assert done.keys == [input.Paste("hello\nworld")]
  assert done.rest == ""
  let wide = input.decode("", esc + "[200~héllo 世界\nsecond line 😀" + esc + "[201~")
  assert wide.keys == [input.Paste("héllo 世界\nsecond line 😀")]
  let crlf = input.decode("", esc + "[200~a\r\nb" + esc + "[201~")
  assert crlf.keys == [input.Paste("a\nb")]
  let stray = input.decode("", esc + "[201~ok")
  assert stray.keys == [input.Insert("o"), input.Insert("k")]
}

test tui_input_retains_split_utf8_across_reads {
  let title = bytes.from_text("世界")
  let first = input.feed(input.empty_pending(), bytes.concat([bytes.from_text("> second line "), title.slice(offset: 0, length: 2)]))
  assert [key for key in first.decoded.keys if key is input.Insert(_)].len() == 14
  assert first.rest.bytes.len() == 2 and first.rest.text == ""
  let second = input.feed(first.rest, bytes.concat([title.slice(offset: 2, length: 4), bytes.from_text("!")]))
  assert second.decoded.keys == [input.Insert("世"), input.Insert("界"), input.Insert("!")]
  assert second.rest.bytes.len() == 0
  # a four-byte emoji split 2+2 and 1+3 reassembles too
  let emoji = bytes.from_text("😀")
  let first_half_emoji = input.feed(input.empty_pending(), bytes.concat([bytes.from_text("ok "), emoji.slice(offset: 0, length: 2)]))
  assert first_half_emoji.rest.bytes.len() == 2
  let restored_emoji = input.feed(first_half_emoji.rest, emoji.slice(offset: 2, length: 2))
  assert restored_emoji.decoded.keys == [input.Insert("😀")] and restored_emoji.rest.bytes.len() == 0
  let one_byte = input.feed(input.empty_pending(), emoji.slice(offset: 0, length: 1))
  assert one_byte.rest.bytes.len() == 1
  let rest_three = input.feed(one_byte.rest, emoji.slice(offset: 1, length: 3))
  assert rest_three.decoded.keys == [input.Insert("😀")] and rest_three.rest.bytes.len() == 0
  # a lone trailing escape stays pending across a timeout, a partial character does not flush
  let escaped = input.feed(input.empty_pending(), bytes.from_text("\u{1b}"))
  assert escaped.decoded.keys.is_empty() and escaped.rest.text == "\u{1b}"
  let flushed = input.flush_incomplete(escaped.rest)
  assert flushed.decoded.keys == [input.Escape] and flushed.rest.text == ""
}

test tui_input_composer_edits_multiline_text {
  var composer = input.insert(input.empty(), "hello")
  composer = input.left(composer)
  composer = input.insert(composer, "X")
  assert composer.text == "hellXo" and composer.cursor == 5
  composer = input.backspace(composer)
  assert composer.text == "hello" and composer.cursor == 4
  composer = input.delete(composer)
  assert composer.text == "hell" and composer.cursor == 4
  composer = input.newline(composer)
  assert composer.text == "hell\n" and composer.cursor == 5
  composer = input.insert(composer, "second")
  assert composer.text == "hell\nsecond"
  composer = input.home(composer)
  assert composer.cursor == 5
  composer = input.end(composer)
  assert composer.cursor == 11
  composer = input.left(composer)
  composer = input.home(composer)
  assert composer.cursor == 5
  composer = input.backspace(composer)
  assert composer.text == "hellsecond" and composer.cursor == 4
  composer = input.clear(composer)
  assert composer.text == "" and composer.cursor == 0
}

test tui_input_composer_word_delete_and_line_kills {
  var composer = input.insert(input.empty(), "hello world")
  composer = input.back_word(composer)
  assert composer.text == "hello " and composer.cursor == 6
  composer = input.insert(composer, "there world")
  composer = input.kill_line(composer)
  assert composer.text == "hello there world" and composer.cursor == 17
  composer = input.home(composer)
  composer = input.insert(composer, "X")
  composer = input.kill_line(composer)
  assert composer.text == "X" and composer.cursor == 1
  composer = input.insert(composer, "ab")
  composer = input.clear_line(composer)
  assert composer.text == "" and composer.cursor == 0
  let two_lines = input.insert(input.empty(), "one\ntwo\nthree")
  assert input.home(two_lines).cursor == 8
  assert input.end(two_lines).cursor == 13
  let at_start = input.insert(input.insert(input.empty(), "x\n"), "yz")
  assert input.end(at_start).cursor == 4 and input.home(at_start).cursor == 2
  assert input.clear_line(at_start).text == "x\n"
  assert input.kill_line(input.left(input.left(input.insert(input.insert(input.empty(), "ab"), "cd")))).text == "ab"
  assert input.clear_line(input.end(two_lines)).text == "one\ntwo\n"
  assert input.kill_line(two_lines).text == "one\ntwo\nthree"
}

test tui_input_composer_history_semantics {
  var composer = input.empty()
  composer = input.insert(composer, "first prompt")
  composer = input.submit(composer)
  composer = input.insert(composer, "second prompt")
  composer = input.submit(composer)
  assert composer.history == ["first prompt", "second prompt"]
  composer = input.insert(composer, "draft")
  # first Up recalls the newest prompt with the cursor at its end
  let up1 = input.move_vertical(composer, 80, true)
  assert up1.text == "second prompt" and up1.cursor == 13 and up1.position == 1
  # second Up moves the cursor to the draft start, text unchanged
  let up2 = input.move_vertical(up1, 80, true)
  assert up2.text == "second prompt" and up2.cursor == 0 and up2.position == 1
  # third Up recalls the older prompt
  let up3 = input.move_vertical(up2, 80, true)
  assert up3.text == "first prompt" and up3.cursor == 12 and up3.position == 0
  # Down goes newer, then back to the saved draft
  let down1 = input.move_vertical(up3, 80, false)
  assert down1.text == "second prompt" and down1.cursor == 13 and down1.position == 1
  let down2 = input.move_vertical(down1, 80, false)
  assert down2.text == "draft" and down2.cursor == 5 and down2.position == -1
  # a multiline draft moves between visual rows instead of browsing history
  var multiline = input.insert(input.empty(), "one")
  multiline = input.newline(multiline)
  multiline = input.insert(multiline, "two")
  let moved = input.move_vertical(multiline, 80, true)
  assert moved.text == "one\ntwo" and moved.cursor == 3
  let back = input.move_vertical(moved, 80, false)
  assert back.cursor == 7
}

test tui_input_composer_segments_and_cursor {
  let text = "alpha beta gamma\ndelta"
  let segs = input.segments(text, 10)
  assert segs.len() == 3
  assert input.row_text(text, segs[0]) == "alpha beta"
  assert input.row_text(text, segs[1]) == "gamma"
  assert input.row_text(text, segs[2]) == "delta"
  assert input.cursor_at(text, 10, 10) == input.Cursor(row: 0, col: 10)
  assert input.cursor_at(text, 11, 10) == input.Cursor(row: 1, col: 0)
  assert input.cursor_at(text, 16, 10) == input.Cursor(row: 1, col: 5)
  assert input.cursor_at(text, 17, 10) == input.Cursor(row: 2, col: 0)
  assert input.cursor_at(text, 22, 10) == input.Cursor(row: 2, col: 5)
  # wide characters take two cells
  let wide = "世界 ok"
  let wide_segs = input.segments(wide, 80)
  assert input.cursor_at(wide, 2, 80) == input.Cursor(row: 0, col: 4)
  assert input.row_text(wide, wide_segs[0]) == "世界 ok"
}

test tui_screen_folds_prompt_tools_and_usage {
  var state = screen.empty()
  assert state.entries.is_empty() and !state.busy
  state = screen.apply(state, .Submitted("read note"))
  assert state.busy and state.pending == 2
  assert state.usage.known and state.activity != null
  state = screen.apply(state, .ToolBegan("call-1", "read_file", {path: "note.txt"}))
  state = screen.apply(state, .ToolEnded("call-1", "completed", "ok line\nsecond"))
  state = screen.apply(state, .StepDone("answer\nline two", 5))
  state = screen.apply(state, .Settled(screen.EndTurn, 1, 12, 3, ""))
  assert !state.busy and state.activity == null
  assert state.entries[-2..] == [screen.Reply("answer\nline two"), screen.Summary(1, 2, 5, "")]
  assert state.usage == screen.Usage(inputs: 12, outputs: 3, context: 12, known: true)
  state = screen.apply(state, .Submitted("again"))
  state = screen.apply(state, .Settled(screen.Cancelled, 0, 4, 0, ""))
  assert state.entries[-1] == screen.CancelledNotice
  assert state.usage == screen.Usage(inputs: 16, outputs: 3, context: 16, known: true)
}

test tui_screen_streams_partial_text_and_token_progress {
  var state = screen.empty()
  state = screen.apply(state, .Submitted("stream it"))
  state = screen.apply(state, .Delta("First "))
  state = screen.apply(state, .Delta("**part**"))
  assert state.entries[-1] == screen.Streaming("First **part**")
  assert state.stream_open and state.activity != null
  # prompt "stream it" is 3 tokens; the partial reply estimates 4
  assert state.tokens == screen.Tokens(inputs: 3, outputs_settled: 0, estimate: 4)
  state = screen.apply(state, .StepDone("First **part**", 5))
  assert state.entries[-1] == screen.Reply("First **part**")
  assert state.tokens == screen.Tokens(inputs: 3, outputs_settled: 5, estimate: 0)
  state = screen.apply(state, .Settled(screen.EndTurn, 0, 3, 5, ""))
  assert state.entries[-1] == screen.Summary(0, 3, 5, "")
}

test tui_screen_steer_banks_the_partial_estimate {
  var state = screen.empty()
  state = screen.apply(state, .Submitted("first question"))
  state = screen.apply(state, .Delta("PARTIAL_STEER"))
  state = screen.apply(state, .Steer("steer message"))
  assert state.entries[-2..] == [screen.Reply("PARTIAL_STEER"), screen.Prompt("steer message")]
  assert state.steer_pending and !state.stream_open
  state = screen.apply(state, .Delta("ignored until the next request starts"))
  assert state.entries[-1] == screen.Prompt("steer message")
  state = screen.apply(state, .StreamStart)
  state = screen.apply(state, .Delta("AFTER_STEER_PARTIAL"))
  assert state.entries[-1] == screen.Streaming("AFTER_STEER_PARTIAL")
  assert state.tokens.outputs_settled == 4
  state = screen.apply(state, .StepDone("AFTER_STEER_PARTIAL", 5))
  state = screen.apply(state, .Settled(screen.EndTurn, 0, 3, 5, ""))
  assert state.entries[-1] == screen.Summary(0, 4, 9, "")
}

test tui_screen_tracks_permission_note_and_scroll {
  var state = screen.empty()
  state = screen.apply(state, .Submitted("write"))
  state = screen.apply(state, .PermissionAsked("req-1", "write_file", "note.txt"))
  assert state.permission == screen.Permission(id: "req-1", key: "write_file", path: "note.txt")
  state = screen.apply(state, .Resolved)
  assert state.permission == null
  state = screen.apply(state, .Errored("provider failed"))
  assert !state.busy and state.entries[-1] == screen.Failure("provider failed")
  state = screen.apply(state, .ShowNote("permissions: mode set to ask"))
  assert state.note == "permissions: mode set to ask"
  state = screen.apply(state, .Scrolled(5))
  assert state.scroll == state.entries.len()
  state = screen.apply(state, .Scrolled(-100))
  assert state.scroll == 0
  state = screen.apply(state, .Scrolled(500))
  assert state.scroll == state.entries.len()
  state = screen.apply(state, .ShowNotice("saved"))
  assert state.entries[-1] == screen.Notice("saved")
}

test tui_screen_prompt_tokens_match_fx_estimator {
  assert screen.prompt_tokens("hello") == 2
  assert screen.prompt_tokens("final prompt") == 4
  assert screen.prompt_tokens("reflow") == 2
  assert screen.prompt_tokens("first prompt") == 4
  assert screen.prompt_tokens("second prompt") == 4
  assert screen.prompt_tokens("héllo 世界\nsecond line 😀") == 8
  assert screen.prompt_tokens("") == 0
  assert screen.prompt_tokens("run a command") == 4
}

test tui_view_statusline_text_formats {
  assert view.compact_model("openai/gpt-5") == "gpt-5"
  assert view.compact_model("anthropic/claude-opus-4-7") == "opus 4-7"
  assert view.compact_model("local-model") == "local-model"
  assert view.token_count(5) == "5"
  assert view.token_count(1200) == "1.2k"
  assert view.token_count(12000) == "12k"
  assert view.duration_label(0) == "0s"
  assert view.duration_label(62) == "1m 2s"
}

test tui_term_round_trip_on_a_pty {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  assert term.window(pty.replica) == term.Size(cols: 80, rows: 24)
  unix.set_window_size(30, 100, fd: pty.replica)
  assert term.window(pty.replica) == term.Size(cols: 100, rows: 30)
  let saved = term.enter_raw(pty.replica)?
  let raw = unix.tty_attrs(pty.replica)?
  assert raw.raw and !raw.echo
  term.enter_screen(pty.replica)
  let frame = view.Frame(rows: [[style.Span(text: "hello", style: style.plain())]], cursor_row: 0, cursor_col: 5, cursor_visible: true)
  term.write(pty.replica, term.frame(frame))
  let ready = unix.poll_fd(pty.master, ["readable"], timeout_ms: 200)?
  assert !ready.is_empty()
  let painted = unix.read_fd(pty.master, 4096)?.utf8() ?? { |_| "" }
  # FX's mode sequences: kitty keyboard protocol and bracketed paste on, autowrap off, main screen
  assert painted.find("\u{1b}[>1u") != null
  assert painted.find("\u{1b}[?2004h") != null
  assert painted.find("\u{1b}[?7l") != null
  assert painted.find("\u{1b}[?1049h") == null
  assert painted.find("\u{1b}[2J\u{1b}[1;1Hhello\u{1b}[1;6H\u{1b}[?25h") != null
  let _ = unix.write_fd(pty.master, bytes.from_text("o\r"))?
  let pressed = term.read(pty.replica, input.empty_pending(), 200)?
  match pressed {
    term.Keys(decoded, rest) => {
      assert rest.text == "" and rest.bytes.len() == 0
      assert decoded.rest == ""
      assert decoded.keys == [input.Insert("o"), input.Enter]
    }
    term.Timeout(_) => fail "expected keys"
    term.Eof(_) => fail "expected keys"
  }
  let idle = term.read(pty.replica, input.empty_pending(), 20)?
  match idle {
    term.Timeout(_) => ()
    term.Keys(_, _) => fail "expected timeout"
    term.Eof(_) => fail "expected timeout"
  }
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}["))?
  let partial = term.read(pty.replica, input.empty_pending(), 200)?
  var pending = input.empty_pending()
  match partial {
    term.Keys(decoded, rest) => {
      assert decoded.keys.is_empty()
      assert decoded.rest == "\u{1b}["
      pending = rest
    }
    term.Timeout(_) => fail "expected partial keys"
    term.Eof(_) => fail "expected partial keys"
  }
  let _ = unix.write_fd(pty.master, bytes.from_text("A"))?
  let completed = term.read(pty.replica, pending, 200)?
  match completed {
    term.Keys(decoded, rest) => assert decoded.keys == [input.Up] and decoded.rest == "" and rest.text == ""
    term.Timeout(_) => fail "expected completed keys"
    term.Eof(_) => fail "expected completed keys"
  }
  # a UTF-8 character cut across reads is reassembled, not dropped
  let world = bytes.from_text("世")
  let _ = unix.write_fd(pty.master, world.slice(offset: 0, length: 1))?
  let first_half = term.read(pty.replica, input.empty_pending(), 200)?
  var held = input.empty_pending()
  match first_half {
    term.Keys(decoded, rest) => {
      assert decoded.keys.is_empty()
      held = rest
    }
    term.Timeout(_) => fail "expected partial character"
    term.Eof(_) => fail "expected partial character"
  }
  let _ = unix.write_fd(pty.master, world.slice(offset: 1, length: 2))?
  let whole = term.read(pty.replica, held, 200)?
  match whole {
    term.Keys(decoded, rest) => assert decoded.keys == [input.Insert("世")] and rest.bytes.len() == 0
    term.Timeout(_) => fail "expected whole character"
    term.Eof(_) => fail "expected whole character"
  }
  term.leave_screen(pty.replica)
  let leaving = unix.read_fd(pty.master, 4096)?.utf8() ?? { |_| "" }
  assert leaving.find("\u{1b}[?2004l") != null and leaving.find("\u{1b}[<u") != null and leaving.find("\u{1b}[?6l") != null
  assert leaving.find("\u{1b}[?7h") != null
  assert leaving.find("\u{1b}[?1049l") == null
  term.restore_raw(pty.replica, saved)
  let restored = unix.tty_attrs(pty.replica)?
  assert restored.raw == saved.raw and restored.echo == saved.echo
}

test tui_settings_file_updates_keep_unknown_keys_and_defaults {
  tempdir home {
    let fresh = settings_file.load(home)
    assert fresh.statusline_context and !fresh.statusline_session and !fresh.statusline_workspace
    assert fresh.slash_menu_categories and !fresh.collapse_tool_calls and !fresh.message_background
    assert fresh.session_titles and fresh.prompt_history and fresh.rex_session_rename
    assert fresh.sound_level == "off" and fresh.theme == null and fresh.permission_mode == null
    let original = """{"provider":"omlx","providers":{"omlx":{"protocol":"openai-chat-completions"}},"models":{"omlx":"m1"},"unknown":{"nested":[1,2]},"status_line":{"context":true}}"""
    (home / "settings.json").write(original)
    settings_file.set_bool(home, ["status_line", "session"], true)?
    settings_file.set_bool(home, ["prompt_history", "enabled"], false)?
    settings_file.set_bool(home, ["slash_menu_categories"], false)?
    settings_file.set_str(home, ["theme"], "mine")?
    settings_file.set_model(home, "omlx", "m2")?
    settings_file.set_permission_mode(home, "full-access")?
    let text = (home / "settings.json").read_text()?
    let decoded = json.decode(text)?.require(Map[Any])?
    # Unknown keys and nested settings the pickers do not touch survive.
    assert "unknown" in decoded, text
    assert "providers" in decoded, text
    let updated = settings_file.load(home)
    assert updated.statusline_context and updated.statusline_session
    assert !updated.prompt_history and !updated.slash_menu_categories
    assert updated.theme == "mine" and updated.models["omlx"] == "m2"
    assert updated.permission_mode == "full-access"
    assert "\"yolo_acknowledged\":true" in text, text
    # An absent file reads FX's defaults and the first update creates it.
    let other = home / "other"
    other.mkdir()
    settings_file.set_bool(other, ["status_line", "workspace"], true)?
    let created = (other / "settings.json").read_text()?
    assert "workspace" in created, created
    # A file that is not JSON fails without being replaced.
    let corrupt = home / "corrupt"
    corrupt.mkdir()
    (corrupt / "settings.json").write("{ not json\n")
    assert settings_file.set_bool(corrupt, ["status_line", "context"], false) is Err(_)
    assert (corrupt / "settings.json").read_text()? == "{ not json\n"
    # The window the profile's metadata declares, and its model list.
    assert settings_file.context_window(home, "omlx", "m2") == null
    assert settings_file.models_for(home, "omlx", "m2") == ["m2"]
  }
}

test tui_themes_scan_parse_and_resolve {
  tempdir home {
    let dir = home / "themes"
    dir.mkdir()
    (dir / "mine.json").write("""{"type":"dark","colors":{"hint":"#ff00ff","divider":{"fg":"#0f0","bold":true},"permission_auto":"#00ff00"}}""")
    (dir / "lighty.json").write("""{"type":"light","colors":{"hint":"#101010"}}""")
    (dir / "broken.json").write("{ not json")
    (dir / "bad.json").write("""{"type":"dark","colors":{"divider":"red"}}""")
    (dir / "geist.json").write("""{"type":"dark"}""")
    (dir / "off.json").write("""{}""")
    (dir / "Two Words.json").write("""{}""")
    let names = [item.name for item in themes.files(home)]
    assert names == ["bad", "broken", "geist", "lighty", "mine", "off", "Two Words"], json.encode(names)?
    let listed = themes.catalog(home)
    let rows = [f"{item.name}={item.description}" for item in listed]
    # A file named after a shipped theme replaces its row; files follow the built-ins.
    assert rows[0] == "off=the terminal's own colors"
    assert rows[1] == "fx=fx's own colors, the default"
    assert "geist=your file, dark" in rows, json.encode(rows)?
    assert "breadbin=light blue and lavender, like an 8-bit home computer" in rows
    assert "mine=your file, dark" in rows
    assert "broken=your file is not valid JSON" in rows
    assert "bad=your file is not a theme fx can read" in rows
    assert "off=your file has a name fx keeps for its own values" in rows
    assert "Two Words=your file has a name /theme can't take" in rows
    assert themes.valid_name("mine") and !themes.valid_name("") and !themes.valid_name("a/b")
    assert !themes.valid_name(".") and !themes.valid_name("..") and !themes.valid_name("a b")
    match themes.read_text("""{"type":"dark","colors":{"hint":"#f0f","selected_completion":{"fg":"#123456","bold":true}}}""") {
      Ok(parsed) => {
        assert !parsed.light
        assert parsed.colors["hint.fg"] == "#ff00ff"
        assert parsed.colors["selected_completion.fg"] == "#123456"
        assert parsed.colors["selected_completion.bold"] == "1"
      }
      Err(cause) => fail cause.message
    }
    match themes.read_text("""{"type":"dark","colors":{"divider":"red"}}""") {
      Ok(_) => fail "bad color accepted"
      Err(cause) => assert cause.message == "colors.divider \"red\" is not a color: use \"#RGB\", \"#RRGGBB\", or {\"fg\", \"bg\", \"bold\", \"italic\"}", cause.message
    }
    match themes.read_text("""{"colors":{"foreground":{"fg":"#fff","bold":true}}}""") {
      Ok(_) => fail "styled foreground accepted"
      Err(cause) => assert cause.message == "colors.foreground takes one color and no other style", cause.message
    }
    match themes.read_text("""{"type":"sideways","colors":{}}""") {
      Ok(_) => fail "bad type accepted"
      Err(cause) => assert cause.message == "type \"sideways\" must be \"dark\" or \"light\"", cause.message
    }
    match themes.resolve(home, "mine") {
      themes.Palette(p) => {
        assert p.name == "mine"
        assert p.hint.fg_hex == "#ff00ff"
        assert p.divider.fg_hex == "#00ff00" and p.divider.bold
        # `accent` follows `permission_auto` when the file sets only that.
        assert p.accent.fg_hex == "#00ff00"
        # Slots the file leaves out keep fx's own colours.
        assert p.statusline.fg == 245
      }
      else => fail "mine did not resolve"
    }
    match themes.resolve(home, "broken") {
      themes.Broken(reason) => assert reason == "is not valid JSON", reason
      else => fail "broken accepted"
    }
    match themes.resolve(home, "bad") {
      themes.Broken(reason) => assert "colors.divider \"red\" is not a color" in reason, reason
      else => fail "bad accepted"
    }
    match themes.resolve(home, "lighty") {
      themes.NotDark => ()
      else => fail "a light theme applied in a dark terminal"
    }
    match themes.resolve(home, "missing") {
      themes.Missing => ()
      else => fail "a missing theme resolved"
    }
    # A file named after a shipped theme loads as that name in place of the shipped one.
    match themes.resolve(home, "geist") {
      themes.Palette(p) => assert p.name == "geist" and p.statusline.fg_hex == null and p.hint.fg_hex == null
      else => fail "shadowed shipped theme did not resolve"
    }
    match themes.resolve(home, "fx") {
      themes.Palette(p) => assert p.name == "fx" and p.statusline.fg == 245
      else => fail "fx did not resolve"
    }
    let choices = themes.choices_text(home)
    assert choices == "off, fx, light, dark, breadbin, dotmatrix, beige, geist, lighty, or mine", choices
    let broken_path = themes.display_path(home, "broken")
    assert broken_path.ends_with("/themes/broken.json"), broken_path
  }
}

test tui_workspace_head_parse_and_identity {
  assert workspace.parse_head("ref: refs/heads/main\n") == "main"
  assert workspace.parse_head("ref: refs/heads/feature/x\n") == "feature/x"
  assert workspace.parse_head("ref: refs/tags/v1\n") == "refs/tags/v1"
  assert workspace.parse_head("0123456789abcdef0123456789abcdef01234567\n") == "detached:0123456789ab"
  assert workspace.parse_head("not a hash\n") == ""
  assert workspace.parse_head("") == ""
  tempdir home {
    let repo = home / "repo"
    let _ = (repo / ".git").mkdir(parents: true)?
    (repo / ".git/HEAD").write("ref: refs/heads/feature/statusline\n")
    let _ = (repo / "packages/app").mkdir(parents: true)?
    let inside = workspace.identity(f"{repo / "packages/app"}")
    assert inside.label == f"{repo / "packages/app"}"
    assert inside.branch == "feature/statusline"
    let plain = home / "plain"
    plain.mkdir()
    let outside = workspace.identity(f"{plain}")
    assert outside.label == f"{plain}"
  }
}

test tui_store_fork_copies_committed_turns {
  let workspace_path = "/tmp/fork-workspace"
  let source_id = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
  tempdir home {
    let s = store.begin(home, workspace_path, source_id, "omlx", "local-model", false)?
    store.pending(s, [{role: "user", content: "first prompt"}])
    let one: List[Any] = [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}]
    store.finish(s, one, [{prompt_tokens: 3, output_tokens: 5}])
    store.pending(s, [{role: "user", content: "second prompt"}])
    let two: List[Any] = [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}, {role: "user", content: "second prompt"}, {role: "assistant", content: "second reply"}]
    store.finish(s, two, [{prompt_tokens: 4, output_tokens: 6}])
    store.compact(s, store.CompactionRecord(summary: "summed up", summarized: 2, model: "local-model", provider: "omlx", usage: []))?
    assert store.fork_prompts(home, source_id)? == ["first prompt", "second prompt"]
    assert store.fork_title("first prompt") == "first prompt (fork)"
    assert store.fork_title("first prompt (fork)") == "first prompt (fork)"
    let fork_one = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
    let _ = store.fork(home, s, 1, fork_one, "first prompt", "local-model")?
    let summary = store.inspect(home, fork_one)?
    assert summary.turns == 1 and summary.title == "first prompt (fork)"
    assert summary.workspace == workspace_path and summary.provider == "omlx" and summary.model == "local-model"
    let fork_store = store.Store(home:, id: fork_one, workspace: workspace_path, provider: "omlx", model: "local-model")
    let totals = store.totals(fork_store)?
    assert totals.inputs == 3 and totals.outputs == 5
    let turns = store.turns_of(home, fork_one)?
    assert turns.len() == 1 and turns[0].status == "completed"
    let forked_history = store.history(fork_store)?
    assert forked_history.len() == 2
    # The fork is a real journal: it takes its next turn under the same model.
    let begun = store.begin(home, workspace_path, fork_one, "omlx", "local-model", true)?
    store.pending(begun, [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}, {role: "user", content: "third prompt"}])
    let three: List[Any] = [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}, {role: "user", content: "third prompt"}, {role: "assistant", content: "third reply"}]
    store.finish(begun, three, [{prompt_tokens: 7, output_tokens: 3}])
    let grown = store.inspect(home, fork_one)?
    assert grown.turns == 2
    # The source keeps its own turns and compaction, untouched by the fork.
    let source = store.inspect(home, source_id)?
    assert source.turns == 2 and source.title == ""
    assert store.totals(s)?.inputs == 7 and store.totals(s)?.outputs == 11
    # Forking the whole session copies the compaction's summary into the fork's history.
    let fork_all = "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3"
    let _ = store.fork(home, s, 2, fork_all, "first prompt", "local-model")?
    let all_store = store.Store(home:, id: fork_all, workspace: workspace_path, provider: "omlx", model: "local-model")
    # The fork copies the committed turns themselves; a compaction record stays behind, so
    # the fork's history is the full original conversation.
    let all_history = store.history(all_store)?
    assert all_history.len() == 4
    var last_content = ""
    if let Ok(fields) = all_history[3].require(Map[Any]) {
      if let Ok(content) = (fields.get("content") ?? null).require(Str) { last_content = content }
    }
    assert last_content == "second reply", last_content
    # Forking before the first prompt keeps an empty session; the source's journal is unchanged.
    let fork_none = "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4"
    let before_source = (home / f"sessions/v2/{source_id}/log.jsonl").read_text()?
    let _ = store.fork(home, s, 0, fork_none, "first prompt", "local-model")?
    let none = store.inspect(home, fork_none)?
    assert none.turns == 0 and none.life is store.Empty
    assert (home / f"sessions/v2/{source_id}/log.jsonl").read_text()? == before_source
    # A second fork under an existing id is refused.
    assert store.fork(home, s, 1, fork_one, "first prompt", "local-model") is Err(_)
    assert store.fork(home, s, 1, "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5", "first prompt", "") is Err(_)
  }
}

test tui_view_statusline_toggles_and_workspace_identity {
  let usage = screen.Usage(inputs: 5, outputs: 2, context: 1000, known: true)
  let state = screen.Screen(entries: [], usage: usage, scroll: 0, busy: false, permission: null, note: "", pending: 0)
  let base = view.Chrome(mode: pmode.Auto, model: "openai/gpt-5", context_window: 256000, effort: null, theme: "fx")
  let plain = view.statusline(state, base, 100, false, commands.default_palette())
  assert style.row_text(plain) == "auto · gpt-5 · 1k/256k 0% · CH? · auto80% · in5 · ↓2 · cost?", style.row_text(plain)
  let titled = {...base, statusline_session: true, session_title: "first prompt"}
  assert style.row_text(view.statusline(state, titled, 100, false, commands.default_palette())).starts_with("auto · gpt-5 · first prompt · 1k/256k 0% · CH? · auto80%"), style.row_text(view.statusline(state, titled, 100, false, commands.default_palette()))
  let no_context = {...base, statusline_context: false}
  assert style.row_text(view.statusline(state, no_context, 100, false, commands.default_palette())) == "auto · gpt-5 · CH? · in5 · ↓2 · cost?", style.row_text(view.statusline(state, no_context, 100, false, commands.default_palette()))
  let with_workspace = {...base, statusline_workspace: true, workspace: "/work/repo", git_branch: "feature/x"}
  let line = style.row_text(view.statusline(state, with_workspace, 100, false, commands.default_palette()))
  assert line == "auto · gpt-5 · 1k/256k 0% · CH? · auto80% · in5 · ↓2 · cost? · /work/repo (feature/x)", line
  # The workspace segment is appended last and dropped when the row is full.
  let narrow = style.row_text(view.statusline(state, with_workspace, 60, false, commands.default_palette()))
  assert narrow == "auto · gpt-5 · 1k/256k 0% · CH? · auto80% · in5 · ↓2 · cost?", narrow
  # Metrics are appended only while they fit.
  let tight = style.row_text(view.statusline(state, with_workspace, 55, false, commands.default_palette()))
  assert tight == "auto · gpt-5 · 1k/256k 0% · CH? · auto80% · in5 · ↓2", tight
  # Collapse tool calls keeps a group's story header and drops its child rows.
  let calls = [screen.ToolCall(id: "a", name: "read_file", arguments: {path: "one.txt"}, status: "completed", text: ""), screen.ToolCall(id: "b", name: "read_file", arguments: {path: "two.txt"}, status: "completed", text: "")]
  let expanded = story.group_rows(calls, 80, "/work", commands.default_palette())
  let collapsed = story.group_rows(calls, 80, "/work", commands.default_palette(), true)
  assert expanded.len() == 3 and collapsed.len() == 1, f"{expanded.len()} vs {collapsed.len()}"
  assert style.row_text(collapsed[0]).starts_with("● Read files")
}

test tui_overlay_slash_menu_categories_toggle {
  let palette = commands.default_palette()
  let state = overlay.State(surface: overlay.Slash, selected: 0, query: "/")
  let with_categories = overlay.Context(slash_categories: true)
  let without = overlay.Context(slash_categories: false)
  guard let shown = overlay.render(state, with_categories, palette, 100, 30) else { fail "no slash panel" }
  guard let hidden = overlay.render(state, without, palette, 100, 30) else { fail "no slash panel" }
  let shown_text = [style.row_text(row) for row in shown.rows].join("\n")
  let hidden_text = [style.row_text(row) for row in hidden.rows].join("\n")
  assert "General" in shown_text, shown_text
  assert !("General" in hidden_text), hidden_text
  assert "/help" in hidden_text and "show available slash commands" in hidden_text
}

test tui_store_fork_pins_the_origin_and_forks_the_fork {
  let workspace_path = "/tmp/fork-pin-workspace"
  let source_id = "a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2a2"
  tempdir home {
    let s = store.begin(home, workspace_path, source_id, "omlx", "local-model", false)?
    store.pending(s, [{role: "user", content: "first prompt"}])
    let one: List[Any] = [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}]
    store.finish(s, one, [{prompt_tokens: 3, output_tokens: 5}])
    store.pending(s, [{role: "user", content: "second prompt"}])
    let two: List[Any] = [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}, {role: "user", content: "second prompt"}, {role: "assistant", content: "second reply"}]
    store.finish(s, two, [{prompt_tokens: 4, output_tokens: 6}])
    var commit_seq = 0
    var last_seq = 0
    for line in (home / f"sessions/v2/{source_id}/log.jsonl").read_text()?.trim().lines() {
      let record = json.decode(line)?.require(Map[Any])?
      let kind = record.get("kind")?.require(Str)?
      if kind == "turn_committed" {
        let number = record.get("seq")?.require(Int)?
        if commit_seq == 0 { commit_seq = number }
        last_seq = number
      }
    }
    assert commit_seq > 0 and last_seq > commit_seq, "source journal has no committed turns"
    # A session that is not a fork records no origin.
    if let found = store.fork_origin(home, source_id)? { fail f"unexpected origin {found.id}@{found.seq}" }
    # A fork before the second prompt is pinned to the first turn's committed line.
    let fork_one = "b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3"
    let forked = store.fork(home, s, 1, fork_one, "first prompt", "local-model")?
    assert forked.origin.id == source_id and forked.origin.seq == commit_seq, f"pin {forked.origin.id}@{forked.origin.seq} != {source_id}@{commit_seq}"
    let pinned = store.fork_origin(home, fork_one)?
    if let origin = pinned {
      assert origin.id == source_id and origin.seq == commit_seq
    } else {
      fail "the fork recorded no origin"
    }
    let opening = json.decode((home / f"sessions/v2/{fork_one}/log.jsonl").read_text()?.lines()[0])?.require(Map[Any])?
    let record = (opening.get("forked_from") ?? null).require(Map[Any])?
    assert (record.get("id") ?? null).require(Str)? == source_id
    assert (record.get("seq") ?? null).require(Int)? == commit_seq
    # The fork's own first line is stamped now while its copied lines keep the source's
    # times: its newest time starts at the fork, so /resume lists it before the source.
    let fork_summary = store.inspect(home, fork_one)?
    let source_summary = store.inspect(home, source_id)?
    assert fork_summary.updated >= source_summary.updated, f"{fork_summary.updated} < {source_summary.updated}"
    assert fork_summary.created >= source_summary.created
    # A fork of the fork is pinned to the fork, and its title keeps one (fork) mark.
    let fork_two = "c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4"
    let fork_store = store.Store(home:, id: fork_one, workspace: workspace_path, provider: "omlx", model: "local-model")
    let again = store.fork(home, fork_store, 1, fork_two, "first prompt (fork)", "local-model")?
    assert again.origin.id == fork_one
    if let origin = store.fork_origin(home, fork_two)? { assert origin.id == fork_one } else { fail "fork of a fork has no origin" }
    assert store.inspect(home, fork_two)?.title == "first prompt (fork)"
    # A fork before the first prompt is pinned to the source's first journal line.
    let fork_none = "d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5d5"
    let before = store.fork(home, s, 0, fork_none, "first prompt", "local-model")?
    assert before.origin.id == source_id and before.origin.seq == 1
    # A pending turn at the source's end stays out: the fork ends at the last committed line.
    store.pending(s, [{role: "user", content: "first prompt"}, {role: "assistant", content: "first reply"}, {role: "user", content: "second prompt"}, {role: "assistant", content: "second reply"}, {role: "user", content: "pending prompt"}])
    let fork_pending = "e6e6e6e6e6e6e6e6e6e6e6e6e6e6e6e6"
    let settled = store.fork(home, s, 2, fork_pending, "first prompt", "local-model")?
    assert settled.origin.seq == last_seq, f"expected the second turn's committed line {last_seq}, got {settled.origin.seq}"
    let pending_fork = store.inspect(home, fork_pending)?
    assert pending_fork.turns == 2 and pending_fork.life is store.Settled
    # A compaction before the fork point is copied with its through_seq remapped to the fork's
    # numbering; one after the fork point stays with the source (the test above).
    let compacted_id = "f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7f7"
    let cs = store.begin(home, workspace_path, compacted_id, "omlx", "local-model", false)?
    store.pending(cs, [{role: "user", content: "compact me"}])
    store.finish(cs, [{role: "user", content: "compact me"}, {role: "assistant", content: "ok"}], [{prompt_tokens: 2, output_tokens: 1}])
    store.compact(cs, store.CompactionRecord(summary: "short", summarized: 2, model: "local-model", provider: "omlx", usage: []))?
    store.pending(cs, [{role: "user", content: "Conversation summary (compacted context):\nshort"}, {role: "user", content: "after"}])
    store.finish(cs, [{role: "user", content: "Conversation summary (compacted context):\nshort"}, {role: "user", content: "after"}, {role: "assistant", content: "after reply"}], [{prompt_tokens: 3, output_tokens: 2}])
    let cs_fork = "a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8a8"
    let cs_forked = store.fork(home, cs, 2, cs_fork, "compact me", "local-model")?
    assert cs_forked.origin.id == compacted_id
    let cs_store = store.Store(home: home, id: cs_fork, workspace: workspace_path, provider: "omlx", model: "local-model")
    assert store.history(cs_store)?.len() == 3
    var copied_compact = 0
    for line in (home / f"sessions/v2/{cs_fork}/log.jsonl").read_text()?.trim().lines() {
      let record = json.decode(line)?.require(Map[Any])?
      let kind = record.get("kind")?.require(Str)?
      continue unless kind == "turn_compacted"
      copied_compact += 1
      let through = record.get("through_seq")?.require(Int)?
      let number = record.get("seq")?.require(Int)?
      assert through >= 1 and through < number, f"through_seq {through} not before {number}"
    }
    assert copied_compact == 1, f"expected the fork to copy the compaction record, got {copied_compact}"
  }
}

test tui_input_pages_multiline_drafts_and_decodes_full_transcript {
  assert input.decode("", "\u{f}").keys == [input.FullTranscript]
  assert input.decode("", "\u{1b}[111;5u").keys == [input.FullTranscript]
  var composer = input.empty()
  for index in range(1, 9) {
    composer = input.insert(composer, f"line{index}")
    if index < 8 { composer = input.newline(composer) }
  }
  assert composer.cursor == composer.text.count_chars()
  # At 80 columns an 8-row draft is 8 visual rows; PageUp lands on the first row at the same
  # column and PageDown returns to the last (FX's scanInputCursorRows clamp).
  let up = input.page_vertical(composer, 78, 11, true)
  assert input.cursor_at(up.text, up.cursor, 78) == input.Cursor(row: 0, col: 5)
  let down = input.page_vertical(up, 78, 11, false)
  assert input.cursor_at(down.text, down.cursor, 78) == input.Cursor(row: 7, col: 5)
  # A one-row draft is unchanged by PageUp/PageDown.
  let single = input.insert(input.empty(), "one line")
  assert input.page_vertical(single, 78, 11, true) == single
  assert input.page_vertical(single, 78, 11, false) == single
  # submit_with(false) clears the draft without adding it to composer history.
  let kept = input.submit_with(single, false)
  assert kept.text == "" and kept.history.is_empty() and kept.position == -1
  let recorded = input.submit_with(single, true)
  assert recorded.text == "" and recorded.history == ["one line"]
}

test tui_view_message_background_fills_prompt_rows {
  let palette = commands.default_palette()
  let plain = view.prompt_rows("first prompt", 100, palette, false)
  assert style.row_text(plain[0]) == "┃ first prompt"
  let filled = view.prompt_rows("first prompt", 100, palette, true)
  assert style.row_text(filled[0]) == "┃ first prompt" + (" ".repeat(85) ?? "")
  assert style.row_width(filled[0]) == 99
  assert filled[0][0].text == "┃" and filled[0][0].style == style.colour(255)
  assert filled[0][1].text == " " and filled[0][1].style.fg == 255 and filled[0][1].style.bg == 236
  assert filled[0][2].text == "first prompt" and filled[0][2].style.bold and filled[0][2].style.fg == 255 and filled[0][2].style.bg == 236
  assert filled[0][3].style.bg == 236 and filled[0][3].style.fg == null
  let state = screen.Screen(entries: [screen.Prompt("first prompt")], usage: screen.Usage(inputs: 0, outputs: 0, context: 0), scroll: 0, busy: false, permission: null, note: "", pending: 0)
  let off = view.compose(state, "", 0, 100, 24, chrome(pmode.Auto), false)
  let on = view.compose(state, "", 0, 100, 24, {...chrome(pmode.Auto), message_background: true}, false)
  assert style.row_text(off.rows[2]) == "┃ first prompt"
  assert style.row_width(on.rows[2]) == 99 and on.rows[2][3].style.bg == 236
  # The `off` palette (the terminal's own colours) draws no fill.
  assert style.row_width(view.prompt_rows("first prompt", 100, commands.off_palette(), true)[0]) == 14
}

test tui_view_full_transcript_pager_rows_and_scrolling {
  let palette = commands.default_palette()
  let state = screen.Screen(entries: [
    screen.Prompt("first prompt"),
    screen.Reply("FIRST_REPLY"),
    screen.Summary(0, 4, 5, ""),
  ], usage: screen.Usage(inputs: 0, outputs: 0, context: 0), scroll: 0, busy: false, permission: null, note: "", pending: 0)
  let stamp = view.Stamp(clock: "12:34:56", date: "Jan 1 12:34:56")
  let calls = [view.CallInfo(model: "openai/gpt-5", seconds: 0, inputs: 3, outputs: 5)]
  let rows = view.full_transcript_rows(state, 80, palette, chrome(pmode.Auto), stamp, calls)
  let lines = [style.row_text(row) for row in rows]
  assert lines == [
    "𝒇x v0.0.21 · Run /help for commands",
    "",
    "┃ first prompt",
    "  Jan 1 12:34:56",
    "",
    "  FIRST_REPLY",
    "  12:34:56 · gpt-5 · 0.0 s · in 3 · out 5",
    "",
    "  Turn · 12:34:56 · 0s (↑4 ↓5)",
  ]
  # A short transcript fills the 22 content rows, then the gap row and the key footer;
  # the cursor is hidden at the last row.
  let page = view.compose_full_transcript(rows, 80, 24, palette, "", view.FullView())
  assert page.offset == 0 and page.max_offset == 0
  assert page.frame.rows.len() == 24
  assert style.row_text(page.frame.rows[22]) == ""
  assert style.row_text(page.frame.rows[23]) == "  esc close · pgup/pgdn scroll"
  assert !page.frame.cursor_visible and page.frame.cursor_row == 23 and page.frame.cursor_col == 0
  assert page.frame.rows[23][0].style == style.plain() and page.frame.rows[23][1].style == style.colour(245)
  # A long projection opens at the tail, keeps an explicit offset off the tail, and a
  # status note sits right-aligned on the key footer when four cells separate it.
  var long: List[style.Row] = []
  for index in range(60) { long += [style.span(f"row {index}", style.plain())] }
  let tail = view.compose_full_transcript(long, 80, 10, palette, "", view.FullView())
  assert tail.max_offset == 52 and tail.offset == 52
  assert style.row_text(tail.frame.rows[0]) == "row 52"
  let up = view.compose_full_transcript(long, 80, 10, palette, "", view.FullView(offset: 44, follow: false))
  assert up.offset == 44 and style.row_text(up.frame.rows[0]) == "row 44"
  let noted = view.compose_full_transcript(long, 80, 10, palette, "sound: on", view.FullView())
  assert style.row_text(noted.frame.rows[9]).ends_with("sound: on") and "esc close · pgup/pgdn scroll" in style.row_text(noted.frame.rows[9])
}

test tui_settings_file_saves_sound_level {
  assert settings_file.cycle_sound("off", 1) == "on"
  assert settings_file.cycle_sound("on", 1) == "max"
  assert settings_file.cycle_sound("max", 1) == "off"
  assert settings_file.cycle_sound("off", -1) == "max"
  assert settings_file.cycle_sound("custom", 1) == "on"
  tempdir home {
    (home / "settings.json").write("""{"provider":"gateway","sound":{"max":false},"keep":1}""")
    settings_file.set_sound_level(home, "on")?
    let text = (home / "settings.json").read_text()?
    assert "\"turn_end\":true" in text and "\"attention_required\":true" in text and "\"max\":false" in text, text
    assert "\"keep\":1" in text, text
    assert settings_file.load(home).sound_level == "on"
    settings_file.set_sound_level(home, "max")?
    assert settings_file.load(home).sound_level == "max"
    settings_file.set_sound_level(home, "off")?
    assert settings_file.load(home).sound_level == "off"
  }
}
