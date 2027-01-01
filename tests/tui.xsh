use permission.mode as pmode
use tui.input
use tui.screen
use tui.term
use tui.view

test tui_viewport_clips_and_scrolls_transcript {
  let long = "x".repeat(20)?
  let transcript = ["one", "two\nthree", long]
  let screen = view.render(transcript, width: 8, height: 3, scroll: 1, status: "ready")
  assert screen.lines.len() == 2
  assert screen.lines[0] == "one"
  assert screen.lines[1] == "two thre"
  assert screen.footer == "ready"
  let bottom = view.render(transcript, width: 8, height: 3, scroll: 0, status: "tail")
  assert bottom.lines.len() == 2
  assert bottom.lines[0] == "two thre"
  assert bottom.lines[1] == "x".repeat(8)?
}

test tui_viewport_sanitizes_untrusted_text {
  let screen = view.render(["bad\u{1b}[31mred\nnext"], width: 20, height: 2, scroll: 0, status: "ok\u{1b}[0m")
  assert screen.lines.len() == 1
  assert screen.lines[0] == "bad [31mred next"
  assert screen.footer == "ok [0m"
}

test tui_viewport_handles_empty_transcript {
  let screen = view.render([], width: 10, height: 2, scroll: 5, status: "empty")
  assert screen.lines.is_empty()
  assert screen.footer == "empty"
  assert view.render(["a"], width: 10, height: 1, scroll: 0, status: "one").lines == ["a"]
}

test tui_input_decodes_text_and_controls {
  let decoded = input.decode("", "hi\r\u{7f}\u{3}\u{4}\u{7}")
  assert decoded.rest == ""
  assert decoded.keys == [input.Insert("h"), input.Insert("i"), input.Enter, input.Backspace, input.Interrupt, input.Eof, input.Editor]
  let controls = input.decode("", "\u{1}\u{5}\u{2}\u{6}\u{10}\u{e}\u{15}\u{b}\u{17}")
  assert controls.keys == [input.Home, input.End, input.Left, input.Right, input.Up, input.Down, input.ClearLine, input.KillLine, input.BackWord]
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
}

test tui_input_decodes_bracketed_paste {
  let esc = "\u{1b}"
  let first = input.decode("", esc + "[200~hello\nwor")
  assert first.keys.is_empty()
  let done = input.decode(first.rest, "ld" + esc + "[201~")
  assert done.keys == [input.Paste("hello world")]
  assert done.rest == ""
  let stray = input.decode("", esc + "[201~ok")
  assert stray.keys == [input.Insert("o"), input.Insert("k")]
}

test tui_input_edits_and_recalls_history {
  var line = input.empty_line()
  line = input.apply(line, .Insert("h"))
  line = input.apply(line, .Insert("i"))
  assert line.text == "hi" and line.cursor == 2
  line = input.apply(line, input.Left)
  line = input.apply(line, .Insert("X"))
  assert line.text == "hXi" and line.cursor == 2
  line = input.apply(line, input.Backspace)
  assert line.text == "hi" and line.cursor == 1
  line = input.apply(line, input.Delete)
  assert line.text == "h" and line.cursor == 1
  line = input.apply(line, input.End)
  line = input.apply(line, .Insert("ello world"))
  assert line.text == "hello world"
  line = input.apply(line, input.BackWord)
  assert line.text == "hello " and line.cursor == 6
  line = input.apply(line, input.Home)
  line = input.apply(line, input.KillLine)
  assert line.text == "" and line.cursor == 0
  line = input.insert(line, "abc")
  line = input.apply(line, input.Home)
  line = input.apply(line, input.ClearLine)
  assert line.text == ""

  var hist = input.empty_line()
  hist = input.submit(input.insert(hist, "first"))
  assert hist.text == "" and hist.history == ["first"]
  hist = input.submit(input.insert(hist, "second"))
  assert hist.history == ["first", "second"]
  hist = input.insert(hist, "draft")
  let up1 = input.apply(hist, input.Up)
  assert up1.text == "second" and up1.position == 1
  let up2 = input.apply(up1, input.Up)
  assert up2.text == "first" and up2.position == 0
  assert input.apply(up2, input.Up).text == "first"
  let down1 = input.apply(up2, input.Down)
  assert down1.text == "second" and down1.position == 1
  let down2 = input.apply(down1, input.Down)
  assert down2.text == "draft" and down2.position == -1
  let pasted = input.apply(hist, .Paste(" pasted"))
  assert pasted.text == "draft pasted"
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
  let screen = term.frame(view.View(["hello", "world"], "ready"), term.Size(cols: 40, rows: 5))
  term.write(pty.replica, screen)
  let ready = unix.poll_fd(pty.master, ["readable"], timeout_ms: 200)?
  assert !ready.is_empty()
  let painted = unix.read_fd(pty.master, 4096)?.utf8() ?? { |_| "" }
  assert painted.find("\u{1b}[?1049h") != null
  assert painted.find("hello\r\nworld") != null
  assert painted.find("\u{1b}[5;1H\u{1b}[2Kready") != null
  let _ = unix.write_fd(pty.master, bytes.from_text("o\r"))?
  let pressed = term.read(pty.replica, "", 200)?
  match pressed {
    term.Keys(decoded) => {
      assert decoded.rest == ""
      assert decoded.keys == [input.Insert("o"), input.Enter]
    }
    term.Timeout => fail "expected keys"
    term.Eof => fail "expected keys"
  }
  let idle = term.read(pty.replica, "", 20)?
  match idle {
    term.Timeout => ()
    term.Keys(_) => fail "expected timeout"
    term.Eof => fail "expected timeout"
  }
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}["))?
  let partial = term.read(pty.replica, "", 200)?
  var pending = ""
  match partial {
    term.Keys(decoded) => {
      assert decoded.keys.is_empty()
      assert decoded.rest == "\u{1b}["
      pending = decoded.rest
    }
    term.Timeout => fail "expected partial keys"
    term.Eof => fail "expected partial keys"
  }
  let _ = unix.write_fd(pty.master, bytes.from_text("A"))?
  let completed = term.read(pty.replica, pending, 200)?
  match completed {
    term.Keys(decoded) => assert decoded.keys == [input.Up] and decoded.rest == ""
    term.Timeout => fail "expected completed keys"
    term.Eof => fail "expected completed keys"
  }
  term.leave_screen(pty.replica)
  let leaving = unix.read_fd(pty.master, 4096)?.utf8() ?? { |_| "" }
  assert leaving.find("\u{1b}[?1049l") != null
  term.restore_raw(pty.replica, saved)
  let restored = unix.tty_attrs(pty.replica)?
  assert restored.raw == saved.raw and restored.echo == saved.echo
}

