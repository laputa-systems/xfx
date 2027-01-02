##! Frame composition for the terminal screen: welcome header, transcript, composer, overlays and statusline.
use config.identity
use tui
use permission.mode as pmode
use tui.commands
use tui.input
use tui.markdown
use tui.overlay
use tui.panels
use tui.screen
use tui.story
use tui.style

# FX's default auto-compaction threshold percent shown in the statusline.
const AUTO_COMPACT_PERCENT = 80
const VERSION_LABEL = "𝒇x"
const FULL_ACCESS_NOTE = "Full access enabled: fx permission checks disabled"
const INTERRUPT_NOTE = "esc again to interrupt"
const CANCELLED_NOTE = "What can fx do differently?"
const REJECTED_HINT = "⚠ The provider rejected this request · press Esc"
# FX caps the statusline session title at this many cells (`max_session_title_cells`).
const SESSION_TITLE_CELLS = 32

## What the statusline shows besides the screen: permission mode, model, context window,
## theme, workspace and the settings that switch the statusline's optional segments.
export type Chrome = {
  mode: pmode.Mode,
  model: Str,
  context_window: Int?,
  effort: Str?,
  theme: Str = "fx",
  workspace: Str = "",
  statusline_context: Bool = true,
  statusline_session: Bool = false,
  statusline_workspace: Bool = false,
  session_title: Str = "",
  git_branch: Str = "",
  theme_palette: commands.Palette? = null,
  collapse_tool_calls: Bool = false,
  message_background: Bool = false,
  # FX's Fast and Ultrafast statusline marks (`⚡︎`, yellow for Ultrafast) and whether the
  # terminal takes truecolor (`render.zig` `ultrafastMarkerStyle`).
  fast_indicator: Bool = false,
  ultrafast_indicator: Bool = false,
  truecolor: Bool = true,
}

## One painted frame: rows from the top of the screen, the composer cursor (0-based) and
## the transcript scroll offset this frame was drawn at (the next frame's `scroll_top`).
export type Frame = {rows: List[List[style.Span]], cursor_row: Int, cursor_col: Int, cursor_visible: Bool, scroll_top: Int = 0, transcript_rows: Int = 0}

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

## The welcome header: the two-row block every fresh screen starts with.
export pure welcome_coloured(palette: commands.Palette) -> List[List[style.Span]] {
  var row = style.span(VERSION_LABEL, style.strong())
  row = style.append(row, f" v{identity.VERSION} · Run /help for commands", palette.statusline)
  [row, style.empty_row()]
}

## The welcome header in fx's default palette.
export pure welcome() -> List[List[style.Span]] {
  welcome_coloured(commands.default_palette())
}

