##! Styled terminal rows for the TUI: cell widths, word wrapping, clipping and SGR encoding.

use tui

## Terminal attributes of one styled span; null colours keep the terminal's own.
## A truecolor slot carries its `#rrggbb` text in `fg_hex`/`bg_hex` (themes);
## `link` wraps the span in an OSC 8 hyperlink to its URL.
export type Style = {fg: Int?, bg: Int?, bold: Bool, faint: Bool, italic: Bool, underline: Bool, reverse: Bool, fg_hex: Str? = null, bg_hex: Str? = null, link: Str? = null}

## A run of text sharing one style.
export type Span = {text: Str, style: Style}

## One terminal row: spans laid out left to right.
export type Row = List[Span]

## No colour and no attributes.
export pure plain() -> Style {
  Style(fg: null, bg: null, bold: false, faint: false, italic: false, underline: false, reverse: false)
}

## A foreground colour without attributes.
export pure colour(fg: Int) -> Style {
  Style(fg: fg, bg: null, bold: false, faint: false, italic: false, underline: false, reverse: false)
}

## Bold over the terminal's own foreground.
export pure strong() -> Style {
  Style(fg: null, bg: null, bold: true, faint: false, italic: false, underline: false, reverse: false)
}

## A truecolor foreground from a `#rrggbb` colour.
export pure colour_hex(fg: Str) -> Style {
  Style(fg: null, bg: null, bold: false, faint: false, italic: false, underline: false, reverse: false, fg_hex: fg)
}

## The same style with a foreground colour.
export pure with_fg(style: Style, fg: Int) -> Style {
  {...style, fg: fg}
}

## The same style made bold.
export pure bolded(style: Style) -> Style {
  {...style, bold: true}
}

## The same style made faint.
export pure fainted(style: Style) -> Style {
  {...style, faint: true}
}

## The same style made italic.
export pure italicised(style: Style) -> Style {
  {...style, italic: true}
}

## The same style underlined.
export pure underlined(style: Style) -> Style {
  {...style, underline: true}
}

## The same style carrying an OSC 8 hyperlink to url.
export pure linked(style: Style, url: Str) -> Style {
  {...style, link: url}
}

pure attribute_codes(style: Style) -> List[Str] {
  var codes: List[Str] = []
  if style.bold { codes += ["1"] }
  if style.faint { codes += ["2"] }
  if style.italic { codes += ["3"] }
  if style.underline { codes += ["4"] }
  if style.reverse { codes += ["7"] }
  codes
}

## An empty row.
export pure empty_row() -> Row {
  []
}

## A row with one span when the text is nonempty.
export pure span(text: Str, style: Style) -> Row {
  return [] when text.is_empty()
  [Span(text:, style:)]
}

## The terminal cell width of one line of text; control characters and newlines are not layout.
## A variation-selector-15 pair keeps FX's width for a wide base: FX's `display_width`
## counts `⚡︎` (U+26A1 U+FE0E, the Fast and Ultrafast statusline mark) as two cells, as the
## terminal engine does, where unicode-width narrows it to one.
export pure cells(text: Str) -> Int {
  tui.cell_width(text) + count_wide_vs15(text)
}

pure count_wide_vs15(text: Str) -> Int {
  let needle = "⚡︎"
  return 0 when !(needle in text)
  var count = 0
  var at = 0
  let total = text.count_chars()
  let size = needle.count_chars()
  while at + size <= total {
    if text[at..at + size] == needle {
      count += 1
      at += size
      continue
    }
    at += 1
  }
  count
}

## Append text with a style, merging with the previous span when the style matches.
export pure append(row: Row, text: Str, style: Style) -> Row {
  return row when text.is_empty()
  let count = row.len()
  if count > 0 {
    let last = row[count - 1]
    if last.style == style {
      return [@row[0..count - 1], Span(text: last.text + text, style:)]
    }
  }
  [@row, Span(text:, style:)]
}

## Append every span of another row.
export pure extend(row: Row, other: Row) -> Row {
  var out = row
  for item in other {
    out = append(out, item.text, item.style)
  }
  out
}

## The cell width of a row.
export pure row_width(row: Row) -> Int {
  var total = 0
  for item in row {
    total += cells(item.text)
  }
  total
}

## The row's text without styles.
export pure row_text(row: Row) -> Str {
  var out = ""
  for item in row {
    out += item.text
  }
  out
}

## A row of spaces.
export pure spaces(count: Int) -> Row {
  return [] when count <= 0
  [Span(text: " ".repeat(count) ?? "", style: plain())]
}

## The leading part of a row that fits in max_width cells.
export pure clipped(row: Row, max_width: Int) -> Row {
  return [] when max_width <= 0
  var out: Row = []
  var used = 0
  for item in row {
    break when used >= max_width
    let w = cells(item.text)
    if used + w <= max_width {
      out = append(out, item.text, item.style)
      used += w
      continue
    }
    let part = tui.cell_clip(item.text, max_width - used)
    out = append(out, part, item.style)
    used = max_width
  }
  out
}

