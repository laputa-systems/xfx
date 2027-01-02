##! Question freeform typing, question batches and FX's full-screen file-change approval review.

use bytes
use fs
use json
use net
use permission.mode as pmode
use process
use tools.question as question_tool
use tui.commands
use tui.input as input
use tui.panels
use tui.screen
use tui.style
use tui.view
use unix

proc chrome() -> view.Chrome {
  view.Chrome(mode: pmode.FullAccess, model: "openai/gpt-5", context_window: 256000, effort: null)
}

proc texts(rows: List[List[style.Span]]) -> List[Str] {
  [style.row_text(row) for row in rows]
}

proc question_state(title: Str, labels: List[Str], batch: Bool = false) -> screen.QuestionState {
  var pages: List[screen.QuestionPage] = []
  let first_options = [screen.QuestionOption(label: labels[0], description: "first"), screen.QuestionOption(label: labels[1], description: ""), screen.QuestionOption(label: "Other", description: "")]
  pages += [screen.QuestionPage(title: title, options: first_options, selected: 0, draft: "", cursor: 0, answer: null)]
  if batch {
    let second_options = [screen.QuestionOption(label: labels[2], description: ""), screen.QuestionOption(label: labels[3], description: ""), screen.QuestionOption(label: "Other", description: "")]
    pages += [screen.QuestionPage(title: labels[4], options: second_options, selected: 0, draft: "", cursor: 0, answer: null)]
  }
  screen.QuestionState(id: "q-1", pages: pages, current: 0, call_id: "call-q")
}

test tui_panels_question_panel_matches_captured_freeform_layout {
  let palette = commands.palette("fx")
  var state = screen.empty()
  state = screen.apply(state, .Submitted("ask me"))
  state = screen.apply(state, .QuestionAsked(question_state("Pick one?", ["Alpha", "Beta"])))
  var frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  var rows = texts(frame.rows)
  assert rows[5] == "  Pick one?"
  assert rows[7] == "    1) Alpha                         first"
  assert rows[8] == "    2) Beta"
  assert rows[9] == "    3) Other"
  assert rows[12] == "1–3 choose now    ↑↓ options    enter answer    esc cancel"
  # selected option bold fg=255, description fg=245; unselected option fg=245
  assert frame.rows[7][0].style == palette.selected and frame.rows[7][0].text == "    1) Alpha"
  assert frame.rows[7][-1].style == palette.statusline and frame.rows[7][-1].text == "first"
  assert frame.rows[8][0].style == palette.statusline

  # choosing Other replaces the label with the draft and shows the freeform hint
  state = screen.apply(state, .QuestionSelected(2))
  frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  rows = texts(frame.rows)
  assert rows[9].trim_end() == "    3)"
  assert frame.rows[9][0].text == "    3) "
  assert frame.rows[9][0].style == palette.selected
  assert frame.rows[9][1].text == " "
  assert frame.rows[9][1].style.reverse
  assert rows[12] == "type answer    ↑↓←→ cursor    shift+↑↓ options    enter answer    esc cancel"

  # typing replaces the freeform row and leaves the inverse cursor cell after the text
  state = screen.apply(state, .QuestionDraft("custom answer", 13))
  frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  rows = texts(frame.rows)
  assert rows[9].trim_end() == "    3) custom answer"
  assert frame.rows[9][0].text == "    3) custom answer"
  assert frame.rows[9][0].style == palette.selected
  assert frame.rows[9][1].style.reverse
  # the composer row and statusline are hidden while the panel is open
  assert "┃" not in rows
}

test tui_panels_question_freeform_cursor_moves_inside_the_draft {
  let palette = commands.palette("fx")
  var state = screen.empty()
  state = screen.apply(state, .Submitted("ask"))
  state = screen.apply(state, .QuestionAsked(question_state("Pick one?", ["Alpha", "Beta"])))
  state = screen.apply(state, .QuestionSelected(2))
  state = screen.apply(state, .QuestionDraft("hello", 1))
  let frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  let row = frame.rows[9]
  assert row[0].text == "    3) h" and row[0].style == palette.selected
  assert row[1].text == "e" and row[1].style.reverse
  assert row[2].text == "llo" and row[2].style == palette.selected

  # a draft at the cell limit puts the cursor on a continuation row of its own
  state = screen.apply(state, .QuestionDraft("abcdefghijkl", 12))
  let wrapped = view.compose(state, "", 0, 18, 30, chrome(), false)
  let content_width = 18 - 7
  let lines = texts(wrapped.rows)
  # the 12-cell draft wraps after 11 cells at width 18 (content width 11); the cursor sits at
  # the end of the continuation row
  assert wrapped.rows[9][0].text == "    3) abcdefghijk"
  assert wrapped.rows[10][0].text == "       "
  assert wrapped.rows[10][1].text == "l" and wrapped.rows[10][1].style == palette.selected
  assert wrapped.rows[10][2].text == " " and wrapped.rows[10][2].style.reverse
}

