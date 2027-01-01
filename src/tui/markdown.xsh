##! Markdown rendering for assistant replies: FX's transcript block layout and inline styles (gutter, block gaps, headings, lists, quotes, links, code panels; `markdown_document.zig`, `assistant_wrap.zig`).

use tui.commands
use tui.style

# FX's link slot has no palette entry; the fx theme colours links fg=75.
const FG_LINK = 75
const GUTTER = 2

const ZIG_KEYWORDS = "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while void bool usize isize u8 u16 u32 u64 i8 i16 i32 i64 f32 f64 f128 type anyerror noreturn undefined null true false"

pure faint_rule() -> style.Style {
  style.fainted(style.plain())
}

# Inline code keeps the enclosing attributes and takes the hint slot's colour.
pure code_style(base: style.Style, palette: commands.Palette) -> style.Style {
  {...base, fg: palette.hint.fg, fg_hex: palette.hint.fg_hex}
}

pure is_space(ch: Str) -> Bool {
  ch == " " or ch == "\t"
}

pure is_digit(ch: Str) -> Bool {
  ch >= "0" and ch <= "9"
}

pure is_alpha(ch: Str) -> Bool {
  (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or ch == "_"
}

pure word_in(word: Str, words: Str) -> Bool {
  for item in words.split(" ") {
    return true when item == word
  }
  false
}

# The index of `needle` in `text` at or after `from`, or -1.
pure find_from(text: Str, from: Int, needle: Str) -> Int {
  let total = text.count_chars()
  let width = needle.count_chars()
  if width == 0 { return -1 }
  var index = from
  while index + width <= total {
    if text[index..index + width] == needle { return index }
    index += 1
  }
  -1
}

## Inline Markdown spans over `base`: **bold**, *italic*, `code` and [label](url).
export pure inline(text: Str, base: style.Style, palette: commands.Palette) -> style.Row {
  var row = style.empty_row()
  var literal = ""
  let total = text.count_chars()
  var index = 0
  while index < total {
    let ch = text[index..index + 1]
    if ch == "*" and index + 1 < total and text[index + 1..index + 2] == "*" {
      let close = find_from(text, index + 2, "**")
      if close > index + 1 {
        row = style.append(row, literal, base)
        literal = ""
        row = style.extend(row, inline(text[index + 2..close], style.bolded(base), palette))
        index = close + 2
        continue
      }
    }
    if ch == "*" and (index == 0 or text[index - 1..index] != "*") {
      let close = find_from(text, index + 1, "*")
      if close > index + 1 and (close + 1 >= total or text[close + 1..close + 2] != "*") {
        row = style.append(row, literal, base)
        literal = ""
        row = style.extend(row, inline(text[index + 1..close], style.italicised(base), palette))
        index = close + 1
        continue
      }
    }
    if ch == "`" {
      let close = find_from(text, index + 1, "`")
      if close > index + 1 {
        row = style.append(row, literal, base)
        literal = ""
        row = style.append(row, text[index + 1..close], code_style(base, palette))
        index = close + 1
        continue
      }
    }
    if ch == "[" {
      let bracket = find_from(text, index + 1, "](")
      if bracket > index {
        let paren = find_from(text, bracket + 2, ")")
        if paren > bracket + 1 {
          let label = text[index + 1..bracket]
          let url = text[bracket + 2..paren]
          row = style.append(row, literal, base)
          literal = ""
          let link_style = style.linked(style.underlined(style.with_fg(base, FG_LINK)), url)
          row = style.extend(row, inline(label, link_style, palette))
          index = paren + 1
          continue
        }
      }
    }
    literal += ch
    index += 1
  }
  style.append(row, literal, base)
}

# Break a single word wider than one row into row-sized pieces.
pure break_word(word: style.Row, width: Int) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  var row: style.Row = []
  var used = 0
  for item in word {
    let total = item.text.count_chars()
    for index in range(total) {
      let ch = item.text[index..index + 1]
      let cells = style.cells(ch)
      if used + cells > width and !row.is_empty() {
        rows += [row]
        row = []
        used = 0
      }
      row = style.append(row, ch, item.style)
      used += cells
    }
  }
  rows += [row] when !row.is_empty()
  rows
}

