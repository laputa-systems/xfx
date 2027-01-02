##! Footer panels that stand in for the composer while a turn waits on the person: FX's approval
##! panel (`approval_ui.zig`) and question panel (`question_ui.zig`).

use tui
use tui.commands
use tui.screen
use tui.style

const APPROVAL_HINT = "1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel"

pure divider(width: Int, palette: commands.Palette) -> List[style.Span] {
  style.span("─".repeat(width) ?? "", palette.divider)
}

pure approval_options(permission: screen.Permission) -> List[Str] {
  let again = if permission.tool_name == "shell" or permission.key == "shell" {
    "Yes, and don't ask again for this exact command"
  } else {
    "Yes, and don't ask again for this exact action"
  }
  ["Yes", again, "No"]
}

# Header row: the bold title after the gutter and the right-aligned tag.
pure header_row(title: Str, tag: Str, width: Int, palette: commands.Palette) -> List[style.Span] {
  var row = style.span("  ", style.plain())
  row = style.append(row, title, style.bolded(style.plain()))
  let used = style.row_width(row)
  let tag_width = style.cells(tag)
  if !tag.is_empty() and width >= used + tag_width + 2 {
    let col = width - tag_width - 2
    let gap = col - used
    if gap > 0 { row = style.extend(row, style.spaces(gap)) }
    row = style.append(row, tag, palette.statusline)
  }
  row
}

## The approval panel rows (`approval_ui.zig`): rule, `Permission needed · Choose one`, the
## question, the command or path, three choices with the selected one accented, rule and hint.
export pure approval_rows(permission: screen.Permission, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let shell = permission.tool_name == "shell" or permission.key == "shell"
  let tag = if shell { "Command" } else { "" }
  var rows: List[List[style.Span]] = []
  rows += [divider(width, palette)]
  rows += [header_row("Permission needed · Choose one", tag, width, palette)]
  let question = if shell { "Would you like to run the following command?" } else { f"Would you like to allow {permission.key}?" }
  var prompt = style.span("  ", style.plain())
  prompt = style.append(prompt, question, style.bolded(style.plain()))
  rows += [prompt]
  rows += [style.empty_row()]
  let strong = palette.selected
  if shell {
    let shell = if permission.shell.is_empty() { "/bin/zsh" } else { permission.shell }
    rows += [style.span("  $ # runs in your shell (" + shell + ")", strong)]
    let command = if permission.command.is_empty() { permission.key } else { permission.command }
    for line in command.split("\n") {
      rows += [style.span("    " + line, strong)]
    }
  } else {
    let target = if !permission.path.is_empty() { permission.path } else if !permission.command.is_empty() { permission.command } else { permission.key }
    for line in target.split("\n") {
      rows += [style.span("    " + line, strong)]
    }
  }
  let options = approval_options(permission)
  let selected = if permission.selected < 0 { 0 } else if permission.selected > 2 { 2 } else { permission.selected }
  for index in range(options.len()) {
    let label = f"{index + 1}. {options[index]}"
    if index == selected {
      var row = style.span("  ❯ ", style.plain())
      row = style.append(row, label, strong)
      rows += [row]
    } else {
      rows += [style.span("    " + label, style.plain())]
    }
  }
  rows += [divider(width, palette)]
  rows += [style.span(APPROVAL_HINT, palette.statusline)]
  rows
}

# FX's description column for a row budget: 38 cells from 72 columns, 30 from 52.
pure description_column(width: Int) -> Int {
  return 38 when width >= 72
  return 30 when width >= 52
  0
}

# The widest predefined question hint (FX `questionInteractionHint`): it names the option count
# and adds the Tab instruction only for a batch.
pure predefined_wide(option_count: Int, batch: Bool) -> Str {
  let tab = if batch { "tab questions    " } else { "" }
  f"1–{option_count} choose now    ↑↓ options    {tab}enter answer    esc cancel"
}