test tui_panels_question_freeform_vertical_cursor_moves_between_draft_rows {
  # A 12-cell draft at content width 11 wraps into two rows; Down moves to the second row at the
  # same column, and at the last row Down reports null (the caller moves the option choice).
  let draft = "abcdefghijkl"
  # cursor 11 sits at the start of the continuation row (row 0 is full), so Down has no row
  # below it and Up moves to the first row's column 0
  assert panels.draft_cursor_vertical(draft, 11, 11, down: true) == null
  assert panels.draft_cursor_vertical(draft, 11, 11, down: false) == 0
  assert panels.draft_cursor_vertical(draft, 3, 11, down: true) == 12
  assert panels.draft_cursor_vertical(draft, 12, 11, down: false) == 1
  assert panels.draft_cursor_vertical(draft, 1, 11, down: false) == null
  assert panels.draft_cursor_vertical(draft, 12, 11, down: true) == null
  # A pasted newline starts a second row; Up/Down cross it at the same column.
  let lines = "first line\nsecond"
  assert panels.draft_cursor_vertical(lines, 3, 40, down: true) == 14
  assert panels.draft_cursor_vertical(lines, 14, 40, down: false) == 3
  assert panels.draft_cursor_vertical("short", 2, 40, down: true) == null
}

test tui_panels_question_batch_renders_counter_and_returns_all_answers {
  let palette = commands.palette("fx")
  var state = screen.empty()
  state = screen.apply(state, .Submitted("ask me twice"))
  let asked = question_state("First pick?", ["Alpha", "Beta", "Gamma", "Delta", "Second pick?"], batch: true)
  state = screen.apply(state, .QuestionAsked(asked))
  var frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  var rows = texts(frame.rows)
  assert rows[5] == "  First pick?"
  assert rows[12] == "1–3 choose now    ↑↓ options    tab questions    enter answer    esc cancel          Question 1 of 2"

  # the first answer advances to the second page
  state = screen.apply(state, .QuestionAnswered("Alpha"))
  assert state.question != null
  let next = state.question ?? asked
  assert next.current == 1 and next.pages[0].answer == "Alpha" and next.pages[1].answer == null
  frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  rows = texts(frame.rows)
  assert rows[5] == "  Second pick?"
  assert rows[12] == "1–3 choose now    ↑↓ options    tab questions    enter answer    esc cancel          Question 2 of 2"

  # a freeform answer on the second page uses the compact freeform batch hint
  state = screen.apply(state, .QuestionSelected(2))
  state = screen.apply(state, .QuestionDraft("typed second", 12))
  frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  rows = texts(frame.rows)
  assert rows[9].trim_end() == "    3) typed second"
  assert rows[12] == "↑↓ cursor · shift+↑↓ options · tab questions · enter answer · esc cancel             Question 2 of 2"

  # the last answer closes the panel and pushes both resolution rows in order
  state = screen.apply(state, .QuestionAnswered("typed second"))
  assert state.question == null
  assert state.entries[-2..] == [screen.Question("1) First pick?", "Alpha"), screen.Question("2) Second pick?", "typed second")]
}

test tui_panels_question_selection_wraps_and_tab_cycles_pages {
  var state = screen.empty()
  let asked = question_state("First pick?", ["Alpha", "Beta", "Gamma", "Delta", "Second pick?"], batch: true)
  state = screen.apply(state, .QuestionAsked(asked))
  state = screen.apply(state, .QuestionMoved(-1))
  guard let moved = state.question else { fail "question panel closed after moving" }
  assert moved.pages[0].selected == 2
  state = screen.apply(state, .QuestionMoved(1))
  guard let back = state.question else { fail "question panel closed after moving" }
  assert back.pages[0].selected == 0
  state = screen.apply(state, .QuestionPaged(1))
  assert state.question != null and state.question?.current == 1
  state = screen.apply(state, .QuestionPaged(0))
  assert state.question != null and state.question?.current == 0
}

proc review_permission(action: Str, path: Str, old_text: Str, new_text: Str) -> screen.Permission {
  screen.Permission(id: "p-1", key: "edit", path: path, command: "", tool_name: "edit_file", shell: "/bin/zsh", selected: 0, action: action, old_text: old_text, new_text: new_text)
}

proc transcript_top() -> List[List[style.Span]] {
  [style.span("𝒇x v0.0.21 · Run /help for commands", style.plain()), style.empty_row(), style.span("┃ make the files", style.plain())]
}

test tui_panels_file_review_write_preview_matches_capture {
  let palette = commands.palette("fx")
  let permission = review_permission("Write", "new.txt", "", "hello\nworld\n")
  let rows = panels.file_review_rows(permission, transcript_top(), 100, 30, palette, 0)
  let lines = texts(rows)
  let solid = "─".repeat(100) ?? ""
  let dotted = "┄".repeat(100) ?? ""
  assert lines[3] == ""
  assert lines[4] == solid
  assert lines[5] == "      1 + hello"
  assert lines[6] == "      2 + world"
  assert lines[7] == dotted
  assert lines[8] == "  Permission needed · Review change" + " ".repeat(49)? + "Write · +2  -0"
  assert lines[9] == ""
  assert lines[10] == "  new.txt  ·  Apply this change?"
  assert lines[11] == ""
  assert lines[12] == "  ❯ 1  Apply once"
  assert lines[13] == "    2  Apply + allow workspace file access for this session"
  assert lines[14] == "    3  Don't apply"
  assert lines[15] == ""
  assert lines[16] == solid
  assert lines[17] == "  1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel"

  # styles: number fg=245, sign and added text fg=252, selected choice bold fg=255
  let added = rows[5]
  assert added[0].text == "      " and added[0].style == style.plain()
  assert added[1].text == "1" and added[1].style == palette.statusline
  assert added[3].text == "+" and added[3].style == palette.accent
  assert added[5].text == "hello" and added[5].style == palette.accent
  let selected = rows[12]
  assert selected[1].text == "❯ 1  Apply once" and selected[1].style == palette.selected
  let second = rows[13]
  assert second[0].text == "    "
  assert second[1].text == "2" and second[1].style == palette.statusline
  assert second[2].text == "  Apply + allow workspace file access for this session" and second[2].style == style.plain()
}