## Prompt rows: the ┃ rail in the theme's user-card marker colour, one space, then the prompt text in bold.
## With `message_background` on, the cells after the rail carry FX's message fill (the
## guessed dark fill `48;5;236` + `38;5;255` when the terminal background is unknown),
## out to one cell before the right edge; the `off` palette draws no fill.
export pure prompt_rows(text: Str, width: Int, palette: commands.Palette, filled: Bool = false) -> List[List[style.Span]] {
  let limit = input_width(width)
  let use_fill = filled and palette.name != "off"
  var rows: List[List[style.Span]] = []
  for line in text.split("\n") {
    for wrapped in style.wrap(line, limit, style.strong()) {
      var row = style.span("┃", palette.marker)
      if use_fill {
        let fill_text = style.Style(fg: 255, bg: 236, bold: false, faint: false, italic: false, underline: false, reverse: false)
        let fill_space = style.Style(fg: null, bg: 236, bold: false, faint: false, italic: false, underline: false, reverse: false)
        row = style.append(row, " ", style.Style(fg: 255, bg: 236, bold: false, faint: false, italic: false, underline: false, reverse: false))
        for item in wrapped {
          row = style.append(row, item.text, style.Style(fg: 255, bg: 236, bold: item.style.bold, faint: item.style.faint, italic: item.style.italic, underline: item.style.underline, reverse: item.style.reverse))
        }
        let fill_width = if width > 1 { width - 1 } else { width }
        let used = style.row_width(row)
        if used < fill_width {
          row = style.append(row, " ".repeat(fill_width - used) ?? "", fill_space)
        }
      } else {
        row = style.append(row, " ", style.plain())
        row = style.extend(row, wrapped)
      }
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

# The turn summary row `  0s (↑2 ↓5)`, led by the turn recap when it has one.
pure summary_row(seconds: Int, inputs: Int, outputs: Int, recap: Str, palette: commands.Palette) -> style.Row {
  let text = f"  {recap}{duration_label(seconds)} (↑{token_count(inputs)} ↓{token_count(outputs)})"
  style.span(text, palette.statusline)
}

# The `▪ Cancelled · <text>` row: a warning marker, the label in the hint colour and a plain tail.
pure cancel_row(text: Str, palette: commands.Palette) -> style.Row {
  var row = style.span("▪", palette.warning)
  row = style.append(row, " ", style.plain())
  row = style.append(row, "Cancelled", palette.hint)
  row = style.append(row, " · " + text, style.plain()) unless text.is_empty()
  row
}

# A provider rejection body row `! {body}`.
pure rejected_row(body: Str, palette: commands.Palette) -> style.Row {
  var row = style.span("! ", style.bolded(palette.accent))
  style.append(row, body, palette.notice_text)
}

# A resolved question: `  1) <title>` and the muted answer under it.
pure question_resolution_rows(title: Str, answer: Str, palette: commands.Palette) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = [style.span("  " + title, style.plain())]
  if !answer.is_empty() {
    rows += [style.span("     " + answer, palette.statusline)]
  }
  rows
}

# Tool call rows for restored history entries.
pure tool_start_row(name: Str, summary: Str, palette: commands.Palette) -> style.Row {
  var row = style.span("  ● ", palette.hint)
  row = style.append(row, name, palette.accent)
  if !summary.is_empty() {
    row = style.append(row, " " + summary, palette.statusline)
  }
  row
}

pure tool_end_row(name: Str, status: Str, text: Str, palette: commands.Palette) -> style.Row {
  let first = text.split("\n")[0]
  let detail = if first.is_empty() { "" } else { f": {first}" }
  style.span(f"    {name} {status}{detail}", palette.statusline)
}

# Greedy word wrap where the first row has one limit and later rows another; a
# word wider than the row breaks at the cell limit and continues on the next row.
pure wrap_words(text: Str, first_limit: Int, next_limit: Int) -> List[Str] {
  var out: List[Str] = []
  var words: List[Str] = [word for word in text.trim().split(" ") if !word.is_empty()]
  if words.is_empty() { return out }
  var index = 0
  var first = true
  while index < words.len() {
    var limit = if first { first_limit } else { next_limit }
    if limit < 1 { limit = 1 }
    let word = words[index]
    if style.cells(word) > limit {
      let cut = tui.cell_clip(word, limit)
      out += [cut]
      let done = cut.count_chars()
      words[index] = word[done..word.count_chars()]
      first = false
      continue
    }
    var row = word
    var used = style.cells(word)
    index += 1
    while index < words.len() {
      let following = words[index]
      let w = style.cells(following)
      if used + 1 + w > limit { break }
      row += " " + following
      used += 1 + w
      index += 1
    }
    out += [row]
    first = false
  }
  out
}

# The `» label: text` system notice rows: `» ` in the notice label style, the label,
# then the text in the notice text style, wrapped at width-2 with a two-cell gutter.
pure system_rows(label: Str, text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let total = input_width(width)
  let prefix_width = if label.is_empty() { 2 } else { 2 + style.cells(label) + 2 }
  let first_limit = if total > prefix_width { total - prefix_width } else { 1 }
  let chunks = wrap_words(text, first_limit, if total > 2 { total - 2 } else { 1 })
  var rows: List[List[style.Span]] = []
  if chunks.is_empty() {
    var row = style.span("» ", palette.notice_label)
    row = style.append(row, label + ":", palette.hint) unless label.is_empty()
    return [row]
  }
  for index in range(chunks.len()) {
    let chunk = chunks[index]
    var row = style.empty_row()
    if index == 0 {
      row = style.append(row, "» ", palette.notice_label)
      if !label.is_empty() {
        row = style.append(row, label + ":", palette.hint)
        row = style.append(row, " ", palette.notice_text)
      }
      row = style.append(row, chunk, palette.notice_text)
    } else {
      row = style.span("  ", style.plain())
      row = style.append(row, chunk, palette.notice_text)
    }
    rows += [row]
  }
  rows
}

# A raw transcript block: plain lines at column 0 with no style of their own, each newline
# starting a row and trailing empty lines dropped (FX's `appendRaw`).
pure raw_rows(text: Str) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  var lines = text.split("\n")
  while !lines.is_empty() and lines[lines.len() - 1].is_empty() {
    lines = lines[0..lines.len() - 1]
  }
  for line in lines {
    rows += [style.span(line, style.plain())]
  }
  rows
}

# A `✗ Failed` / `✓ Context compacted (0s)` row: a bold warning glyph and the text.
pure status_line_row(glyph: Str, text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let chunks = wrap_words(text, if width > 4 { width - 4 } else { 1 }, if width > 4 { width - 4 } else { 1 })
  return [style.empty_row()] when chunks.is_empty()
  var rows: List[List[style.Span]] = []
  for index in range(chunks.len()) {
    var row = style.empty_row()
    if index == 0 {
      row = style.append(row, glyph + " ", style.bolded(palette.warning))
    } else {
      row = style.append(row, "  ", style.plain())
    }
    row = style.append(row, chunks[index], palette.notice_text)
    rows += [row]
  }
  rows
}

# A `● <text>` tool outcome row: the marker then the detail in the tool colour.
pure tool_line_row(text: Str, palette: commands.Palette) -> style.Row {
  var row = style.span("●", palette.marker)
  row = style.append(row, " ", style.plain())
  row = style.append(row, text, palette.tool_detail)
  row
}

# The rows of one transcript entry at the terminal width.
pure entry_rows(entry: screen.Entry, width: Int, palette: commands.Palette, workspace: Str, collapse: Bool = false, message_background: Bool = false) -> List[List[style.Span]] {
  match entry {
    screen.Prompt(text) => prompt_rows(text, width, palette, message_background)
    screen.Reply(text) => markdown.rows(text, width, palette)
    screen.Streaming(text) => markdown.rows(text, width, palette)
    screen.Summary(seconds, inputs, outputs, recap) => [summary_row(seconds, inputs, outputs, recap, palette)]
    screen.Notice(text) => gutter_rows(text, width, palette.statusline)
    screen.Failure(text) => gutter_rows(text, width, palette.accent)
    screen.ToolStart(name, summary) => [tool_start_row(name, summary, palette)]
    screen.ToolEnd(name, status, text) => [tool_end_row(name, status, text, palette)]
    screen.ToolGroup(calls) => story.group_rows(calls, width, workspace, palette, collapse)
    screen.SystemLine(label, text) => system_rows(label, text, width, palette)
    screen.RawLine(text) => raw_rows(text)
    screen.InfoLine(text) => [style.span(text, palette.dim)]
    screen.CancelLine(text) => [cancel_row(text, palette)]
    screen.FailedLine(text) => status_line_row("✗", text, width, palette)
    screen.SuccessLine(text) => status_line_row("✓", text, width, palette)
    screen.ToolLine(text) => [tool_line_row(text, palette)]
    screen.CancelledNotice => [cancel_row(CANCELLED_NOTE, palette)]
    screen.Rejected(body) => [rejected_row(body, palette)]
    screen.RejectedHint => [style.span(REJECTED_HINT, palette.accent)]
    screen.Question(title, answer) => question_resolution_rows(title, answer, palette)
  }
}

# The transient row above the composer: a retry wait when one is pending, else the turn's
# activity row (`• Generating (0s) (↑3 ↓4)`), whose marker blinks with the elapsed second.
pure activity_rows(view: screen.Screen, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  if let pending_wait = view.waiting {
    return [style.clipped(style.span("⚠ " + pending_wait, palette.accent), width)]
  }
  guard let activity = view.activity else { return [] }
  let label = if activity.phase == "generating" { "Generating" } else { "Working" }
  let outputs = view.tokens.outputs_settled + view.tokens.estimate
  var row = style.empty_row()
  if activity.blink {
    row = style.append(row, f"• {label}", palette.accent)
    row = style.append(row, f" ({activity.seconds}s)", palette.accent)
  } else {
    row = style.append(row, " ", style.plain())
    row = style.append(row, f" {label}", palette.accent)
    row = style.append(row, f" ({activity.seconds}s)", palette.accent)
  }
  row = style.append(row, f" (↑{token_count(view.tokens.inputs)} ↓{token_count(outputs)})", palette.statusline)
  [style.clipped(row, width)]
}

# Consecutive resolved question rows are one batch block, with no blank row between pairs.
pure question_pair(first: screen.Entry, second: screen.Entry) -> Bool {
  match first {
    screen.Question(_, _) => {}
    else => { return false }
  }
  match second {
    screen.Question(_, _) => { true }
    else => { false }
  }
}

# The view whose transcript omits a pending write/edit call: FX shows no tool row while a file
# change waits for review, only the earlier completed calls.
pure without_pending_file_call(view: screen.Screen) -> screen.Screen {
  if view.entries.is_empty() { return view }
  let last = view.entries[view.entries.len() - 1]
  match last {
    screen.ToolGroup(calls) => {
      if calls.is_empty() { return view }
      let pending = calls[calls.len() - 1]
      if pending.status != "running" or (pending.name != "write_file" and pending.name != "edit_file") { return view }
      let kept = calls[0..calls.len() - 1]
      let before = view.entries[0..view.entries.len() - 1]
      if kept.is_empty() { return {...view, entries: before} }
      return {...view, entries: [@before, screen.ToolGroup(kept)]}
    }
    else => { return view }
  }
}

## The transcript rows from the welcome header down: blocks separated by one blank row,
## with a trailing blank row after a non-prompt block. A resumed session has no header.
export pure transcript(view: screen.Screen, width: Int, palette: commands.Palette, workspace: Str = "", collapse: Bool = false, message_background: Bool = false) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  if view.welcome { rows = welcome_coloured(palette) }
  for index in range(view.entries.len()) {
    if index > 0 and !question_pair(view.entries[index - 1], view.entries[index]) { rows += [style.empty_row()] }
    rows += entry_rows(view.entries[index], width, palette, workspace, collapse, message_background)
  }
  let show_activity = view.permission == null and view.question == null and (view.waiting != null or view.activity != null)
  if show_activity {
    if !rows.is_empty() or !view.entries.is_empty() { rows += [style.empty_row()] }
    rows += activity_rows(view, width, palette)
  }
  let last_is_prompt = !view.entries.is_empty() and view.entries[-1] is screen.Prompt(_)
  let panel_open = view.permission != null or view.question != null
  if !view.entries.is_empty() and (!last_is_prompt or panel_open) {
    rows += [style.empty_row()]
  }
  rows
}