# The fallback hint variants, widest first (FX `freeform_batch_hints`, `freeform_question_hints`,
# `predefined_batch_hints`, `predefined_question_hints`).
pure hint_variants(freeform: Bool, batch: Bool) -> List[Str] {
  return [
    "type answer    ↑↓←→ cursor    shift+↑↓ options    tab questions    enter answer    esc cancel",
    "↑↓ cursor · shift+↑↓ options · tab questions · enter answer · esc cancel",
    "shift+↑↓ options · tab questions · enter answer · esc cancel",
    "tab questions · enter answer · esc cancel",
    "enter answer · esc cancel",
  ] when freeform and batch
  return [
    "type answer    ↑↓←→ cursor    shift+↑↓ options    enter answer    esc cancel",
    "↑↓ cursor · shift+↑↓ options · enter answer · esc cancel",
    "shift+↑↓ options · enter answer · esc cancel",
    "enter answer · esc cancel",
  ] when freeform
  return [
    "↑↓ options · tab questions · enter answer · esc cancel",
    "tab questions · enter answer · esc cancel",
    "enter answer · esc cancel",
  ] when batch
  ["↑↓ options · enter answer · esc cancel", "enter answer · esc cancel"]
}

# The widest question hint that fits `width`: the generated predefined hint first, else the
# variants; null when none fits (FX `widestQuestionHint`).
pure widest_question_hint(wide: Str, variants: List[Str], width: Int) -> Str? {
  if !wide.is_empty() and style.cells(wide) <= width { return wide }
  for variant in variants {
    if style.cells(variant) <= width { return variant }
  }
  null
}

# The question panel's hint row: the widest fitting hint, and for a batch the right-aligned
# `Question N of M` counter, with the gap padded in the hint style (FX `questionInteractionHint`).
pure question_hint(question: screen.QuestionState, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let page = question.pages[question.current]
  let batch = question.pages.len() > 1
  let freeform = screen.question_freeform(question)
  let wide = if freeform { "" } else { predefined_wide(page.options.len(), batch) }
  let variants = hint_variants(freeform, batch)
  let counter = if batch { f"Question {question.current + 1} of {question.pages.len()}" } else { "" }
  if !counter.is_empty() {
    let limit = width - style.cells(counter) - 2
    if let hint = widest_question_hint(wide, variants, limit) {
      var row = style.span(hint, palette.statusline)
      let gap = width - style.cells(hint) - style.cells(counter)
      row = style.append(row, " ".repeat(gap) ?? "", palette.statusline) when gap > 0
      row = style.append(row, counter, palette.statusline)
      return [style.clipped(row, width)]
    }
  }
  let chosen = widest_question_hint(wide, variants, width) ?? variants[variants.len() - 1]
  [style.clipped(style.span(chosen, palette.statusline), width)]
}

# One row of the freeform draft: a character range (end exclusive) and whether it ended at a
# newline. Wide characters take two cells; a row breaks at the content width (FX
# `question_freeform_layout.nextLine`).
type DraftRow = {start: Int, end: Int, newline: Bool}

pure draft_rows(text: Str, width: Int) -> List[DraftRow] {
  let limit = if width < 1 { 1 } else { width }
  let total = text.count_chars()
  var rows: List[DraftRow] = []
  var start = 0
  var used = 0
  var index = 0
  loop {
    if index >= total {
      rows += [DraftRow(start: start, end: index, newline: false)]
      break
    }
    let ch = text[index..index + 1]
    if ch == "\n" {
      rows += [DraftRow(start: start, end: index, newline: true)]
      index += 1
      start = index
      used = 0
      continue
    }
    let w = style.cells(ch)
    if used + w > limit and index > start {
      rows += [DraftRow(start: start, end: index, newline: false)]
      start = index
      used = 0
    }
    used += w
    index += 1
  }
  rows
}

pure reverse_style() -> style.Style {
  {...style.plain(), reverse: true}
}

# The selected freeform option's rows: the ordinal prefix, the draft wrapped at the content
# width, and the cursor as a reverse cell (FX `writeSelectedFreeformOptionLines`). The cursor
# at the end of a full row moves to a continuation row of its own.
pure freeform_rows(prefix: Str, draft: Str, cursor: Int, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let selected_style = palette.selected
  let reverse = reverse_style()
  let prefix_cells = style.cells(prefix)
  let content_width = if width - prefix_cells > 0 { width - prefix_cells } else { 1 }
  let total = draft.count_chars()
  let at = if cursor < 0 { 0 } else if cursor > total { total } else { cursor }
  var rows = draft_rows(draft, content_width)
  if draft.is_empty() {
    var row = style.span(prefix, selected_style)
    row = style.append(row, " ", reverse)
    return [row]
  }
  let last = rows[rows.len() - 1]
  if at == total and !last.newline and style.cells(draft[last.start..last.end]) >= content_width {
    rows += [DraftRow(start: total, end: total, newline: false)]
  }
  var out: List[List[style.Span]] = []
  for index in range(rows.len()) {
    let row = rows[index]
    var line = if index == 0 { style.span(prefix, selected_style) } else { style.spaces(prefix_cells) }
    let content = draft[row.start..row.end]
    let inside = at >= row.start and at < row.end
    let at_end = at == row.end and (row.newline or index == rows.len() - 1 or rows[index + 1].start != row.end)
    if inside {
      let before = draft[row.start..at]
      let after = draft[at..row.end]
      line = style.append(line, before, selected_style)
      line = style.append(line, after[0..1], reverse)
      if after.count_chars() > 1 { line = style.append(line, after[1..], selected_style) }
    } else if at_end {
      line = style.append(line, content, selected_style)
      line = style.append(line, " ", reverse)
    } else {
      line = style.append(line, content, selected_style)
    }
    out += [line]
  }
  out
}

