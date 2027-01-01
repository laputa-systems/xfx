use permission.mode as pmode
use tui.input
use tui.screen
use tui.style
use tui.term
use tui.view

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