## The colours a Chrome's frame uses: the theme's palette or a theme file's slots.
export pure chrome_palette(chrome: Chrome) -> commands.Palette {
  if let chosen = chrome.theme_palette { return chosen }
  commands.palette(chrome.theme)
}

## One settled turn's model call for the full transcript's call row.
export type CallInfo = {model: Str, seconds: Int, inputs: Int, outputs: Int, known: Bool = true}

## The local clock labels the full transcript prints (`HH:MM:SS` and `Mon D HH:MM:SS`).
export type Stamp = {clock: Str, date: Str}

## The full transcript viewport: `offset` rows from the top, or the tail while `follow` is true.
export type FullView = {offset: Int = 0, follow: Bool = true}

## A composed full-transcript frame and the viewport it was drawn at.
export type FullFrame = {frame: Frame, offset: Int, max_offset: Int}

# FX's comma-grouped token count for the full transcript's call row (`writeCount`).
pure grouped_count(count: Int) -> Str {
  let digits = f"{count}"
  var out = ""
  let total = digits.count_chars()
  for index in range(total) {
    if index > 0 and (total - index) % 3 == 0 { out += "," }
    out += digits[index..index + 1]
  }
  out
}

# FX's call duration (`writeDuration`) at whole-second precision.
pure call_duration(seconds: Int) -> Str {
  return f"{seconds}.0 s" when seconds < 60
  return f"{seconds / 60}m {seconds % 60}s" when seconds < 3600
  f"{seconds / 3600}h {(seconds % 3600) / 60}m"
}

