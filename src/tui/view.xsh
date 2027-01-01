##! Frame composition for the terminal screen: welcome header, transcript, composer and statusline.

use config.identity
use tui
use permission.mode as pmode
use tui.input
use tui.screen
use tui.style

# FX's default auto-compaction threshold percent shown in the statusline.
const AUTO_COMPACT_PERCENT = 80
# fx_dark theme slots the composer and statusline use.
const FG_STATUSLINE = 245
const FG_ACCENT = 252
const FG_MARKER = 255
const VERSION_LABEL = "𝒇x"
const FULL_ACCESS_NOTE = "Full access enabled: fx permission checks disabled"

## What the statusline shows besides the screen: permission mode, model and context window.
export type Chrome = {mode: pmode.Mode, model: Str, context_window: Int?, effort: Str?}

## One painted frame: rows from the top of the screen plus the composer cursor (0-based).
export type Frame = {rows: List[List[style.Span]], cursor_row: Int, cursor_col: Int, cursor_visible: Bool}

## The width available beside the two-cell composer gutter.
export pure input_width(width: Int) -> Int {
  if width > 2 { width - 2 } else { 1 }
}

## The model name as the statusline shows it: no provider prefix, Claude ids shortened.
export pure compact_model(model: Str) -> Str {
  var start = 0
  let total = model.count_chars()
  for index in range(total) {
    if model[index..index + 1] == "/" { start = index + 1 }
  }
  let bare = model[start..total]
  if !bare.starts_with("claude-") { return bare }
  let name = bare[7..bare.count_chars()]
  if name.starts_with("opus-") { return "opus " + name[5..name.count_chars()] }
  if name.starts_with("sonnet-") { return "sonnet " + name[7..name.count_chars()] }
  if name.starts_with("haiku-") { return "haiku " + name[6..name.count_chars()] }
  name
}

## FX's compact token count: 950, 1.2k, 12k, 1.5M.
export pure token_count(tokens: Int) -> Str {
  return f"{tokens}" when tokens < 1000
  let whole = tokens / 1000
  let tenths = (tokens % 1000) / 100
  return f"{whole}.{tenths}k" when whole < 10 and tenths > 0
  f"{whole}k"
}

# FX's statusline usage count: 12, 1.2k, 12k, 1.5M.
pure usage_count(label: Str, count: Int) -> Str {
  return f"{label}{count}" when count < 1000
  return f"{label}{count / 1000}.{count / 100 % 10}k" when count < 10000
  return f"{label}{count / 1000}k" when count < 1000000
  f"{label}{count / 1000000}.{count / 100000 % 10}M"
}

## The turn duration label: seconds, then minutes and seconds.
export pure duration_label(seconds: Int) -> Str {
  return f"{seconds}s" when seconds < 60
  f"{seconds / 60}m {seconds % 60}s"
}

## The welcome header: the two-row block every screen starts with.
export pure welcome() -> List[List[style.Span]] {
  var row = style.span(VERSION_LABEL, style.strong())
  row = style.append(row, f" v{identity.VERSION} · Run /help for commands", style.colour(FG_STATUSLINE))
  [row, style.empty_row()]
}

# Inline Markdown spans: paired **text** renders bold, an unclosed ** stays literal.
pure inline_spans(text: Str, base: style.Style) -> style.Row {
  let pieces = text.split("**")
  if pieces.len() == 1 { return style.span(text, base) }
  let pairs = (pieces.len() - 1) / 2
  var row = style.empty_row()
  for index in range(pieces.len()) {
    let piece = pieces[index]
    if index > pairs * 2 {
      row = style.append(row, "**" + piece, base)
    } else if index % 2 == 1 {
      row = style.append(row, piece, style.bolded(base))
    } else {
      row = style.append(row, piece, base)
    }
  }
  row
}

# Prompt rows: the ┃ rail in fg=255, one space, then the prompt text in bold.
pure prompt_rows(text: Str, width: Int) -> List[List[style.Span]] {
  let limit = input_width(width)
  var rows: List[List[style.Span]] = []
  for line in text.split("\n") {
    for wrapped in style.wrap(line, limit, style.strong()) {
      var row = style.span("┃", style.colour(FG_MARKER))
      row = style.append(row, " ", style.plain())
      row = style.extend(row, wrapped)
      rows += [row]
    }
  }
  rows
}

# Reply rows: a two-space gutter and inline Markdown wrapped at the terminal width.
pure reply_rows(text: Str, width: Int) -> List[List[style.Span]] {
  let limit = input_width(width)
  var rows: List[List[style.Span]] = []
  for line in text.split("\n") {
    for wrapped in style.wrap_spans(inline_spans(line, style.plain()), limit) {
      var row = style.span("  ", style.plain())
      row = style.extend(row, wrapped)
      rows += [row]
    }
  }
  rows
}