## Word-wrap styled spans where the first row fits `first_limit` cells and later rows fit
## `rest_limit` cells; spaces at a break are dropped and a word wider than a row breaks at the
## cell limit. Always returns at least one row.
export pure flow(spans: style.Row, first_limit: Int, rest_limit: Int) -> List[List[style.Span]] {
  var words: List[List[style.Span]] = []
  var gaps: List[style.Style] = []
  var current: style.Row = []
  for item in spans {
    let pieces = item.text.split(" ")
    for index in range(pieces.len()) {
      if index > 0 and !current.is_empty() {
        words += [current]
        gaps += [item.style]
        current = []
      }
      current = style.append(current, pieces[index], item.style)
    }
  }
  if !current.is_empty() {
    words += [current]
    gaps += [style.plain()]
  }
  return [style.empty_row()] when words.is_empty()

  var rows: List[List[style.Span]] = []
  var row: style.Row = []
  var used = 0
  for index in range(words.len()) {
    let limit = if rows.is_empty() { first_limit } else { rest_limit }
    let word = words[index]
    let word_width = style.row_width(word)
    if used > 0 and used + 1 + word_width <= limit {
      row = style.append(row, " ", gaps[index - 1])
      row = style.extend(row, word)
      used += 1 + word_width
      continue
    }
    if used > 0 {
      rows += [row]
      row = []
      used = 0
    }
    let rest = if rest_limit < 1 { 1 } else { rest_limit }
    if word_width <= rest {
      row = word
      used = word_width
      continue
    }
    let pieces = break_word(word, rest)
    for piece_index in range(pieces.len()) {
      if piece_index + 1 == pieces.len() {
        row = pieces[piece_index]
        used = style.row_width(row)
      } else {
        rows += [pieces[piece_index]]
      }
    }
  }
  rows += [row] when !row.is_empty()
  rows
}

# A row with `prefix` (plain) followed by `content`.
pure with_prefix(prefix: Str, content: style.Row) -> style.Row {
  var row = style.span(prefix, style.plain())
  style.extend(row, content)
}

# One paragraph: wrapped inline spans behind the gutter.
pure paragraph_rows(text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let limit = if width - GUTTER > 1 { width - GUTTER } else { 1 }
  var out: List[List[style.Span]] = []
  for wrapped in flow(inline(text, style.plain(), palette), limit, limit) {
    out += [with_prefix(" ".repeat(GUTTER) ?? "", wrapped)]
  }
  out
}

# A heading: bold and underlined behind the gutter.
pure heading_rows(level: Int, text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let limit = if width - GUTTER > 1 { width - GUTTER } else { 1 }
  var base = style.bolded(style.plain())
  if level <= 2 { base = style.underlined(base) }
  var out: List[List[style.Span]] = []
  for wrapped in flow(inline(text, base, palette), limit, limit) {
    out += [with_prefix(" ".repeat(GUTTER) ?? "", wrapped)]
  }
  out
}

# A bullet item: `• ` faint after the gutter; continuations indent under the text.
pure bullet_rows(text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let first = if width - GUTTER > 2 { width - GUTTER } else { 3 }
  let rest = if width - GUTTER - 2 > 1 { width - GUTTER - 2 } else { 1 }
  var content = style.span("• ", faint_rule())
  content = style.extend(content, inline(text, style.plain(), palette))
  var out: List[List[style.Span]] = []
  var index = 0
  for wrapped in flow(content, first, rest) {
    let indent = if index == 0 { " ".repeat(GUTTER) ?? "" } else { " ".repeat(GUTTER + 2) ?? "" }
    out += [with_prefix(indent, wrapped)]
    index += 1
  }
  out
}

# An ordered item: four-space indent, the faint `N.` marker, then the text.
pure ordered_rows(marker: Str, text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let prefix_width = GUTTER + 2 + style.cells(marker) + 1
  let first = if width - GUTTER - 2 > 3 { width - GUTTER - 2 } else { 4 }
  let rest = if width - prefix_width > 1 { width - prefix_width } else { 1 }
  var content = style.span(marker, faint_rule())
  content = style.append(content, " ", style.plain())
  content = style.extend(content, inline(text, style.plain(), palette))
  var out: List[List[style.Span]] = []
  var index = 0
  for wrapped in flow(content, first, rest) {
    let indent = if index == 0 { " ".repeat(GUTTER + 2) ?? "" } else { " ".repeat(prefix_width) ?? "" }
    out += [with_prefix(indent, wrapped)]
    index += 1
  }
  out
}