test tui_panels_file_review_edit_diff_and_no_content_changes {
  let palette = commands.palette("fx")
  let edit = review_permission("Edit", "existing.txt", "alpha\nbeta\n", "alpha\nBETA\ngamma\n")
  let lines = texts(panels.file_review_rows(edit, transcript_top(), 100, 30, palette, 0))
  assert lines[5] == "      1   alpha"
  assert lines[6] == "      2 - beta"
  assert lines[7] == "      2 + BETA"
  assert lines[8] == "      3 + gamma"
  assert lines[10] == "  Permission needed · Review change" + " ".repeat(50)? + "Edit · +2  -1"
  assert lines[12] == "  existing.txt  ·  Apply this change?"
  let rows = panels.file_review_rows(edit, transcript_top(), 100, 30, palette, 0)
  # a context row is dim throughout, a deletion row carries the diff colour on its sign and text
  assert rows[5][1].style == palette.statusline and rows[5][3].text == " " and rows[5][3].style == palette.statusline
  assert rows[5][5].text == "alpha" and rows[5][5].style == palette.statusline
  assert rows[6][3].text == "-" and rows[6][3].style == palette.accent
  assert rows[6][5].text == "beta" and rows[6][5].style == palette.accent

  # identical content shows the notice row and no stats in the header
  let same = review_permission("Write", "same.txt", "alpha\nbeta\n", "alpha\nbeta\n")
  let same_rows = texts(panels.file_review_rows(same, transcript_top(), 100, 30, palette, 0))
  assert same_rows[5] == "         No content changes"
  assert same_rows[7] == "  Permission needed · Review change" + " ".repeat(58)? + "Write"
}

test tui_panels_file_review_elides_long_unchanged_runs {
  let palette = commands.palette("fx")
  var old_lines: List[Str] = []
  for index in range(12) {
    old_lines += [f"line{index + 1}"]
  }
  var new_lines = old_lines
  new_lines[9] = "CHANGED"
  let old_text = old_lines.join("\n") + "\n"
  let new_text = new_lines.join("\n") + "\n"
  let permission = review_permission("Edit", "long.txt", old_text, new_text)
  let rows = panels.file_review_rows(permission, transcript_top(), 100, 30, palette, 0)
  let lines = texts(rows)
  # equal prefix of 9 lines: elision for 4, five context lines, the change, then two suffix lines
  assert lines[5] == "        ⋯ 4 unchanged lines ⋯"
  assert lines[6] == "      5   line5"
  assert lines[10] == "      9   line9"
  assert lines[11] == "     10 - line10"
  assert lines[12] == "     10 + CHANGED"
  assert lines[13] == "     11   line11"
  assert lines[14] == "     12   line12"
  assert lines[16] == "  Permission needed · Review change" + " ".repeat(50)? + "Edit · +1  -1"
}

test tui_panels_file_review_scrolls_when_taller_than_the_terminal {
  let palette = commands.palette("fx")
  var old_lines: List[Str] = []
  for index in range(40) {
    old_lines += [f"line{index + 1}"]
  }
  var new_lines = old_lines
  new_lines[0] = "CHANGED"
  new_lines[39] = "CHANGED_END"
  let old_text = old_lines.join("\n") + "\n"
  let new_text = new_lines.join("\n") + "\n"
  let permission = review_permission("Edit", "long.txt", old_text, new_text)
  let bottom = panels.file_review_rows(permission, transcript_top(), 100, 30, palette, 0)
  assert bottom.len() == 30
  let bottom_lines = texts(bottom)
  assert bottom_lines[29] == "  1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel"
  # scrolling up shows the welcome row and clamps at the top of the document
  let scrolled = panels.file_review_rows(permission, transcript_top(), 100, 30, palette, 1000)
  assert scrolled.len() == 30
  assert texts(scrolled)[0].starts_with("𝒇x v0.0.21")
  assert texts(panels.file_review_rows(permission, transcript_top(), 100, 30, palette, 1000)) == texts(scrolled)
}

test tui_panels_file_review_compose_hides_cursor_and_keeps_state {
  let palette = commands.palette("fx")
  var state = screen.empty()
  state = screen.apply(state, .Submitted("make the files"))
  state = screen.apply(state, .ApprovalAsked(review_permission("Write", "new.txt", "", "hello\nworld\n")))
  let frame = view.compose(state, "", 0, 100, 30, chrome(), false)
  assert !frame.cursor_visible and frame.cursor_row == 29 and frame.cursor_col == 0
  assert texts(frame.rows)[5] == "      1 + hello"
  state = screen.apply(state, .ApprovalMoved(1))
  let moved = state.permission ?? review_permission("Write", "", "", "")
  assert moved.selected == 1 and moved.action == "Write" and moved.old_text == "" and moved.new_text == "hello\nworld\n"
  state = screen.apply(state, .ReviewScrolled(5))
  assert state.review_scroll == 5
  state = screen.apply(state, .ReviewScrolled(-100))
  assert state.review_scroll == 0
  state = screen.apply(state, .Resolved)
  assert state.permission == null and state.review_scroll == 0
}