# Gutter rows for notices and failures, wrapped at the terminal width.
pure gutter_rows(text: Str, width: Int, tint: style.Style) -> List[List[style.Span]] {
  let limit = input_width(width)
  var rows: List[List[style.Span]] = []
  for line in text.split("\n") {
    for wrapped in style.wrap(line, limit, tint) {
      var row = style.span("  ", style.plain())
      row = style.extend(row, wrapped)
      rows += [row]
    }
  }
  rows
}

# The turn summary row `  0s (↑2 ↓5)` in fg=245.
pure summary_row(seconds: Int, inputs: Int, outputs: Int) -> style.Row {
  let text = f"  {duration_label(seconds)} (↑{token_count(inputs)} ↓{token_count(outputs)})"
  style.span(text, style.colour(FG_STATUSLINE))
}

# Tool call rows until the FX tool projection replaces them.
pure tool_start_row(name: Str, summary: Str) -> style.Row {
  var row = style.span("  ● ", style.colour(FG_MARKER))
  row = style.append(row, name, style.colour(FG_ACCENT))
  if !summary.is_empty() {
    row = style.append(row, " " + summary, style.colour(FG_STATUSLINE))
  }
  row
}

pure tool_end_row(name: Str, status: Str, text: Str) -> style.Row {
  let first = text.split("\n")[0]
  let detail = if first.is_empty() { "" } else { f": {first}" }
  style.span(f"    {name} {status}{detail}", style.colour(FG_STATUSLINE))
}

# The rows of one transcript entry at the terminal width.
pure entry_rows(entry: screen.Entry, width: Int) -> List[List[style.Span]] {
  match entry {
    screen.Prompt(text) => prompt_rows(text, width)
    screen.Reply(text) => reply_rows(text, width)
    screen.Summary(seconds, inputs, outputs) => [summary_row(seconds, inputs, outputs)]
    screen.Notice(text) => gutter_rows(text, width, style.colour(FG_STATUSLINE))
    screen.Failure(text) => gutter_rows(text, width, style.colour(FG_ACCENT))
    screen.ToolStart(name, summary) => [tool_start_row(name, summary)]
    screen.ToolEnd(name, status, text) => [tool_end_row(name, status, text)]
  }
}

## The transcript rows from the welcome header down: blocks separated by one blank row,
## with a trailing blank row after a non-prompt block.
export pure transcript(view: screen.Screen, width: Int) -> List[List[style.Span]] {
  var rows = welcome()
  for index in range(view.entries.len()) {
    if index > 0 { rows += [style.empty_row()] }
    rows += entry_rows(view.entries[index], width)
  }
  if !view.entries.is_empty() and !(view.entries[-1] is screen.Prompt(_)) {
    rows += [style.empty_row()]
  }
  rows
}

## The composer rows: each visual row has the ┃ rail in fg=255 and the draft text after it.
export pure composer_rows(draft: Str, width: Int) -> List[List[style.Span]] {
  let limit = input_width(width)
  var rows: List[List[style.Span]] = []
  for segment in input.segments(draft, limit) {
    var row = style.span("┃", style.colour(FG_MARKER))
    let text = input.row_text(draft, segment)
    if !text.is_empty() {
      row = style.append(row, " ", style.plain())
      row = style.append(row, text, style.plain())
    }
    rows += [row]
  }
  rows
}

# Append a status segment when it fits within limit (FX's appendStatusMetric).
pure metric(row: style.Row, segment: Str, dim: style.Style, limit: Int) -> style.Row {
  let used = style.row_width(row)
  let sep = if used > 0 { 3 } else { 0 }
  if used + sep + style.cells(segment) > limit { return row }
  style.append(row, " · " + segment, dim)
}