## The cursor index one draft row up or down at the same cell column, or null at the draft's
## first or last row (FX `question_freeform_layout.moveCursor`). FX keeps a preferred column
## across rows; this moves by the current row's column.
export pure draft_cursor_vertical(draft: Str, cursor: Int, content_width: Int, down: Bool) -> Int? {
  let rows = draft_rows(draft, content_width)
  let total = draft.count_chars()
  let at = if cursor < 0 { 0 } else if cursor > total { total } else { cursor }
  var current = rows.len() - 1
  for index in range(rows.len()) {
    let row = rows[index]
    if at >= row.start and at < row.end { current = index }
    if at == row.end and (row.newline or index == rows.len() - 1) { current = index }
  }
  let target_index = if down { current + 1 } else { current - 1 }
  if target_index < 0 or target_index >= rows.len() { return null }
  let from = rows[current]
  let column = style.cells(draft[from.start..at])
  let target = rows[target_index]
  if target.start == target.end { return target.start }
  var index = target.start
  var used = 0
  loop {
    break when index >= target.end
    let w = style.cells(draft[index..index + 1])
    break when used + w > column
    used += w
    index += 1
  }
  index
}

## The question panel rows (`question_ui.zig`): rule, the bold question, its options with the
## selected one accented and each description in its own column (the last option is the freeform
## `Other`, showing the typed draft and cursor when selected), rule and hint; a batch adds
## `Question N of M` at the right of the hint row.
export pure question_rows(question: screen.QuestionState, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  rows += [divider(width, palette)]
  guard question.current >= 0 and question.current < question.pages.len() else {
    rows += [style.empty_row()]
    rows += [divider(width, palette)]
    rows += [style.span("", palette.statusline)]
    return rows
  }
  let page = question.pages[question.current]
  let title_rows = style.wrap(page.title, if width > 2 { width - 2 } else { 1 }, style.bolded(style.plain()))
  for line in title_rows {
    rows += [style.span("  " + style.row_text(line), style.bolded(style.plain()))]
  }
  rows += [style.empty_row()]
  let selected_style = palette.selected
  let dim_style = palette.statusline
  let desc_col = description_column(width)
  let freeform = screen.question_freeform(question)
  for index in range(page.options.len()) {
    let option = page.options[index]
    let prefix = f"    {index + 1}) "
    let chosen = index == page.selected
    let is_freeform = index == page.options.len() - 1
    if is_freeform and chosen {
      rows += freeform_rows(prefix, page.draft, page.cursor, width, palette)
      continue
    }
    let shown_label = if is_freeform and page.draft.is_empty() { option.label } else if is_freeform { page.draft } else { option.label }
    let option_style = if chosen { selected_style } else { dim_style }
    var row = style.span(prefix + shown_label, option_style)
    if !option.description.is_empty() {
      let label_end = style.cells(prefix + shown_label)
      if desc_col > 0 and label_end + 2 <= desc_col - 1 {
        let gap = desc_col - 1 - label_end
        row = style.extend(row, style.spaces(gap))
        row = style.append(row, option.description, dim_style)
      } else {
        row = style.append(row, "  " + option.description, dim_style)
      }
    }
    rows += [style.clipped(row, width)]
  }
  rows += [style.empty_row()]
  rows += [divider(width, palette)]
  rows += question_hint(question, width, palette)
  rows
}

# --- FX's full-screen file-change review (approval_screen.zig, approval_ui.zig) ----------------