# --- tool protocol: schema validation and the task result shape ------------------------------

test tui_panels_question_tool_schema_refusals {
  let valid = json.encode({questions: [{question: "Pick one?", options: [{label: "Alpha", description: "first"}, {label: "Beta"}]}]})?
  # With no interactive surface a valid single-question batch parses and reports it needs one.
  let ok = question_tool.perform("call-q", "ask_user_question", valid, null, null) ?? { |_| fail "perform failed" }
  assert !ok.success and ok.text == question_tool.NO_ANSWER_TEXT

  let batch = json.encode({questions: [{question: "First pick?", options: [{label: "Alpha"}, {label: "Beta"}]}, {question: "Second pick?", options: [{label: "Gamma"}, {label: "Delta"}]}]})?
  let batched = question_tool.perform("call-q", "ask_user_question", batch, null, null) ?? { |_| fail "perform failed" }
  assert !batched.success and batched.text == question_tool.NO_ANSWER_TEXT

  # Malformed JSON and a non-object body get FX's invalid-arguments sentinel.
  let bad_json = question_tool.perform("call-q", "ask_user_question", "not-json", null, null) ?? { |_| fail "perform failed" }
  assert bad_json.success and bad_json.text == "(ask_user_question: invalid arguments; provide {questions})"
  let not_object = question_tool.perform("call-q", "ask_user_question", "[1,2]", null, null) ?? { |_| fail "perform failed" }
  assert not_object.success and not_object.text == "(ask_user_question: invalid arguments; provide {questions})"

  # Missing, wrong-typed and out-of-range fields name the place (FX's parse errors).
  let missing = question_tool.perform("call-q", "ask_user_question", "{}", null, null) ?? { |_| fail "perform failed" }
  assert missing.success and missing.text == "(ask_user_question: missing required array \"questions\")"
  let not_array = question_tool.perform("call-q", "ask_user_question", "{\"questions\":7}", null, null) ?? { |_| fail "perform failed" }
  assert not_array.text == "(ask_user_question: \"questions\" must be an array)"
  let none = question_tool.perform("call-q", "ask_user_question", "{\"questions\":[]}", null, null) ?? { |_| fail "perform failed" }
  assert none.text == "(ask_user_question: provide 1 to 20 questions)"
  let too_many = collect { for index in range(21) { yield {question: f"Q{index}?", options: [{label: "A"}, {label: "B"}]} } }
  let many = question_tool.perform("call-q", "ask_user_question", json.encode({questions: too_many})?, null, null) ?? { |_| fail "perform failed" }
  assert many.text == "(ask_user_question: provide 1 to 20 questions)"
  let empty_title = question_tool.perform("call-q", "ask_user_question", json.encode({questions: [{question: "  ", options: [{label: "A"}, {label: "B"}]}]})?, null, null) ?? { |_| fail "perform failed" }
  assert empty_title.text == "(ask_user_question: question 1: question text must not be empty)"
  let one_option = question_tool.perform("call-q", "ask_user_question", json.encode({questions: [{question: "Q?", options: [{label: "A"}]}]})?, null, null) ?? { |_| fail "perform failed" }
  assert one_option.text == "(ask_user_question: question 1: provide 2 to 6 options)"
  let seven = question_tool.perform("call-q", "ask_user_question", json.encode({questions: [{question: "Q?", options: [{label: "A"}, {label: "B"}, {label: "C"}, {label: "D"}, {label: "E"}, {label: "F"}, {label: "G"}]}]})?, null, null) ?? { |_| fail "perform failed" }
  assert seven.text == "(ask_user_question: question 1: provide 2 to 6 options)"
  let duplicate = question_tool.perform("call-q", "ask_user_question", json.encode({questions: [{question: "Q?", options: [{label: "Alpha"}, {label: "alpha"}]}]})?, null, null) ?? { |_| fail "perform failed" }
  assert duplicate.text == "(ask_user_question: question 1, option 2: label repeats an earlier option; labels must be unique within a question)"

  # Unknown fields are refused with FX's field list, at each place in the batch.
  let top_unknown = question_tool.perform("call-q", "ask_user_question", "{\"multi_select\":true,\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}", null, null) ?? { |_| fail "perform failed" }
  assert top_unknown.text == "ask_user_question has no field \"multi_select\"; its fields are questions"
  let nested_unknown = question_tool.perform("call-q", "ask_user_question", "{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]},{\"question\":\"Q2?\",\"header\":\"H\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}", null, null) ?? { |_| fail "perform failed" }
  assert nested_unknown.text == "ask_user_question question 2 has no field \"header\"; its fields are question, options"
  let option_unknown = question_tool.perform("call-q", "ask_user_question", "{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\",\"value\":2}]}]}", null, null) ?? { |_| fail "perform failed" }
  assert option_unknown.text == "ask_user_question question 1, option 2 has no field \"value\"; its fields are label, description"
  # A null unknown field is not an unknown field.
  let null_field = question_tool.perform("call-q", "ask_user_question", "{\"multi_select\":null,\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}", null, null) ?? { |_| fail "perform failed" }
  assert null_field.text == question_tool.NO_ANSWER_TEXT

  # A model-supplied Other label is dropped (the prompt adds its own freeform slot).
  let with_other = question_tool.perform("call-q", "ask_user_question", json.encode({questions: [{question: "Q?", options: [{label: "Yes"}, {label: "Other"}]}]})?, null, null) ?? { |_| fail "perform failed" }
  assert with_other.text == question_tool.NO_ANSWER_TEXT
}