# The statusline text composed within limit: mode label, model, effort, context, cache hit,
# auto-compaction and session usage, in FX's segment order.
pure status_left(view: screen.Screen, chrome: Chrome, limit: Int) -> style.Row {
  let dim = style.colour(FG_STATUSLINE)
  let label = pmode.mode_label(chrome.mode)
  let model_label = compact_model(chrome.model)
  var row = style.empty_row()
  if style.cells(label) + 3 + style.cells(model_label) <= limit {
    row = if chrome.mode is pmode.Ask { style.span(label, dim) } else { style.span(label, style.colour(FG_ACCENT)) }
  }
  row = style.append(row, f" · {model_label}", dim)
  if let effort = chrome.effort {
    row = style.append(row, f" · {effort}", dim)
  }
  let usage = view.usage
  if usage.context > 0 {
    if let total = chrome.context_window {
      let pct = if total > 0 { usage.context * 100 / total } else { 0 }
      row = style.append(row, f" · {usage.context / 1000}k/{total / 1000}k {pct}%", dim)
    } else {
      row = style.append(row, f" · {usage.context / 1000}k", dim)
    }
  } else if let total = chrome.context_window {
    row = metric(row, f"?/{total / 1000}k", dim, limit)
  }
  if usage.inputs > 0 {
    row = metric(row, "CH?", dim, limit)
  }
  row = metric(row, f"auto{AUTO_COMPACT_PERCENT}%", dim, limit)
  if usage.inputs > 0 {
    row = metric(row, usage_count("in", usage.inputs), dim, limit)
    row = metric(row, usage_count("↓", usage.outputs), dim, limit)
    row = metric(row, "cost?", dim, limit)
  }
  row
}

# A status note fitted to the room beside the shortest model line (FX fitStatusNote).
pure fitted_note(note: Str, width: Int) -> Str {
  if note.is_empty() { return "" }
  let room = if width > 9 { width - 9 } else { 0 }
  if style.cells(note) <= room { return note }
  if room < 2 { return "" }
  tui.cell_clip(note, room - 1) + "…"
}

## The statusline row: either the armed quit cue, the pending permission prompt, or the mode
## statusline with the full-access danger note or a transient right-aligned status note.
export pure statusline(view: screen.Screen, chrome: Chrome, width: Int, exit_hint: Bool) -> style.Row {
  if let request = view.permission {
    let prompt = if request.path.is_empty() { f"allow {request.key}? [y/n]" } else { f"allow {request.key} {request.path}? [y/n]" }
    return style.clipped(style.span(prompt, style.colour(FG_ACCENT)), width)
  }
  if exit_hint {
    return style.clipped(style.span("press ctrl+c again to exit", style.colour(FG_STATUSLINE)), width)
  }
  let dim = style.colour(FG_STATUSLINE)
  var right_text = ""
  var right_style = dim
  var keep = false
  if chrome.mode is pmode.FullAccess and width >= style.cells(FULL_ACCESS_NOTE) {
    right_text = FULL_ACCESS_NOTE
    right_style = style.colour(FG_ACCENT)
    keep = true
  } else if !view.note.is_empty() {
    right_text = fitted_note(view.note, width)
  }
  let right_width = style.cells(right_text)
  var show = right_width > 0 and (if keep { width >= right_width } else { width > right_width })
  var limit = if show and width > right_width { width - right_width - 1 } else { width }
  var left = status_left(view, chrome, limit)
  if show and !keep and limit < 8 and style.row_width(left) > limit {
    # a status note gives way rather than cutting the model line below eight columns
    show = false
    limit = width
    left = status_left(view, chrome, width)
  }
  if limit == 0 {
    left = style.empty_row()
  } else if style.row_width(left) > limit {
    left = style.append(style.clipped(left, limit - 1), "…", dim)
  }
  return style.clipped(left, width) when !show
  let col = width - right_width
  let gap = col - style.row_width(left)
  var out = left
  out = style.extend(out, style.spaces(gap)) when gap > 0
  style.extend(out, style.span(right_text, right_style))
}

## Compose one frame: transcript at the top, then the composer rows, a blank divider row
## and the statusline; when the screen overflows the footer stays and the transcript scrolls.
export pure compose(view: screen.Screen, draft: Str, cursor: Int, width: Int, height: Int, chrome: Chrome, exit_hint: Bool) -> Frame {
  let rows = transcript(view, width)
  let composer = composer_rows(draft, width)
  let hint = statusline(view, chrome, width, exit_hint)
  let footer: List[List[style.Span]] = [@composer, style.empty_row(), hint]
  let footer_count = footer.len()
  var out: List[List[style.Span]] = []
  var footer_top = rows.len()
  if rows.len() + footer_count <= height {
    out = [@rows, @footer]
  } else {
    var room = height - footer_count
    if room < 0 { room = 0 }
    footer_top = room
    out = [@rows[rows.len() - room..rows.len()], @footer] when room > 0
    out = [@footer] when room == 0
  }
  var visible = out
  if height > 0 and out.len() > height {
    visible = out[out.len() - height..out.len()]
  }
  var clipped_rows: List[List[style.Span]] = []
  for row in visible {
    clipped_rows += [style.clipped(row, width)]
  }
  let position = input.cursor_at(draft, cursor, input_width(width))
  Frame(rows: clipped_rows, cursor_row: footer_top + position.row, cursor_col: 2 + position.col, cursor_visible: true)
}