# A blockquote block: every row carries the faint `│ ` rail after the gutter.
pure quote_rows(lines: List[Str], width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let limit = if width - GUTTER - 2 > 1 { width - GUTTER - 2 } else { 1 }
  var out: List[List[style.Span]] = []
  for line in lines {
    for wrapped in flow(inline(line, style.plain(), palette), limit, limit) {
      var row = style.span("  ", style.plain())
      row = style.append(row, "│ ", faint_rule())
      out += [style.extend(row, wrapped)]
    }
  }
  out
}

## One code line with the theme's syntax colours for known languages.
export pure highlight_line(line: Str, language: Str, palette: commands.Palette) -> style.Row {
  if language != "zig" { return style.span(line, style.plain()) }
  var row = style.empty_row()
  let total = line.count_chars()
  var index = 0
  while index < total {
    let ch = line[index..index + 1]
    if ch == "/" and index + 1 < total and line[index + 1..index + 2] == "/" {
      row = style.append(row, line[index..total], palette.statusline)
      break
    }
    if ch == "\"" {
      var end = index + 1
      while end < total {
        let piece = line[end..end + 1]
        end += 1
        break when piece == "\""
      }
      row = style.append(row, line[index..end], palette.notice_text)
      index = end
      continue
    }
    if is_alpha(ch) {
      var end = index + 1
      while end < total and (is_alpha(line[end..end + 1]) or is_digit(line[end..end + 1])) {
        end += 1
      }
      let word = line[index..end]
      if word_in(word, ZIG_KEYWORDS) {
        row = style.append(row, word, palette.accent)
      } else {
        row = style.append(row, word, style.plain())
      }
      index = end
      continue
    }
    if is_digit(ch) {
      var end = index + 1
      while end < total and (is_digit(line[end..end + 1]) or line[end..end + 1] == ".") {
        end += 1
      }
      row = style.append(row, line[index..end], palette.notice_text)
      index = end
      continue
    }
    row = style.append(row, ch, style.plain())
    index += 1
  }
  row
}

# A fenced code block: dim panel sized to the widest line and language label.
pure code_rows(language: Str, code: List[Str], width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let room = if width - GUTTER > 6 { width - GUTTER } else { 6 }
  var max_width = 0
  for line in code {
    let cells = style.cells(line)
    if cells > max_width { max_width = cells }
  }
  let label = if language.is_empty() { "" } else { language }
  let label_width = style.cells(label)
  var panel = if max_width > label_width + 4 { max_width } else { label_width + 4 }
  if panel < 6 { panel = 6 }
  if panel > room { panel = room }
  let rule = faint_rule()
  var out: List[List[style.Span]] = []
  let gutter = style.span("  ", style.plain())
  if label.is_empty() {
    out += [style.append(gutter, "─".repeat(panel) ?? "", rule)]
  } else {
    let trimmed = if label_width > panel - 4 { tui_clip(label, panel - 4) } else { label }
    let shown = if trimmed.is_empty() { "?" } else { trimmed }
    let edge = panel - 3 - style.cells(shown)
    let count = if edge > 0 { edge } else { 0 }
    out += [style.append(gutter, "─ " + shown + " " + ("─".repeat(count) ?? ""), rule)]
  }
  for line in code {
    let clipped = style.clipped(highlight_line(line, language, palette), panel)
    out += [with_prefix("  ", clipped)]
  }
  out += [style.append(gutter, "─".repeat(panel) ?? "", rule)]
  out
}

# Cell-clip a plain string (local helper so the module does not import the terminal crate).
pure tui_clip(text: Str, width: Int) -> Str {
  var out = ""
  var used = 0
  for index in range(text.count_chars()) {
    let ch = text[index..index + 1]
    let cells = style.cells(ch)
    break when used + cells > width
    out += ch
    used += cells
  }
  out
}

pure is_fence(line: Str) -> Bool {
  let trimmed = line.trim()
  trimmed.starts_with("```") or trimmed.starts_with("~~~")
}

pure fence_language(line: Str) -> Str {
  let trimmed = line.trim()
  let mark = if trimmed.starts_with("```") { "```" } else { "~~~" }
  let rest = trimmed[3..trimmed.count_chars()].trim()
  var out = ""
  for index in range(rest.count_chars()) {
    let ch = rest[index..index + 1]
    break when ch == " " or ch == "\t"
    out += ch
  }
  out
}