proc question_ask(control: Path, raw: Str, out_path: Path) {
  let outcome = question_tool.perform("call-q", "ask_user_question", raw, control, null) ?? { |_| fail "perform failed" }
  out_path.write(json.encode({success: outcome.success, text: outcome.text})?) ?? { |_| fail "cannot write outcome" }
  Ok(())
}

proc question_reply(control: Path, expected_titles: List[Str], answers: List[Str]) {
  wait until (control / "question.json").exists() ?? false within 10s every 5ms
  let payload: Map[Any] = json.decode((control / "question.json").read_text()?)?.require()?
  let questions = (payload.get("questions") ?? null).require(List[Any])?
  assert questions.len() == expected_titles.len()
  assert (payload.get("call_id") ?? null).require(Str)? == "call-q"
  for index in range(expected_titles.len()) {
    let question = questions[index].require(Map[Any])?
    assert (question.get("title") ?? null).require(Str)? == expected_titles[index]
    let options = (question.get("options") ?? null).require(List[Any])?
    assert options.len() == 2
    let first = options[0].require(Map[Any])?
    assert (first.get("label") ?? null).require(Str)? == "Alpha"
    assert (first.get("description") ?? null).require(Str)? == "first"
  }
  let row: Map[Any] = {id: (payload.get("id") ?? null).require(Str)?, answers: answers}
  (control / "answer.json").write_atomic(json.encode(row)?)?
  Ok(())
}

test tui_panels_question_tool_round_trip_result_shape {
  tempdir root {
    let control = root / "turn-1"
    control.mkdir()
    let raw = json.encode({questions: [{question: "First pick?", options: [{label: "Alpha", description: "first"}, {label: "Beta"}]}, {question: "Second pick?", options: [{label: "Alpha", description: "first"}, {label: "Beta"}]}]})?
    let outcome_path = root / "outcome.json"
    let jobs = [0, 1] |> par-map(jobs: 2) { |job|
      if job == 0 {
        question_ask(control, raw, outcome_path)
        "asked"
      } else {
        question_reply(control, ["First pick?", "Second pick?"], ["Alpha", "typed second"])
        "answered"
      }
    } |> collect()
    assert jobs == ["asked", "answered"]
    let fields: Map[Any] = json.decode(outcome_path.read_text()?)?.require()?
    assert (fields.get("success") ?? null).require(Bool)? == true
    # FX's compact JSON array, question before answer, in batch order.
    assert (fields.get("text") ?? null).require(Str)? == "[{\"question\":\"First pick?\",\"answer\":\"Alpha\"},{\"question\":\"Second pick?\",\"answer\":\"typed second\"}]"
    # question.json and answer.json are cleaned up after the answer.
    assert !((control / "question.json").exists() ?? true)
  }
}

# --- pseudoterminal flows: freeform answer, batch navigation, file review allow/deny --------

type ToolCall = {id: Str, name: Str, arguments: Str}
type Peer = {conn: TcpConnection, body: Str}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  assert body.len() == sizes[0]
  Ok(body.utf8() ?? "")
}

proc strip_ansi(text: Str) -> Str {
  var out = ""
  var index = 0
  let total = text.count_chars()
  loop {
    break when index >= total
    let ch = text[index..index + 1]
    if ch == "\u{1b}" {
      let next = if index + 1 < total { text[index + 1..index + 2] } else { "" }
      if next == "[" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          index += 1
          let code = c.ord() ?? 0
          break when code >= 64 and code <= 126
        }
        continue
      }
      if next == "]" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          if c == "\u{7}" {
            index += 1
            break
          }
          if c == "\u{1b}" and index + 1 < total and text[index + 1..index + 2] == "\\" {
            index += 2
            break
          }
          index += 1
        }
        continue
      }
      index += 2
      continue
    }
    out += ch
    index += 1
  }
  out
}

proc has(text: Str, needle: Str) -> Bool {
  text.find(needle) != null or strip_ansi(text).find(needle) != null
}

proc last_frame(text: Str) -> Str {
  let parts = text.split(separator: "\u{1b}[?25l\u{1b}[2J")
  strip_ansi(parts[-1])
}

proc read_until(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when has(text, needle)
    assert left > 0, f"timed out waiting for {needle}; got {text[-600..]}"
    left -= 1
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when ready.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      let split = input.utf8_split(bytes.concat([tail, part]))
      text += split.text
      tail = split.rest
    }
  }
}