test tui_screen_folds_prompt_tools_and_usage {
  var state = screen.empty()
  assert state.status == "ready" and state.transcript.is_empty() and !state.busy
  state = screen.apply(state, .Prompt("read note"))
  assert state.busy and state.status == "thinking"
  assert state.transcript == ["> read note"]
  state = screen.apply(state, .ToolStart("read_file", "note.txt"))
  assert state.transcript == ["> read note", "* read_file note.txt"]
  assert state.status == "tool: read_file"
  state = screen.apply(state, .ToolEnd("read_file", "completed", "ok line\nsecond"))
  assert state.transcript[-1] == "  read_file completed: ok line"
  state = screen.apply(state, .Assistant("answer\nline two"))
  assert state.transcript[-2..] == ["answer", "line two"]
  state = screen.apply(state, .Settled(.EndTurn, 12, 3))
  assert !state.busy and state.status == "end_turn"
  assert state.usage == screen.Usage(inputs: 12, outputs: 3)
  state = screen.apply(state, .Settled(.Cancelled, 4, 0))
  assert state.status == "cancelled"
  assert state.usage == screen.Usage(inputs: 16, outputs: 3)
}

test tui_screen_tracks_permission_failure_and_scroll {
  var state = screen.empty()
  state = screen.apply(state, .Prompt("write"))
  state = screen.apply(state, .ToolStart("write_file", ""))
  assert state.transcript[-1] == "* write_file"
  state = screen.apply(state, .Permission("req-1", "write_file", "note.txt"))
  assert state.permission == "req-1"
  assert state.status == "allow write_file note.txt? [y/n]"
  state = screen.apply(state, .Resolved)
  assert state.permission == null and state.status == "thinking"
  state = screen.apply(state, .Failed("provider failed"))
  assert state.status == "error" and !state.busy
  assert state.transcript[-1] == "! provider failed"
  state = screen.apply(state, .Scrolled(5))
  assert state.scroll == state.transcript.len()
  state = screen.apply(state, .Scrolled(-100))
  assert state.scroll == 0
  state = screen.apply(state, .Scrolled(500))
  assert state.scroll == state.transcript.len()
  state = screen.apply(state, .Notice("saved"))
  assert state.transcript[-1] == "~ saved"
  let frame = screen.render(state, width: 60, height: 5, mode: pmode.Ask)
  assert !frame.lines.is_empty()
  assert frame.footer == f"ask | error | in 0 out 0 | scroll {state.scroll}"
}

test tui_screen_footer_shows_the_permission_mode_first {
  let state = screen.empty()
  assert screen.footer(state, pmode.Ask) == "ask | ready | in 0 out 0 | scroll 0"
  assert screen.footer(state, pmode.Auto) == "auto | ready | in 0 out 0 | scroll 0"
  assert screen.footer(state, pmode.FullAccess) == "full access | ready | in 0 out 0 | scroll 0"
  let frame = screen.render_input(state, "draft", width: 80, height: 6, mode: pmode.FullAccess)
  assert frame.footer == "full access | ready | in 0 out 0 | scroll 0"
  assert frame.lines[-1] == "> draft"
}

test tui_input_decodes_shift_tab_back_tab {
  let decoded = input.decode("", "\u{1b}[Z")
  assert decoded.rest == "" and decoded.keys == [input.BackTab]
  let prefixed = input.decode("", "\u{1b}Z")
  assert prefixed.rest == "" and prefixed.keys == [input.BackTab]
  let partial = input.decode("", "\u{1b}[")
  assert partial.keys.is_empty() and partial.rest == "\u{1b}["
  let finished = input.decode(partial.rest, "Z")
  assert finished.keys == [input.BackTab] and finished.rest == ""
  let line = input.apply(input.insert(input.empty_line(), "hi"), input.BackTab)
  assert line.text == "hi"
}