const REVIEW_CONTEXT = 5
const REVIEW_NUMBER_MIN = 5
const REVIEW_LCS_LINES = 8000
const REVIEW_LCS_CELLS = 40000

type DiffLine = {op: Str, old_num: Int, new_num: Int, text: Str}
type ReviewLine = {op: Str, number: Int, text: Str, count: Int}
type FileDiff = {rows: List[ReviewLine], additions: Int, deletions: Int}

pure digits(value: Int) -> Int {
  var remaining = value
  var count = 1
  loop {
    break when remaining < 10
    remaining = remaining / 10
    count += 1
  }
  count
}

# The lines of a text as FX counts them (`countTextLines`): a final newline ends the last line
# and adds no empty one.
pure text_lines(text: Str) -> List[Str] {
  if text.is_empty() { return [] }
  var parts = text.split("\n")
  if !parts.is_empty() and parts[parts.len() - 1].is_empty() { parts = parts[0..parts.len() - 1] }
  parts
}

pure trailing_marker(old_text: Str, new_text: Str, old_side: Bool) -> Str? {
  if old_text.is_empty() or new_text.is_empty() { return null }
  let old_newline = old_text.ends_with("\n")
  let new_newline = new_text.ends_with("\n")
  if old_newline == new_newline { return null }
  return "(trailing newline removed)" when old_side and old_newline
  return "(trailing newline added)" when !old_side and new_newline
  null
}

# FX's computed diff (`diff.zig compute`): one LCS table, backtracked from the end, additions
# before deletions on a tie so a changed block lists its removed lines first.
pure lcs_diff(old_lines: List[Str], new_lines: List[Str]) -> List[DiffLine] {
  let n = old_lines.len()
  let m = new_lines.len()
  var table: List[List[Int]] = []
  for i in range(n + 1) {
    var row: List[Int] = []
    for j in range(m + 1) { row += [0] }
    table += [row]
  }
  for i in range(1, n + 1) {
    for j in range(1, m + 1) {
      if old_lines[i - 1] == new_lines[j - 1] {
        table[i][j] = table[i - 1][j - 1] + 1
      } else {
        let left = table[i][j - 1]
        let up = table[i - 1][j]
        table[i][j] = if left > up { left } else { up }
      }
    }
  }
  var backwards: List[DiffLine] = []
  var oi = n
  var ni = m
  loop {
    break when oi <= 0 and ni <= 0
    if oi > 0 and ni > 0 and old_lines[oi - 1] == new_lines[ni - 1] {
      backwards += [DiffLine(op: "equal", old_num: oi, new_num: ni, text: old_lines[oi - 1])]
      oi -= 1
      ni -= 1
    } else if ni > 0 and (oi == 0 or table[oi][ni - 1] >= table[oi - 1][ni]) {
      backwards += [DiffLine(op: "add", old_num: 0, new_num: ni, text: new_lines[ni - 1])]
      ni -= 1
    } else {
      backwards += [DiffLine(op: "remove", old_num: oi, new_num: 0, text: old_lines[oi - 1])]
      oi -= 1
    }
  }
  var out: List[DiffLine] = []
  for index in range(backwards.len()) {
    out += [backwards[backwards.len() - 1 - index]]
  }
  out
}

# FX's fallback diff for files too large for the LCS table (`FallbackReview`): the common prefix
# and suffix stay equal and the whole middle is removed then added.
pure fallback_diff(old_lines: List[Str], new_lines: List[Str]) -> List[DiffLine] {
  let n = old_lines.len()
  let m = new_lines.len()
  var prefix = 0
  loop {
    break when prefix >= n or prefix >= m
    break when old_lines[prefix] != new_lines[prefix]
    prefix += 1
  }
  var suffix = 0
  loop {
    break when prefix + suffix >= n or prefix + suffix >= m
    break when old_lines[n - 1 - suffix] != new_lines[m - 1 - suffix]
    suffix += 1
  }
  var out: List[DiffLine] = []
  for index in range(prefix) {
    out += [DiffLine(op: "equal", old_num: index + 1, new_num: index + 1, text: old_lines[index])]
  }
  for index in range(prefix, n - suffix) {
    out += [DiffLine(op: "remove", old_num: index + 1, new_num: 0, text: old_lines[index])]
  }
  for index in range(prefix, m - suffix) {
    out += [DiffLine(op: "add", old_num: 0, new_num: index + 1, text: new_lines[index])]
  }
  for offset in range(suffix) {
    let old_index = n - suffix + offset
    let new_index = m - suffix + offset
    out += [DiffLine(op: "equal", old_num: old_index + 1, new_num: new_index + 1, text: old_lines[old_index])]
  }
  out
}