# Break a single word wider than one row into row-sized pieces.
pure break_long(word: Row, width: Int) -> List[List[Span]] {
  var rows: List[List[Span]] = []
  var row: Row = []
  var used = 0
  for item in word {
    let total = item.text.count_chars()
    for index in range(total) {
      let ch = item.text[index..index + 1]
      let w = cells(ch)
      if used + w > width and !row.is_empty() {
        rows += [row]
        row = []
        used = 0
      }
      row = append(row, ch, item.style)
      used += w
    }
  }
  rows += [row] when !row.is_empty()
  rows
}

## Word-wrap styled spans to width cells; runs keep their styles (a space between two words
## keeps the style of the span it came from), spaces at a break are dropped, and a word wider
## than the row is broken at the cell limit. Always returns at least one row.
export pure wrap_spans(spans: Row, width: Int) -> List[List[Span]] {
  let limit = if width < 1 { 1 } else { width }
  var words: List[List[Span]] = []
  var gaps: List[Style] = []
  var current: Row = []
  for item in spans {
    let pieces = item.text.split(" ")
    for index in range(pieces.len()) {
      if index > 0 and !current.is_empty() {
        words += [current]
        gaps += [item.style]
        current = []
      }
      current = append(current, pieces[index], item.style)
    }
  }
  if !current.is_empty() {
    words += [current]
    gaps += [plain()]
  }
  return [empty_row()] when words.is_empty()

  var rows: List[List[Span]] = []
  var row: Row = []
  var used = 0
  for index in range(words.len()) {
    let word = words[index]
    let word_width = row_width(word)
    if used > 0 and used + 1 + word_width <= limit {
      row = append(row, " ", gaps[index - 1])
      row = extend(row, word)
      used += 1 + word_width
      continue
    }
    if used > 0 {
      rows += [row]
      row = []
      used = 0
    }
    if word_width <= limit {
      row = word
      used = word_width
      continue
    }
    let pieces = break_long(word, limit)
    for piece_index in range(pieces.len()) {
      if piece_index + 1 == pieces.len() {
        row = pieces[piece_index]
        used = row_width(row)
      } else {
        rows += [pieces[piece_index]]
      }
    }
  }
  rows += [row] when !row.is_empty()
  rows
}

## Word-wrap plain text in one style.
export pure wrap(text: Str, width: Int, style: Style) -> List[List[Span]] {
  wrap_spans(span(text, style), width)
}

## Word-wrap a paragraph of text that may contain newlines; each newline starts a new paragraph.
export pure wrap_lines(text: Str, width: Int, style: Style) -> List[List[Span]] {
  var rows: List[List[Span]] = []
  for line in text.split("\n") {
    rows += wrap(line, width, style)
  }
  rows
}

## Place a row at a cell column, overwriting the left row from that column on.
export pure place_over(left: Row, right: Row, col: Int) -> Row {
  let prefix = clipped(left, col)
  let gap = col - row_width(prefix)
  var out = prefix
  out = extend(out, spaces(gap)) when gap > 0
  extend(out, right)
}

pure hex_digit(ch: Str) -> Int {
  let digits = "0123456789abcdef"
  for index in range(16) {
    if digits[index..index + 1] == ch { return index }
  }
  -1
}

# The 0..255 components of a #rrggbb colour, or nulls when it is not one.
pure rgb_of(hex: Str) -> List[Int] {
  let text = hex.trim().lower()
  guard text.starts_with("#") and text.count_chars() == 7 else { return [] }
  var out: List[Int] = []
  for index in range(3) {
    let high = hex_digit(text[1 + index * 2..2 + index * 2])
    let low = hex_digit(text[2 + index * 2..3 + index * 2])
    guard high >= 0 and low >= 0 else { return [] }
    out += [high * 16 + low]
  }
  out
}

pure truecolor_code(hex: Str, base: Int) -> Str? {
  let parts = rgb_of(hex)
  guard parts.len() == 3 else { return null }
  f"{base};2;{parts[0]};{parts[1]};{parts[2]}"
}

## Encode one row as SGR-styled text with a reset after every styled span.
export pure ansi(row: Row) -> Str {
  var out = ""
  for item in row {
    let text = item.text
    continue when text.is_empty()
    let style = item.style
    var codes = attribute_codes(style)
    if let fg = style.fg { codes += [f"38;5;{fg}"] }
    if let fg = style.fg_hex {
      if let found = truecolor_code(fg, 38) { codes += [found] }
    }
    if let bg = style.bg { codes += [f"48;5;{bg}"] }
    if let bg = style.bg_hex {
      if let found = truecolor_code(bg, 48) { codes += [found] }
    }
    let opened = if let url = style.link { f"\u{1b}]8;;{url}\u{1b}\\" } else { "" }
    let closed = if style.link != null { "\u{1b}]8;;\u{1b}\\" } else { "" }
    if codes.is_empty() {
      out += opened + text + closed
    } else {
      out += opened + f"\u{1b}[0;{codes.join(";")}m{text}\u{1b}[0m" + closed
    }
  }
  out
}
