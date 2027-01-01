##! Footer panels that stand in for the composer while a turn waits on the person: FX's approval
##! panel (`approval_ui.zig`) and question panel (`question_ui.zig`).

use tui.commands
use tui.screen
use tui.style

const APPROVAL_HINT = "1–3 choose now    ↑↓ options    tab amend    enter confirm    esc cancel"
const QUESTION_HINT = "1–3 choose now    ↑↓ options    enter answer    esc cancel"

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

## The question panel rows (`question_ui.zig`): rule, the bold question, its options with the
## selected one accented and each description in its own column, rule and hint.
export pure question_rows(question: screen.QuestionState, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  rows += [divider(width, palette)]
  rows += [style.span("  " + question.title, style.bolded(style.plain()))]
  rows += [style.empty_row()]
  let selected_style = palette.selected
  let dim_style = palette.statusline
  let desc_col = description_column(width)
  for index in range(question.options.len()) {
    let option = question.options[index]
    let prefix = f"    {index + 1}) "
    let chosen = index == question.selected
    let option_style = if chosen { selected_style } else { dim_style }
    var row = style.span(prefix + option.label, option_style)
    if !option.description.is_empty() {
      let label_end = style.cells(prefix + option.label)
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
  rows += [style.span(QUESTION_HINT, palette.statusline)]
  rows
}