pure context_line(line: DiffLine) -> ReviewLine {
  ReviewLine(op: "context", number: line.new_num, text: line.text, count: 0)
}

# Compresses equal runs to five context lines at each side of a change and an elision row
# (`{n} unchanged lines ⋯`) for the rest (FX `visitComputedReviewRows`).
pure compress_diff(ops: List[DiffLine]) -> List[ReviewLine] {
  var out: List[ReviewLine] = []
  var index = 0
  loop {
    break when index >= ops.len()
    let line = ops[index]
    if line.op != "equal" {
      let review = if line.op == "add" {
        ReviewLine(op: "addition", number: line.new_num, text: line.text, count: 0)
      } else {
        ReviewLine(op: "deletion", number: line.old_num, text: line.text, count: 0)
      }
      out += [review]
      index += 1
      continue
    }
    let run_start = index
    loop {
      break when index >= ops.len()
      break when ops[index].op != "equal"
      index += 1
    }
    let run_end = index
    if run_start == 0 {
      let context_start = if run_end - REVIEW_CONTEXT > run_start { run_end - REVIEW_CONTEXT } else { run_start }
      if context_start > run_start {
        out += [ReviewLine(op: "elision", number: 0, text: "", count: context_start - run_start)]
      }
      for position in range(context_start, run_end) {
        out += [context_line(ops[position])]
      }
    } else if run_end == ops.len() {
      let context_end = if run_start + REVIEW_CONTEXT < run_end { run_start + REVIEW_CONTEXT } else { run_end }
      for position in range(run_start, context_end) {
        out += [context_line(ops[position])]
      }
      if run_end > context_end {
        out += [ReviewLine(op: "elision", number: 0, text: "", count: run_end - context_end)]
      }
    } else {
      let first_end = if run_start + REVIEW_CONTEXT < run_end { run_start + REVIEW_CONTEXT } else { run_end }
      let last_start = if run_end - REVIEW_CONTEXT > first_end { run_end - REVIEW_CONTEXT } else { first_end }
      for position in range(run_start, first_end) {
        out += [context_line(ops[position])]
      }
      if last_start > first_end {
        out += [ReviewLine(op: "elision", number: 0, text: "", count: last_start - first_end)]
      }
      for position in range(last_start, run_end) {
        out += [context_line(ops[position])]
      }
    }
  }
  out
}

# The file review's diff rows between the before and after content, with FX's header counts.
pure file_diff(old_text: Str, new_text: Str) -> FileDiff {
  let old_marker = trailing_marker(old_text, new_text, true)
  let new_marker = trailing_marker(old_text, new_text, false)
  var old_lines = text_lines(old_text)
  var new_lines = text_lines(new_text)
  if let marker = old_marker { old_lines += [marker] }
  if let marker = new_marker { new_lines += [marker] }
  var ops: List[DiffLine] = []
  let cells = (old_lines.len() + 1) * (new_lines.len() + 1)
  if old_lines.len() + new_lines.len() <= REVIEW_LCS_LINES and cells <= REVIEW_LCS_CELLS {
    ops = lcs_diff(old_lines, new_lines)
  } else {
    ops = fallback_diff(old_lines, new_lines)
  }
  var additions = 0
  var deletions = 0
  for line in ops {
    if line.op == "add" { additions += 1 }
    if line.op == "remove" { deletions += 1 }
  }
  if additions == 0 and deletions == 0 {
    return FileDiff(rows: [ReviewLine(op: "notice", number: 0, text: "No content changes", count: 0)], additions: 0, deletions: 0)
  }
  FileDiff(rows: compress_diff(ops), additions:, deletions:)
}

# Hard cell-width chunks of a review line (FX cuts review rows at the cell limit).
pure cell_chunks(text: Str, width: Int) -> List[Str] {
  let limit = if width < 1 { 1 } else { width }
  if text.is_empty() { return [""] }
  var chunks: List[Str] = []
  var start = 0
  var used = 0
  var index = 0
  let total = text.count_chars()
  loop {
    break when index >= total
    let ch = text[index..index + 1]
    let w = style.cells(ch)
    if used + w > limit and index > start {
      chunks += [text[start..index]]
      start = index
      used = 0
    }
    used += w
    index += 1
  }
  chunks += [text[start..total]]
  chunks
}