# Wait until the latest painted frame contains `needle` and no more bytes arrive for a short
# quiet period, so the frame is complete (the screen was cleared before it).
proc read_until_frame(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    if has(last_frame(text), needle) {
      let quiet = unix.poll_fd(fd, ["readable"], timeout_ms: 40)?
      if quiet.is_empty() { return Ok(text) }
    }
    assert left > 0, f"timed out waiting for frame {needle}; got {last_frame(text)[-600..]}"
    left -= 1
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when ready.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      let split = input.utf8_split(bytes.concat([tail, part]))
      text += split.text
      tail = split.rest
    }
  }
}

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc tool_sse(calls: List[ToolCall], usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(calls.len()) {
      let call = calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let finish: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield finish
    let usage: Any = {id: "chat-tool", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}}
    yield usage
  }
  sse(rows)
}

proc final_sse(text: Str, usage_in: Int, usage_out: Int) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}},
  ])
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc accept_request(listener: TcpListener, wait_time: Duration) -> Result[Peer, Error] {
  loop {
    let peer = listener.accept(timeout: wait_time)?
    let body = read_request(peer)?
    if "Generate a short title" in body {
      answer(peer, final_sse("", 2, 0)?)
      continue
    }
    return Ok(Peer(conn: peer, body:))
  }
}

proc tool_names(request: Map[Any]) -> Result[List[Str], Error] {
  let rows = request.get("tools")?.require(List[Any])?
  let names: List[Str] = collect {
    for item in rows {
      let fields = item.require(Map[Any])?
      let function_value = fields.get("function")?.require(Map[Any])?
      yield function_value.get("name")?.require(Str)?
    }
  }
  Ok(names)
}

proc messages_of(request: Map[Any]) -> Result[List[Any], Error] {
  request.get("messages")?.require()?
}

proc content_at(messages: List[Any], index: Int) -> Result[Str, Error] {
  let fields = messages[index].require(Map[Any])?
  Ok(fields.get("content")?.require(Str) ?? "")
}

proc last_content(messages: List[Any]) -> Result[Str, Error] {
  content_at(messages, messages.len() - 1)
}

proc settings_with(port: Int, permission_map: Map[Any], tools: List[Str]) -> Map[Any] {
  let metadata = {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}
  let provider = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": metadata}}
  {permission: permission_map, tools: tools, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}}
}

proc write_fixture_files(home: Path, root: Path, modules: Str, settings: Map[Any]) {
  (home / ".fx").mkdir()
  (home / "work").mkdir()
  (home / ".agents/instructions").mkdir()
  (home / ".agents/instructions/AGENTS.md").write("Trusted marker: follow the contract.")
  (home / "work/note.txt").write("secret note")
  (home / "work/existing.txt").write("alpha\nbeta\n")
  (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
  (home / ".fx/settings.json").write(json.encode(settings)?)
  Ok(())
}

proc launch_command(runtime: Path, root: Path, home: Path, modules: Str, tui_args: Str) -> Command {
  let env_text = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env_text} '{runtime}' '{root}/src/main.xsh' -- tui {tui_args} 2>{home}/child.err"
  process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
}

