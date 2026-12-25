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