# The prefix width of one review row: 2 + the right-aligned number (at least five cells) + the
# sign and its trailing space; a notice has no sign, a continuation row is blank.
pure review_prefix_width(row: ReviewLine, first: Bool) -> Int {
  if !first { return REVIEW_NUMBER_MIN + 5 }
  if row.op == "notice" { return REVIEW_NUMBER_MIN + 4 }
  let width = if row.number > 0 { digits(row.number) } else { REVIEW_NUMBER_MIN }
  (if width > REVIEW_NUMBER_MIN { width } else { REVIEW_NUMBER_MIN }) + 5
}

pure review_row_style(row: ReviewLine, palette: commands.Palette) -> style.Style {
  return palette.accent when row.op == "addition" or row.op == "deletion"
  palette.statusline
}

pure review_sign(row: ReviewLine) -> Str {
  return "+" when row.op == "addition"
  return "-" when row.op == "deletion"
  return "⋯" when row.op == "elision"
  " "
}

# The rows of one review line: the number, sign and text of a diff row wrapped at the cell
# limit, continuation rows indented to the text column (`ReviewRowPainter`).
pure review_line_rows(row: ReviewLine, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let plain = style.plain()
  let text = if row.op == "elision" { f"{row.count} unchanged lines ⋯" } else { row.text }
  let prefix_width = review_prefix_width(row, true)
  let continuation_width = review_prefix_width(row, false)
  let first_budget = width - prefix_width
  let chunks = cell_chunks(text, if row.op == "notice" { width - prefix_width } else if row.op == "elision" { width - prefix_width } else { if first_budget > 0 { first_budget } else { 1 } })
  let text_style = review_row_style(row, palette)
  var rows: List[List[style.Span]] = []
  for index in range(chunks.len()) {
    let chunk = chunks[index]
    var out: List[style.Span] = []
    if row.op == "notice" {
      out = style.spaces(prefix_width)
      out = style.append(out, chunk, text_style)
    } else if row.op == "elision" {
      out = style.spaces(8)
      out = style.append(out, "⋯", text_style)
      out = style.append(out, " ", plain)
      out = style.append(out, chunk, text_style)
    } else if index == 0 {
      let number_width = if row.number > 0 { digits(row.number) } else { REVIEW_NUMBER_MIN }
      let field = if number_width > REVIEW_NUMBER_MIN { number_width } else { REVIEW_NUMBER_MIN }
      out = style.spaces(2 + field - (if row.number > 0 { digits(row.number) } else { 0 }))
      if row.number > 0 {
        out = style.append(out, f"{row.number}", palette.statusline)
      }
      out = style.append(out, " ", plain)
      out = style.append(out, review_sign(row), text_style)
      out = style.append(out, " ", plain)
      out = style.append(out, chunk, text_style)
    } else {
      out = style.spaces(continuation_width)
      out = style.append(out, chunk, text_style)
    }
    rows += [style.clipped(out, width)]
  }
  rows
}

# A path shortened from the left with a leading ellipsis when it does not fit (`projectFileApprovalPath`).
pure fit_path_tail(path: Str, budget: Int) -> Str {
  if style.cells(path) <= budget { return path }
  if budget <= 1 { return "" }
  # Take the longest suffix that fits in budget - 1 cells.
  let total = path.count_chars()
  var start = total
  var used = 0
  loop {
    break when start <= 0
    let ch = path[start - 1..start]
    let w = style.cells(ch)
    break when used + w > budget - 1
    used += w
    start -= 1
  }
  "…" + path[start..total]
}

pure file_choice_rows(permission: screen.Permission, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let labels = ["Apply once", "Apply + allow workspace file access for this session", "Don't apply"]
  let selected = if permission.selected < 0 { 0 } else if permission.selected > 2 { 2 } else { permission.selected }
  var rows: List[List[style.Span]] = []
  for index in range(3) {
    let label = labels[index]
    if index == selected {
      var row = style.spaces(2)
      row = style.append(row, f"❯ {index + 1}  {label}", palette.selected)
      rows += [style.clipped(row, width)]
    } else {
      var row = style.spaces(4)
      row = style.append(row, f"{index + 1}", palette.statusline)
      row = style.append(row, "  " + label, style.plain())
      rows += [style.clipped(row, width)]
    }
  }
  rows
}