proc read_ready(master: Int, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = ""
  var tail = b""
  var tries = 0
  while !has(text, needle) and tries < attempts {
    tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert has(text, needle), f"no {needle} frame after {attempts} polls; text={strip_ansi(text)[-800..]}"
  Ok(text)
}

proc wait_exit(home: Path) {
  wait until (home / "status.txt").exists() ?? false within 20s every 10ms
  assert (home / "status.txt").exists() ?? false, f"tui launch did not exit; err={(home / "child.err").read_text() ?? "none"}"
  let status = (home / "status.txt").read_text()?
  assert status == "tui=0\n", f"unexpected exit {status}; err={(home / "child.err").read_text() ?? "none"}"
  Ok(())
}

proc leave_tui(master: Int, text: Str) {
  let _ = unix.write_fd(master, bytes.from_text("\u{3}\u{3}"))?
  let _ = read_until(master, text, "\u{1b}[<u", 300)?
  Ok(())
}


proc serve_question_freeform(listener: TcpListener) {
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent", "ask_user_question"]
  let call = ToolCall(id: "call-q", name: "ask_user_question", arguments: json.encode({questions: [{question: "Pick one?", options: [{label: "Alpha", description: "first"}, {label: "Beta"}]}]})?)
  answer(first.conn, tool_sse([call], 3, 2)?)
  let second = accept_request(listener, 90s)?
  let after: Map[Any] = json.decode(second.body)?.require()?
  let result = last_content(messages_of(after)?)?
  assert result == "[{\"question\":\"Pick one?\",\"answer\":\"custom answer\"}]", result
  answer(second.conn, final_sse("free done", 4, 2)?)
  Ok(())
}

proc drive_question_freeform(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 30, cols: 100, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "full access · local-model", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("ask me\r"))?
  text = read_until(pty.master, text, "Pick one?", 900)?
  text = read_until_frame(pty.master, text, "3) Other", 900)?
  assert has(last_frame(text), "1–3 choose now    ↑↓ options    enter answer    esc cancel")
  # choosing Other opens the freeform slot: the row is empty with a cursor and the hint changes
  let _ = unix.write_fd(pty.master, bytes.from_text("3"))?
  text = read_until_frame(pty.master, text, "type answer", 900)?
  assert has(last_frame(text), "↑↓←→ cursor")
  # type, move the cursor left, and insert a letter before the final r
  let _ = unix.write_fd(pty.master, bytes.from_text("custom answr"))?
  text = read_until_frame(pty.master, text, "3) custom answr", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}[D"))?
  let _ = unix.write_fd(pty.master, bytes.from_text("e"))?
  text = read_until_frame(pty.master, text, "3) custom answer", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("\r"))?
  text = read_until_frame(pty.master, text, "free done", 900)?
  text = read_until_frame(pty.master, text, "s (↑", 900)?
  assert has(last_frame(text), "1) Pick one?")
  assert has(last_frame(text), "custom answer")
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_panels_question_freeform_flow {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    write_fixture_files(home, root, modules, settings_with(port, {read: "allow", edit: "allow", shell: "allow"}, ["read_file", "write_file", "edit_file", "shell"]))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_question_freeform(listener)
        "served"
      } else {
        drive_question_freeform(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes == ["served", "driven"]
  }
}

proc serve_question_batch(listener: TcpListener) {
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent", "ask_user_question"]
  let call = ToolCall(id: "call-qb", name: "ask_user_question", arguments: json.encode({questions: [{question: "First pick?", options: [{label: "Alpha"}, {label: "Beta"}]}, {question: "Second pick?", options: [{label: "Gamma"}, {label: "Delta"}]}]})?)
  answer(first.conn, tool_sse([call], 3, 2)?)
  let second = accept_request(listener, 90s)?
  let after: Map[Any] = json.decode(second.body)?.require()?
  let result = last_content(messages_of(after)?)?
  assert result == "[{\"question\":\"First pick?\",\"answer\":\"Alpha\"},{\"question\":\"Second pick?\",\"answer\":\"typed second\"}]", result
  answer(second.conn, final_sse("batch done", 4, 2)?)
  Ok(())
}

proc drive_question_batch(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 30, cols: 100, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "full access · local-model", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("ask me twice\r"))?
  text = read_until_frame(pty.master, text, "First pick?", 900)?
  assert has(last_frame(text), "Question 1 of 2"), last_frame(text)
  # choosing option 1 answers the first page and advances to the second
  let _ = unix.write_fd(pty.master, bytes.from_text("1"))?
  text = read_until_frame(pty.master, text, "Second pick?", 900)?
  assert has(last_frame(text), "Question 2 of 2"), last_frame(text)
  # Tab cycles back to the first page and forward again without answering
  let _ = unix.write_fd(pty.master, bytes.from_text("\t"))?
  text = read_until_frame(pty.master, text, "First pick?", 900)?
  assert has(last_frame(text), "Question 1 of 2"), last_frame(text)
  let _ = unix.write_fd(pty.master, bytes.from_text("\t"))?
  text = read_until_frame(pty.master, text, "Second pick?", 900)?
  assert has(last_frame(text), "Question 2 of 2")
  # Other on the second page takes a freeform answer
  let _ = unix.write_fd(pty.master, bytes.from_text("3"))?
  text = read_until_frame(pty.master, text, "↑↓ cursor", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("typed second"))?
  text = read_until_frame(pty.master, text, "3) typed second", 900)?
  let _ = unix.write_fd(pty.master, bytes.from_text("\r"))?
  text = read_until_frame(pty.master, text, "batch done", 900)?
  text = read_until_frame(pty.master, text, "s (↑", 900)?
  let final = last_frame(text)
  assert has(final, "1) First pick?") and has(final, "2) Second pick?")
  assert has(final, "Alpha") and has(final, "typed second")
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_panels_question_batch_flow {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    write_fixture_files(home, root, modules, settings_with(port, {read: "allow", edit: "allow", shell: "allow"}, ["read_file", "write_file", "edit_file", "shell"]))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_question_batch(listener)
        "served"
      } else {
        drive_question_batch(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes == ["served", "driven"]
  }
}

proc serve_file_review(listener: TcpListener) {
  # Turn one: choice 3 denies the write and nothing is created.
  let first = accept_request(listener, 90s)?
  let request_one: Map[Any] = json.decode(first.body)?.require()?
  assert tool_names(request_one)? == ["read_file", "write_file", "edit_file", "shell", "ask_user_question"]
  answer(first.conn, tool_sse([ToolCall(id: "deny1", name: "write_file", arguments: json.encode({path: "blocked.txt", content: "never\n"})?)], 3, 2)?)
  let second = accept_request(listener, 90s)?
  let after_deny: Map[Any] = json.decode(second.body)?.require()?
  let denied = last_content(messages_of(after_deny)?)?
  assert "tool_permission_denied" in denied, denied
  answer(second.conn, final_sse("denied done", 4, 2)?)

  # Turn two: Escape denies the write too.
  let third = accept_request(listener, 90s)?
  let request_two: Map[Any] = json.decode(third.body)?.require()?
  assert last_content(messages_of(request_two)?)? == "deny escape"
  answer(third.conn, tool_sse([ToolCall(id: "deny2", name: "write_file", arguments: json.encode({path: "escaped.txt", content: "never\n"})?)], 3, 2)?)
  let fourth = accept_request(listener, 90s)?
  let after_escape: Map[Any] = json.decode(fourth.body)?.require()?
  let escaped = last_content(messages_of(after_escape)?)?
  assert "tool_permission_denied" in escaped, escaped
  answer(fourth.conn, final_sse("escape denied", 4, 2)?)

  # Turn three: choice 1 applies the write, then choice 1 applies the edit.
  let fifth = accept_request(listener, 90s)?
  let request_three: Map[Any] = json.decode(fifth.body)?.require()?
  assert last_content(messages_of(request_three)?)? == "make the files"
  answer(fifth.conn, tool_sse([ToolCall(id: "w1", name: "write_file", arguments: json.encode({path: "new.txt", content: "hello\nworld\n"})?)], 3, 2)?)
  let sixth = accept_request(listener, 90s)?
  let after_write: Map[Any] = json.decode(sixth.body)?.require()?
  assert "wrote new.txt" in last_content(messages_of(after_write)?)?
  answer(sixth.conn, tool_sse([ToolCall(id: "e1", name: "edit_file", arguments: json.encode({path: "existing.txt", old_string: "beta", new_string: "BETA\ngamma"})?)], 3, 2)?)
  let seventh = accept_request(listener, 90s)?
  let after_edit: Map[Any] = json.decode(seventh.body)?.require()?
  assert "edited existing.txt" in last_content(messages_of(after_edit)?)?
  answer(seventh.conn, final_sse("review done", 4, 2)?)
  Ok(())
}

proc drive_file_review(home: Path, runtime: Path, root: Path, modules: Str) {
  let pty = unix.open_pty()?
  defer unix.close_fd(pty.master)
  defer unix.close_fd(pty.replica)
  let _ = unix.set_window_size(rows: 30, cols: 100, fd: pty.replica)?
  let _child = unix.spawn_with_tty(launch_command(runtime, root, home, modules, "--ask --provider omlx --model local-model --effort low"), tty: pty.name)?
  var text = read_ready(pty.master, "ask · local-model", 900)?

  # Turn one: the full-screen write review; choice 3 denies it.
  let _ = unix.write_fd(pty.master, bytes.from_text("deny write\r"))?
  text = read_until_frame(pty.master, text, "Permission needed · Review change", 900)?
  var frame = last_frame(text)
  assert has(frame, "blocked.txt  ·  Apply this change?"), frame
  assert has(frame, "Write · +1  -0"), frame
  assert has(frame, "      1 + never"), frame
  assert has(frame, "  ❯ 1  Apply once"), frame
  assert has(frame, "    2  Apply + allow workspace file access for this session"), frame
  assert has(frame, "    3  Don't apply"), frame
  let _ = unix.write_fd(pty.master, bytes.from_text("3"))?
  text = read_until_frame(pty.master, text, "denied done", 900)?
  text = read_until_frame(pty.master, text, "s (↑", 900)?
  assert !((home / "work/blocked.txt").exists() ?? true)

  # Turn two: Escape denies the review.
  let _ = unix.write_fd(pty.master, bytes.from_text("deny escape\r"))?
  text = read_until_frame(pty.master, text, "escaped.txt", 900)?
  assert has(last_frame(text), "Permission needed · Review change"), last_frame(text)
  let _ = unix.write_fd(pty.master, bytes.from_text("\u{1b}"))?
  text = read_until_frame(pty.master, text, "escape denied", 900)?
  text = read_until_frame(pty.master, text, "s (↑", 900)?
  assert !((home / "work/escaped.txt").exists() ?? true)

  # Turn three: choice 1 applies the write; the edit review shows the diff; choice 1 applies it.
  let _ = unix.write_fd(pty.master, bytes.from_text("make the files\r"))?
  text = read_until_frame(pty.master, text, "new.txt  ·  Apply this change?", 900)?
  frame = last_frame(text)
  assert has(frame, "      1 + hello"), frame
  assert has(frame, "      2 + world"), frame
  assert has(frame, "Write · +2  -0"), frame
  let _ = unix.write_fd(pty.master, bytes.from_text("1"))?
  text = read_until_frame(pty.master, text, "existing.txt  ·  Apply this change?", 900)?
  frame = last_frame(text)
  assert has(frame, "Edit · +2  -1"), frame
  assert has(frame, "      1   alpha"), frame
  assert has(frame, "      2 - beta"), frame
  assert has(frame, "      2 + BETA"), frame
  assert has(frame, "      3 + gamma"), frame
  let _ = unix.write_fd(pty.master, bytes.from_text("1"))?
  text = read_until_frame(pty.master, text, "review done", 900)?
  text = read_until_frame(pty.master, text, "s (↑", 900)?
  assert (home / "work/new.txt").read_text()? == "hello\nworld\n"
  assert (home / "work/existing.txt").read_text()? == "alpha\nBETA\ngamma\n"
  leave_tui(pty.master, text)
  wait_exit(home)
  Ok(())
}

test tui_panels_file_review_flow {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    write_fixture_files(home, root, modules, settings_with(port, {read: "allow", edit: "ask", shell: "deny"}, ["read_file", "write_file", "edit_file", "shell"]))
    let outcomes = ["serve", "drive"] |> par-map(jobs: 2) { |job|
      if job == "serve" {
        serve_file_review(listener)
        "served"
      } else {
        drive_file_review(home, runtime, root, modules)
        "driven"
      }
    } |> collect()
    let _ = listener.close()
    assert outcomes == ["served", "driven"]
  }
}