# The full transcript's gray time-led notice rows (`appendNoticeLines`).
pure full_notice_rows(label: Str, text: Str, clock: Str, width: Int, palette: commands.Palette) -> List[style.Row] {
  let prefix = "  " + clock + " · "
  let body = if label.is_empty() { text } else { label + ": " + text }
  let prefix_width = style.cells(prefix)
  let continuation = if width > 4 { width - 4 } else { 1 }
  let first_limit = if width > prefix_width { width - prefix_width } else { 1 }
  let chunks = wrap_words(body, first_limit, continuation)
  if chunks.is_empty() { return [style.span(prefix, palette.dim)] }
  var rows: List[style.Row] = []
  for index in range(chunks.len()) {
    let row = if index == 0 { style.span(prefix + chunks[index], palette.dim) } else { style.span("    " + chunks[index], palette.dim) }
    rows += [row]
  }
  rows
}

# The full transcript's model call row under a reply: `  HH:MM:SS · gpt-5 · 0.0 s · in 3 · out 5`.
pure call_row(info: CallInfo, clock: Str, palette: commands.Palette) -> style.Row {
  style.span(f"  {clock} · {compact_model(info.model)} · {call_duration(info.seconds)} · in {grouped_count(info.inputs)} · out {grouped_count(info.outputs)}", palette.dim)
}