pure file_header_row(permission: screen.Permission, additions: Int, deletions: Int, width: Int, palette: commands.Palette) -> List[style.Span] {
  let plain = style.plain()
  let inset = 2
  let margin = 2
  let inner = if width - inset - margin > 0 { width - inset - margin } else { 0 }
  let title = "Permission needed · Review change"
  let title_width = style.cells(title)
  let action = permission.action
  let action_width = style.cells(action)
  let show_stats = additions > 0 or deletions > 0
  let plus = f"+{additions}"
  let minus = f"-{deletions}"
  let stats_width = if show_stats { 4 + digits(additions) + digits(deletions) } else { 0 }
  let right_width = action_width + (if show_stats { 3 + stats_width } else { 0 })
  var row = style.spaces(if inset < width { inset } else { width })
  if action_width > inner or inner <= action_width or title_width + right_width + 1 > inner {
    row = style.append(row, tui.cell_clip(title, inner), style.bolded(plain))
    return style.clipped(row, width)
  }
  row = style.append(row, title, style.bolded(plain))
  let gap = inner - title_width - right_width
  if gap > 0 { row = style.append(row, " ".repeat(gap) ?? "", plain) }
  row = style.append(row, action, palette.statusline)
  if show_stats {
    row = style.append(row, " · ", plain)
    row = style.append(row, plus, palette.accent)
    row = style.append(row, "  ", plain)
    row = style.append(row, minus, palette.accent)
  }
  style.clipped(row, width)
}

pure file_question_row(permission: screen.Permission, width: Int, palette: commands.Palette) -> List[style.Span] {
  let plain = style.plain()
  let suffix = "  ·  Apply this change?"
  let budget = width - 2 - style.cells(suffix)
  let shown = fit_path_tail(permission.path, if budget > 0 { budget } else { 0 })
  var row = style.spaces(2)
  if !shown.is_empty() { row = style.append(row, shown, style.bolded(plain)) }
  row = style.append(row, suffix, plain)
  style.clipped(row, width)
}

pure file_chrome_rows(permission: screen.Permission, additions: Int, deletions: Int, width: Int, height: Int, palette: commands.Palette) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  let dotted = style.span("┄".repeat(width) ?? "", palette.divider)
  let hint = style.append(style.spaces(2), "1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel", palette.statusline)
  let choices = file_choice_rows(permission, width, palette)
  if height < 8 {
    for index in range(3) { rows += [choices[index]] }
    return rows
  }
  let header = file_header_row(permission, additions, deletions, width, palette)
  let question = file_question_row(permission, width, palette)
  if height >= 15 {
    rows += [dotted, header, style.empty_row(), question, style.empty_row()]
    rows += choices
    rows += [style.empty_row(), divider(width, palette), style.clipped(hint, width)]
  } else {
    rows += [dotted, header, question]
    rows += choices
    rows += [divider(width, palette), style.clipped(hint, width)]
  }
  rows
}

## FX's full-screen file-change review document (`approval_screen.zig paintFileApproval`): the
## transcript rows, a blank row and solid divider, the diff preview rows, then the chrome
## (dotted divider, header, question, choices, divider, hint). When the document is taller than
## the terminal, the last `height` rows show and `scroll` moves the window up.
export pure file_review_rows(permission: screen.Permission, transcript_rows: List[List[style.Span]], width: Int, height: Int, palette: commands.Palette, scroll: Int = 0) -> List[List[style.Span]] {
  if height <= 0 { return [] }
  let diff = file_diff(permission.old_text, permission.new_text)
  var review_rows: List[List[style.Span]] = []
  for row in diff.rows {
    for line in review_line_rows(row, width, palette) { review_rows += [line] }
  }
  var chrome = file_chrome_rows(permission, diff.additions, diff.deletions, width, height, palette)
  var document: List[List[style.Span]] = []
  for row in transcript_rows { document += [row] }
  if !transcript_rows.is_empty() and !review_rows.is_empty() {
    document += [style.empty_row()]
    document += [divider(width, palette)]
  }
  for row in review_rows { document += [row] }
  for row in chrome { document += [row] }
  if document.len() <= height { return document }
  let max_scroll = document.len() - height
  let clamped = if scroll < 0 { 0 } else if scroll > max_scroll { max_scroll } else { scroll }
  let end = document.len() - clamped
  document[end - height..end]
}