pure heading_level(line: Str) -> Int {
  var count = 0
  for index in range(line.count_chars()) {
    break when line[index..index + 1] != "#"
    count += 1
  }
  return 0 when count == 0 or count > 6
  return 0 when count >= line.count_chars()
  return 0 unless line[count..count + 1] == " "
  count
}

pure bullet_item(line: Str) -> Str? {
  let trimmed = line.trim()
  for mark in ["- ", "* ", "+ "] {
    if trimmed.starts_with(mark) {
      return trimmed[2..trimmed.count_chars()]
    }
  }
  null
}

type Ordered = {marker: Str, text: Str}

pure ordered_item(line: Str) -> Ordered? {
  let trimmed = line.trim()
  var digits = 0
  while digits < trimmed.count_chars() and is_digit(trimmed[digits..digits + 1]) {
    digits += 1
  }
  if digits == 0 or digits + 2 > trimmed.count_chars() { return null }
  if trimmed[digits..digits + 1] != "." or trimmed[digits + 1..digits + 2] != " " { return null }
  Ordered(marker: trimmed[0..digits + 1], text: trimmed[digits + 2..trimmed.count_chars()])
}

pure quote_item(line: Str) -> Str? {
  let trimmed = line.trim()
  if trimmed == ">" { return "" }
  if trimmed.starts_with("> ") { return trimmed[2..trimmed.count_chars()] }
  null
}

pure is_rule(line: Str) -> Bool {
  let trimmed = line.trim()
  for mark in ["---", "***", "___"] {
    if trimmed == mark { return true }
  }
  false
}

pure starts_block(line: Str) -> Bool {
  if line.trim().is_empty() { return true }
  if is_fence(line) or is_rule(line) { return true }
  if heading_level(line) > 0 { return true }
  if bullet_item(line) != null or ordered_item(line) != null or quote_item(line) != null { return true }
  false
}

## Render one Markdown document as transcript rows (each with the two-cell gutter), blocks
## separated by one blank row.
export pure rows(text: Str, width: Int, palette: commands.Palette) -> List[List[style.Span]] {
  let lines = text.split("\n")
  var blocks: List[List[List[style.Span]]] = []
  var index = 0
  while index < lines.len() {
    let line = lines[index]
    if line.trim().is_empty() {
      index += 1
      continue
    }
    if is_fence(line) {
      let language = fence_language(line)
      var code: List[Str] = []
      index += 1
      while index < lines.len() and !is_fence(lines[index]) {
        code += [lines[index]]
        index += 1
      }
      index += 1
      blocks += [code_rows(language, code, width, palette)]
      continue
    }
    let level = heading_level(line)
    if level > 0 {
      blocks += [heading_rows(level, line[level + 1..line.count_chars()].trim(), width, palette)]
      index += 1
      continue
    }
    if is_rule(line) {
      let room = if width - GUTTER > 1 { width - GUTTER } else { 1 }
      blocks += [[style.span("  " + ("─".repeat(room) ?? ""), faint_rule())]]
      index += 1
      continue
    }
    if let item = bullet_item(line) {
      # Consecutive items form one list block: no blank rows between items.
      var listed: List[List[style.Span]] = bullet_rows(item, width, palette)
      index += 1
      while index < lines.len() {
        if let next = bullet_item(lines[index]) {
          listed += bullet_rows(next, width, palette)
          index += 1
          continue
        }
        break
      }
      blocks += [listed]
      continue
    }
    if let item = ordered_item(line) {
      var listed: List[List[style.Span]] = ordered_rows(item.marker, item.text, width, palette)
      index += 1
      while index < lines.len() {
        if let next = ordered_item(lines[index]) {
          listed += ordered_rows(next.marker, next.text, width, palette)
          index += 1
          continue
        }
        break
      }
      blocks += [listed]
      continue
    }
    if quote_item(line) != null {
      var quoted: List[Str] = []
      while index < lines.len() {
        if let inner = quote_item(lines[index]) { quoted += [inner] } else { break }
        index += 1
      }
      blocks += [quote_rows(quoted, width, palette)]
      continue
    }
    var paragraph = line.trim()
    index += 1
    while index < lines.len() and !starts_block(lines[index]) {
      paragraph += " " + lines[index].trim()
      index += 1
    }
    blocks += [paragraph_rows(paragraph, width, palette)]
  }
  var out: List[List[style.Span]] = []
  for block_index in range(blocks.len()) {
    if block_index > 0 { out += [style.empty_row()] }
    out += blocks[block_index]
  }
  out
}