# One transcript entry's rows in FX's full-detail projection (Ctrl+O): the inline rows
# plus the prompt's date line, the reply's model call row and the time-led Turn row.
# Entries the full projection does not expand yet keep their inline rows.
pure full_entry_rows(entry: screen.Entry, width: Int, palette: commands.Palette, chrome: Chrome, stamp: Stamp, call: CallInfo?, filled: Bool) -> List[style.Row] {
  match entry {
    screen.Prompt(text) => {
      var rows = prompt_rows(text, width, palette, filled)
      rows += [style.span("  " + stamp.date, palette.dim)]
      rows
    }
    screen.Reply(text) => {
      var rows = markdown.rows(text, width, palette)
      if let info = call { if info.known { rows += [call_row(info, stamp.clock, palette)] } }
      rows
    }
    screen.Streaming(text) => markdown.rows(text, width, palette)
    screen.Summary(seconds, inputs, outputs, recap) => [style.span(f"  Turn · {stamp.clock} · {recap}{duration_label(seconds)} (↑{token_count(inputs)} ↓{token_count(outputs)})", palette.dim)]
    screen.SystemLine(label, text) => full_notice_rows(label, text, stamp.clock, width, palette)
    screen.Notice(text) => full_notice_rows("", text, stamp.clock, width, palette)
    screen.Failure(text) => full_notice_rows("", text, stamp.clock, width, palette)
    screen.InfoLine(text) => full_notice_rows("", text, stamp.clock, width, palette)
    else => entry_rows(entry, width, palette, chrome.workspace, chrome.collapse_tool_calls, filled)
  }
}

## The full transcript's rows (FX's Ctrl+O projection): blocks separated by one blank
## row, no trailing blank. `calls` holds one entry per settled turn in order.
export pure full_transcript_rows(view: screen.Screen, width: Int, palette: commands.Palette, chrome: Chrome, stamp: Stamp, calls: List[CallInfo]) -> List[style.Row] {
  var blocks: List[List[style.Row]] = []
  if view.welcome {
    let header = welcome_coloured(palette)
    if !header.is_empty() { blocks += [[header[0]]] }
  }
  var call_index = 0
  let total = view.entries.len()
  for index in range(total) {
    let entry = view.entries[index]
    var call: CallInfo? = null
    var is_reply = false
    match entry {
      screen.Reply(_) => { is_reply = true }
      screen.Streaming(_) => { is_reply = true }
      else => {}
    }
    if is_reply and index + 1 < total {
      var ends_turn = false
      match view.entries[index + 1] {
        screen.Summary(_, _, _, _) => { ends_turn = true }
        else => {}
      }
      if ends_turn {
        if call_index < calls.len() { call = calls[call_index] }
        call_index += 1
      }
    }
    blocks += [full_entry_rows(entry, width, palette, chrome, stamp, call, chrome.message_background)]
  }
  var rows: List[style.Row] = []
  for index in range(blocks.len()) {
    if index > 0 { rows += [style.empty_row()] }
    rows += blocks[index]
  }
  rows
}

# The full transcript's one-row footer: `  esc close · pgup/pgdn scroll`, with a status
# note right-aligned when four cells or more separate it from the keys.
pure full_hint_row(width: Int, note: Str, palette: commands.Palette) -> style.Row {
  var row = style.append(style.span("  ", style.plain()), "esc close · pgup/pgdn scroll", palette.dim)
  if !note.is_empty() {
    let used = style.row_width(row)
    let right_width = style.cells(note)
    if used + 4 + right_width <= width {
      row = style.append(row, " ".repeat(width - right_width - used) ?? "", style.plain())
      row = style.append(row, note, palette.dim)
    }
  }
  row
}

## Compose the full transcript screen: `height - 2` content rows from the offset, a blank
## gap row and the key footer. The cursor is hidden at the last row, as FX's pager has it.
export pure compose_full_transcript(rows: List[style.Row], width: Int, height: Int, palette: commands.Palette, note: Str, view_state: FullView) -> FullFrame {
  let page_rows = if height > 2 { height - 2 } else { 0 }
  let max_offset = if rows.len() > page_rows { rows.len() - page_rows } else { 0 }
  var offset = view_state.offset
  if view_state.follow or offset > max_offset { offset = max_offset }
  if offset < 0 { offset = 0 }
  var out: List[style.Row] = []
  for index in range(page_rows) {
    let at = offset + index
    out += [if at < rows.len() { rows[at] } else { style.empty_row() }]
  }
  if height >= 2 {
    out += [style.empty_row()]
    out += [full_hint_row(width, note, palette)]
  }
  var clipped: List[style.Row] = []
  for row in out { clipped += [style.clipped(row, width)] }
  let cursor_row = if height > 0 { height - 1 } else { 0 }
  FullFrame(frame: Frame(rows: clipped, cursor_row:, cursor_col: 0, cursor_visible: false, scroll_top: 0), offset:, max_offset:)
}

## The composer rows: each visual row has the ┃ rail in the theme's hint colour and the draft text after it.
export pure composer_rows(draft: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let limit = input_width(width)
  var rows: List[List[style.Span]] = []
  for segment in input.segments(draft, limit) {
    var row = style.span("┃", palette.hint)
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

# The last `width` cells of plain text, or the text itself when it fits.
pure suffix_cells(text: Str, width: Int) -> Str {
  if width <= 0 { return "" }
  return text when style.cells(text) <= width
  let total = text.count_chars()
  var used = 0
  var start = total
  while start > 0 {
    let w = style.cells(text[start - 1..start])
    break when used + w > width
    used += w
    start -= 1
  }
  text[start..total]
}

# FX's `composeWorkspaceIdentity`: the workspace path tail and Git branch fitted into
# `budget` cells, clipped with a leading `…` on the path and a trailing one on the branch.
pure workspace_identity(label: Str, branch: Str, budget: Int) -> Str {
  return "" when label.is_empty() or budget <= 0
  if !branch.is_empty() and budget >= 7 {
    let branch_width = style.cells(branch)
    let max_branch = budget - 4
    let half = budget / 2
    var branch_budget = if half > 4 { half } else { 4 }
    if branch_budget > max_branch { branch_budget = max_branch }
    if branch_budget > branch_width { branch_budget = branch_width }
    var path_budget = budget - 3 - branch_budget
    if path_budget < 0 { path_budget = 0 }
    var path_text = ""
    if style.cells(label) <= path_budget {
      path_text = label
    } else if path_budget == 1 {
      path_text = "…"
    } else if path_budget > 1 {
      path_text = "…" + suffix_cells(label, path_budget - 1)
    }
    var branch_text = ""
    if style.cells(branch) <= branch_budget {
      branch_text = branch
    } else if branch_budget == 1 {
      branch_text = "…"
    } else if branch_budget > 1 {
      branch_text = tui.cell_clip(branch, branch_budget - 1) + "…"
    }
    if !path_text.is_empty() and !branch_text.is_empty() {
      let composed = f"{path_text} ({branch_text})"
      return composed when style.cells(composed) <= budget
    }
  }
  return label when style.cells(label) <= budget
  return "…" when budget == 1
  "…" + suffix_cells(label, budget - 1)
}

# Append one status segment, with FX's `appendStatusSegment`: separated by ` · ` only when
# the row already holds something (a dropped mode label leaves the model at column 0).
pure segment(row: style.Row, text: Str, st: style.Style) -> style.Row {
  return style.append(row, text, st) when row.is_empty()
  style.append(row, " · " + text, st)
}

# The Fast/Ultrafast mark style: FX's yellow truecolor when the terminal takes truecolor,
# the 256-colour fallback otherwise (`render.zig` `ultrafastMarkerStyle`).
pure ultrafast_style(chrome: Chrome) -> style.Style {
  return style.colour_hex("#ffcc00") when chrome.truecolor
  style.colour(220)
}

# The statusline text composed within limit: mode label, model, effort, speed mark, session
# title, context, cache hit, auto-compaction, session usage and workspace identity, in FX's
# order (`render.zig` `buildHintLine` / `appendSessionStatusSegments`).
pure status_left(view: screen.Screen, chrome: Chrome, limit: Int, palette: commands.Palette) -> style.Row {
  let dim = palette.statusline
  let label = pmode.mode_label(chrome.mode)
  let model_label = compact_model(chrome.model)
  var row = style.empty_row()
  if style.cells(label) + 3 + style.cells(model_label) <= limit {
    row = if chrome.mode is pmode.Ask { style.span(label, dim) } else { style.span(label, palette.accent) }
  }
  row = segment(row, model_label, dim)
  if let effort = chrome.effort {
    row = segment(row, effort, dim)
  }
  if chrome.ultrafast_indicator {
    # FX writes the separator in the statusline style and colours only the mark.
    if !row.is_empty() { row = style.append(row, " · ", dim) }
    row = style.append(row, "⚡︎", ultrafast_style(chrome))
  } else if chrome.fast_indicator {
    row = segment(row, "⚡︎", dim)
  }
  if chrome.statusline_session and !chrome.session_title.is_empty() {
    row = style.append(row, " · " + tui.cell_clip(chrome.session_title, SESSION_TITLE_CELLS), dim)
  }
  let usage = view.usage
  if chrome.statusline_context {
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
  }
  let reported = usage.known or usage.inputs > 0
  if reported {
    row = metric(row, "CH?", dim, limit)
  }
  if chrome.statusline_context {
    row = metric(row, f"auto{AUTO_COMPACT_PERCENT}%", dim, limit)
  }
  if reported {
    row = metric(row, usage_count("in", usage.inputs), dim, limit)
    row = metric(row, usage_count("↓", usage.outputs), dim, limit)
    row = metric(row, "cost?", dim, limit)
  }
  if chrome.statusline_workspace and !chrome.workspace.is_empty() {
    let used = style.row_width(row)
    if used + 3 < limit {
      let identity = workspace_identity(chrome.workspace, chrome.git_branch, limit - used - 3)
      if !identity.is_empty() { row = style.append(row, " · " + identity, dim) }
    }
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
## statusline with the armed interrupt hint, the full-access danger note or a status note.
export pure statusline(view: screen.Screen, chrome: Chrome, width: Int, exit_hint: Bool, palette: commands.Palette) -> style.Row {
  if let request = view.permission {
    let prompt = if request.path.is_empty() { f"allow {request.key}? [y/n]" } else { f"allow {request.key} {request.path}? [y/n]" }
    return style.clipped(style.span(prompt, palette.accent), width)
  }
  if exit_hint {
    return style.clipped(style.span("press ctrl+c again to exit", palette.statusline), width)
  }
  let dim = palette.statusline
  var right_text = ""
  var right_style = dim
  var keep = false
  if view.interrupt_armed {
    right_text = fitted_note(INTERRUPT_NOTE, width)
  } else if chrome.mode is pmode.FullAccess and width >= style.cells(FULL_ACCESS_NOTE) {
    right_text = FULL_ACCESS_NOTE
    right_style = palette.accent
    keep = true
  } else if !view.note.is_empty() {
    right_text = fitted_note(view.note, width)
  }
  let right_width = style.cells(right_text)
  var show = right_width > 0 and (if keep { width >= right_width } else { width > right_width })
  var limit = if show and width > right_width { width - right_width - 1 } else { width }
  var left = status_left(view, chrome, limit, palette)
  if show and !keep and limit < 8 and style.row_width(left) > limit {
    # a status note gives way rather than cutting the model line below eight columns
    show = false
    limit = width
    left = status_left(view, chrome, width, palette)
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

# A full-width divider row in the theme's divider colour.
pure divider_row(width: Int, palette: commands.Palette) -> style.Row {
  style.span("─".repeat(width) ?? "", palette.divider)
}

# The statusline for a plain footer or the hint row under an overlay.
pure hint_row(panel: overlay.Panel?, view: screen.Screen, chrome: Chrome, width: Int, exit_hint: Bool, palette: commands.Palette) -> style.Row {
  if let shown = panel {
    if shown.composer and shown.hint.is_empty() {
      return statusline(view, chrome, width, exit_hint, palette)
    }
    var row = style.clipped(style.span(overlay.ellipsize(shown.hint, width), palette.dim), width)
    var right_text = ""
    var right_style = palette.dim
    if chrome.mode is pmode.FullAccess and width >= style.cells(FULL_ACCESS_NOTE) {
      right_text = FULL_ACCESS_NOTE
      right_style = palette.accent
    } else if !view.note.is_empty() {
      right_text = view.note
    }
    let right_width = style.cells(right_text)
    let used = style.row_width(row)
    if right_width > 0 and used + 1 + right_width <= width {
      row = style.extend(row, style.spaces(width - right_width - used))
      row = style.append(row, right_text, right_style)
    }
    return row
  }
  statusline(view, chrome, width, exit_hint, palette)
}

# The footer band: composer, blank divider and statusline, or composer and the
# open overlay between its two dividers and its hint row.
pure footer_rows(panel: overlay.Panel?, view: screen.Screen, draft: Str, width: Int, chrome: Chrome, exit_hint: Bool, palette: commands.Palette) -> List[List[style.Span]] {
  if let shown = panel {
    var rows: List[List[style.Span]] = []
    if shown.composer { rows += composer_rows(draft, width, palette) }
    rows += [divider_row(width, palette)]
    for row in shown.rows { rows += [row] }
    rows += [divider_row(width, palette)]
    rows += [hint_row(panel, view, chrome, width, exit_hint, palette)]
    return rows
  }
  let composer = composer_rows(draft, width, palette)
  [@composer, style.empty_row(), statusline(view, chrome, width, exit_hint, palette)]
}

# The rows without trailing blank rows (the file review adds its own separator rows).
pure drop_trailing_blanks(rows: List[List[style.Span]]) -> List[List[style.Span]] {
  var out = rows
  loop {
    break when out.is_empty()
    break when !out[out.len() - 1].is_empty()
    out = out[0..out.len() - 1]
  }
  out
}

## Compose one frame: transcript at the top, then the footer — the approval or question panel
## while a turn waits on the person, else the open overlay, else the composer and statusline.
## When the screen overflows the footer stays and the transcript scrolls above it. The
## transcript scroll offset `scroll_top` (rows left out above the visible window) follows
## FX's scrollback: a frame that overflows raises it to show the tail, and a later frame
## with room again keeps it, so rows that scrolled off the top are not restored.
export pure compose(view: screen.Screen, draft: Str, cursor: Int, width: Int, height: Int, chrome: Chrome, exit_hint: Bool, activation: overlay.Activation? = null, scroll_top: Int = 0, rows_before: Int = 0) -> Frame {
  let palette = chrome_palette(chrome)
  var panel: overlay.Panel? = null
  if let active = activation {
    panel = overlay.render(active.state, active.ctx, palette, width, height)
  }
  let rows = transcript(view, width, palette, chrome.workspace, chrome.collapse_tool_calls, chrome.message_background)
  var footer: List[List[style.Span]] = []
  var panel_open = false
  if let permission = view.permission {
    if !permission.action.is_empty() {
      # A write/edit approval is FX's full-screen file review: transcript, diff preview and
      # chrome as one document on the whole terminal, cursor hidden on the last row.
      let filtered = without_pending_file_call(view)
      let top = drop_trailing_blanks(transcript(filtered, width, palette, chrome.workspace, chrome.collapse_tool_calls))
      let document = panels.file_review_rows(permission, top, width, height, palette, view.review_scroll)
      return Frame(rows: document, cursor_row: if height > 0 { height - 1 } else { 0 }, cursor_col: 0, cursor_visible: false)
    }
    footer = panels.approval_rows(permission, width, palette)
    panel_open = true
  } else if let question = view.question {
    footer = panels.question_rows(question, width, palette)
    panel_open = true
  } else {
    footer = footer_rows(panel, view, draft, width, chrome, exit_hint, palette)
  }
  let footer_count = footer.len()
  var room = height - footer_count
  if room < 0 { room = 0 }
  let total_rows = rows.len()
  let tail_top = if total_rows > room { total_rows - room } else { 0 }
  # The displayed top follows the tail whenever the room shrinks (an overlay or a taller
  # composer), but the persistent scrollback offset only grows when the transcript itself
  # gained rows, as FX's scrollback handoff does: closing an overlay that revealed no new
  # output returns to the offset it had (T14), while a notice added during the overlay
  # pushes its top row out for good (G11).
  var top = scroll_top
  if top < 0 { top = 0 }
  if tail_top > top { top = tail_top }
  if top > total_rows {
    top = if total_rows > room { total_rows - room } else { 0 }
  }
  var next_scroll = scroll_top
  if next_scroll < 0 { next_scroll = 0 }
  if total_rows > rows_before and tail_top > next_scroll { next_scroll = tail_top }
  if next_scroll > total_rows {
    next_scroll = if total_rows > room { total_rows - room } else { 0 }
  }
  let shown = if top < total_rows { rows[top..total_rows] } else { [] }
  let footer_top = shown.len()
  let out: List[List[style.Span]] = [@shown, @footer]
  var visible = out
  if height > 0 and out.len() > height {
    visible = out[out.len() - height..out.len()]
  }
  var clipped_rows: List[List[style.Span]] = []
  for row in visible {
    clipped_rows += [style.clipped(row, width)]
  }
  if panel_open {
    return Frame(rows: clipped_rows, cursor_row: footer_top + footer_count - 1, cursor_col: 0, cursor_visible: false, scroll_top: next_scroll, transcript_rows: total_rows)
  }
  let position = input.cursor_at(draft, cursor, input_width(width))
  var cursor_row = footer_top + position.row
  var cursor_col = 2 + position.col
  var cursor_visible = true
  if let shown = panel {
    if !shown.composer {
      cursor_visible = false
      cursor_col = 0
      cursor_row = footer_top + footer_count - 1
      if cursor_row > height - 1 { cursor_row = if height > 0 { height - 1 } else { 0 } }
    }
  }
  Frame(rows: clipped_rows, cursor_row:, cursor_col:, cursor_visible:, scroll_top: next_scroll, transcript_rows: total_rows)
}
