##! Typed terminal key decoding and the multiline composer model for the terminal UI.

use tui

## One decoded input event from the terminal.
export enum Key {
  Insert(Str),
  Paste(Str),
  Enter,
  Newline,
  Backspace,
  Delete,
  Left,
  Right,
  Up,
  Down,
  Home,
  End,
  ClearLine,
  KillLine,
  BackWord,
  Tab,
  BackTab,
  Escape,
  Interrupt,
  Eof,
  Editor,
  PageUp,
  PageDown,
  FullTranscript,
}

## Decoder result: complete keys and an incomplete trailing escape prefix.
export type Decoded = {keys: List[Key], rest: Str}

## Input held across reads: an incomplete escape prefix and an incomplete UTF-8 tail.
export type Incomplete = {text: Str, bytes: Bytes}

## One decode step: the complete keys and what remains pending.
export type Fed = {decoded: Decoded, rest: Incomplete}

## Bytes split into complete UTF-8 text and an incomplete trailing sequence.
export type TextBytes = {text: Str, rest: Bytes}

const ESC = "\u{1b}"
const PASTE_START = "\u{1b}[200~"
const PASTE_END = "\u{1b}[201~"

pure digit(ch: Str) -> Bool {
  ch == "0" or ch == "1" or ch == "2" or ch == "3" or ch == "4" or ch == "5" or ch == "6" or ch == "7" or ch == "8" or ch == "9"
}

pure ignored(ch: Str) -> Bool {
  ch == "\u{0}" or ch == "\u{11}" or ch == "\u{12}" or ch == "\u{13}" or ch == "\u{14}" or ch == "\u{16}" or ch == "\u{18}" or ch == "\u{19}" or ch == "\u{1a}" or ch == "\u{1c}" or ch == "\u{1d}" or ch == "\u{1e}" or ch == "\u{1f}"
}

# Carriage return submits; Ctrl+J (line feed) inserts a newline in the composer.
pure control(ch: Str) -> Key? {
  return Enter when ch == "\r"
  return Newline when ch == "\n"
  return Backspace when ch == "\u{7f}" or ch == "\u{8}"
  return Tab when ch == "\t"
  return Home when ch == "\u{1}"
  return Left when ch == "\u{2}"
  return Interrupt when ch == "\u{3}"
  return Eof when ch == "\u{4}"
  return End when ch == "\u{5}"
  return Right when ch == "\u{6}"
  return Editor when ch == "\u{7}"
  return KillLine when ch == "\u{b}"
  return Down when ch == "\u{e}"
  return Up when ch == "\u{10}"
  return FullTranscript when ch == "\u{f}"
  return ClearLine when ch == "\u{15}"
  return BackWord when ch == "\u{17}"
  null
}

pure csi_key(seq: Str) -> Key? {
  return Up when seq == "\u{1b}[A"
  return Down when seq == "\u{1b}[B"
  return Right when seq == "\u{1b}[C"
  return Left when seq == "\u{1b}[D"
  return Home when seq == "\u{1b}[H" or seq == "\u{1b}[1~" or seq == "\u{1b}[7~"
  return End when seq == "\u{1b}[F" or seq == "\u{1b}[4~" or seq == "\u{1b}[8~"
  return Delete when seq == "\u{1b}[3~"
  return PageUp when seq == "\u{1b}[5~"
  return PageDown when seq == "\u{1b}[6~"
  return BackTab when seq == "\u{1b}[Z"
  null
}

# Kitty keyboard-protocol CSI-u keys: ESC [ code[:alt] [; mods[:event] ...] u.
pure csi_u_key(seq: Str) -> Key? {
  let size = seq.count_chars()
  return null unless size > 3 and seq[size - 1..size] == "u"
  let fields = seq[2..size - 1].split(";")
  let code = fields[0].split(":")[0].parse_int() ?? -1
  var mods = 1
  if fields.len() >= 2 {
    mods = fields[1].split(":")[0].parse_int() ?? 1
  }
  let shift = mods == 2 or mods == 4 or mods == 6 or mods == 8
  match code {
    13 => Enter
    27 => Escape
    127 => Backspace
    9 => if shift { BackTab } else { Tab }
    111 => if mods == 5 or mods == 7 or mods == 13 or mods == 15 { FullTranscript } else { null }
    else => null
  }
}

pure ss3_key(seq: Str) -> Key? {
  return Up when seq == "\u{1b}OA"
  return Down when seq == "\u{1b}OB"
  return Right when seq == "\u{1b}OC"
  return Left when seq == "\u{1b}OD"
  return Home when seq == "\u{1b}OH"
  return End when seq == "\u{1b}OF"
  null
}

# Pasted text becomes composer text; newlines are kept, carriage returns normalized.
pure paste_body(body: Str) -> Str {
  body.replace("\r\n", with: "\n").replace("\r", with: "\n")
}

## Decode one chunk of terminal text, retaining an incomplete escape prefix.
export pure decode(pending: Str, chunk: Str) -> Decoded {
  let text = pending + chunk
  var index = 0
  let total = text.count_chars()
  let keys: List[Key] = collect {
    loop {
      break when index >= total
      let ch = text[index..index + 1]
      if ch == ESC {
        break when index + 1 >= total
        let rest = text[index..total]
        break when PASTE_START.starts_with(rest) or PASTE_END.starts_with(rest)
        if rest.starts_with(PASTE_START) {
          let body_start = index + PASTE_START.count_chars()
          let tail = text[body_start..total]
          let tail_len = tail.count_chars()
          var scan = 0
          var found = -1
          loop {
            break when scan >= tail_len
            if scan + PASTE_END.count_chars() <= tail_len and tail[scan..scan + PASTE_END.count_chars()] == PASTE_END {
              found = scan
              break
            }
            scan += 1
          }
          break when found < 0
          yield Paste(paste_body(tail[0..found]))
          index = body_start + found + PASTE_END.count_chars()
          continue
        }
        if rest.starts_with(PASTE_END) {
          index += PASTE_END.count_chars()
          continue
        }
        let next = text[index + 1..index + 2]
        if next == "[" {
          var pos = index + 2
          var complete = false
          loop {
            break when pos >= total
            let c = text[pos..pos + 1]
            pos += 1
            if !digit(c) and c != ";" and c != ":" and c != "<" and c != "=" and c != ">" and c != "?" {
              complete = true
              break
            }
          }
          break unless complete
          let seq = text[index..pos]
          if seq.ends_with("u") {
            if let found = csi_u_key(seq) {
              yield found
            }
          } else if let found = csi_key(seq) {
            yield found
          }
          index = pos
          continue
        }
        if next == "O" {
          break when index + 3 > total
          let seq = text[index..index + 3]
          if let found = ss3_key(seq) {
            yield found
          }
          index += 3
          continue
        }
        if next == "Z" {
          yield BackTab
          index += 2
          continue
        }
        yield Escape
        index += 1
        continue
      }
      if let mapped = control(ch) {
        yield mapped
        index += 1
        continue
      }
      yield Insert(ch) unless ignored(ch)
      index += 1
    }
  }
  Decoded(keys, text[index..total])
}

## Turn a lone pending escape into an Escape key after a read timeout.
export pure flush(pending: Str) -> Decoded {
  return Decoded([Escape], "") when pending == ESC
  Decoded([], pending)
}

## No pending input.
export pure empty_pending() -> Incomplete {
  Incomplete(text: "", bytes: b"")
}

## Split bytes into complete UTF-8 text and an incomplete trailing character.
export pure utf8_split(data: Bytes) -> TextBytes {
  let total = data.len()
  if total == 0 { return TextBytes(text: "", rest: b"") }
  match data.utf8() {
    Ok(text) => return TextBytes(text:, rest: b"")
    Err(_) => ()
  }
  # Walk back over continuation bytes to the lead byte of the last sequence.
  var pos = total - 1
  var back = 0
  loop {
    break when pos < 0 or back >= 3
    let byte = data.byte_at(pos) ?? 0
    break unless byte >= 128 and byte < 192
    pos -= 1
    back += 1
  }
  return TextBytes(text: data.decode_lossy(), rest: b"") when pos < 0
  let lead = data.byte_at(pos) ?? 0
  let need = if lead < 128 { 1 } else if lead < 192 { 2 } else if lead < 224 { 3 } else if lead < 245 { 4 } else { 1 }
  return TextBytes(text: data.decode_lossy(), rest: b"") when total - pos >= need
  let head = data[0..pos]
  TextBytes(text: head.decode_lossy(), rest: data[pos..total])
}

## Decode one byte chunk after previously retained incomplete input.
export pure feed(pending: Incomplete, chunk: Bytes) -> Fed {
  let joined = bytes.concat([pending.bytes, chunk])
  let split = utf8_split(joined)
  let decoded = decode(pending.text, split.text)
  Fed(decoded:, rest: Incomplete(text: decoded.rest, bytes: split.rest))
}

## Return pending input after a read timeout; a lone Escape becomes a key, a partial
## UTF-8 character stays pending.
export pure flush_incomplete(pending: Incomplete) -> Fed {
  let flushed = flush(pending.text)
  Fed(decoded: flushed, rest: Incomplete(text: flushed.rest, bytes: pending.bytes))
}

## One editable composer draft with recency history.
export type Composer = {text: Str, cursor: Int, history: List[Str], position: Int, draft: Str}

## One visual row of the draft: a character range of the draft text.
export type Segment = {start: Int, end: Int}

## A 0-based visual row and cell column inside a row's text.
export type Cursor = {row: Int, col: Int}

## An empty composer with no history.
export pure empty() -> Composer {
  Composer(text: "", cursor: 0, history: [], position: -1, draft: "")
}

pure with_text(composer: Composer, text: Str, cursor: Int) -> Composer {
  Composer(text:, cursor:, history: composer.history, position: composer.position, draft: composer.draft)
}

## Insert text at the cursor and advance it past the inserted text.
export pure insert(composer: Composer, value: Str) -> Composer {
  let length = composer.text.count_chars()
  let text = composer.text[0..composer.cursor] + value + composer.text[composer.cursor..length]
  with_text(composer, text, composer.cursor + value.count_chars())
}

## Insert a newline at the cursor (Ctrl+J).
export pure newline(composer: Composer) -> Composer {
  insert(composer, "\n")
}

## Clear the whole draft and leave history browsing.
export pure clear(composer: Composer) -> Composer {
  Composer(text: "", cursor: 0, history: composer.history, position: -1, draft: "")
}

## Replace the whole draft with edited text and leave history browsing.
export pure replace(composer: Composer, text: Str) -> Composer {
  Composer(text:, cursor: text.count_chars(), history: composer.history, position: -1, draft: "")
}

# The character bounds of the logical line holding cursor.
pure line_bounds(text: Str, cursor: Int) -> Segment {
  var start = cursor
  loop {
    break when start <= 0
    break when text[start - 1..start] == "\n"
    start -= 1
  }
  let total = text.count_chars()
  var end = cursor
  loop {
    break when end >= total
    break when text[end..end + 1] == "\n"
    end += 1
  }
  Segment(start:, end:)
}

## Delete the scalar before the cursor; at the start the draft is unchanged.
export pure backspace(composer: Composer) -> Composer {
  return composer when composer.cursor == 0
  let text = composer.text[0..composer.cursor - 1] + composer.text[composer.cursor..composer.text.count_chars()]
  with_text(composer, text, composer.cursor - 1)
}

## Delete the scalar under the cursor; at the end the draft is unchanged.
export pure delete(composer: Composer) -> Composer {
  let length = composer.text.count_chars()
  return composer when composer.cursor >= length
  let text = composer.text[0..composer.cursor] + composer.text[composer.cursor + 1..length]
  with_text(composer, text, composer.cursor)
}

## Move the cursor one scalar left, clamped at the start.
export pure left(composer: Composer) -> Composer {
  with_text(composer, composer.text, if composer.cursor > 0 { composer.cursor - 1 } else { 0 })
}

## Move the cursor one scalar right, clamped at the end.
export pure right(composer: Composer) -> Composer {
  let length = composer.text.count_chars()
  with_text(composer, composer.text, if composer.cursor < length { composer.cursor + 1 } else { length })
}

## Move the cursor before the first scalar of the current line.
export pure home(composer: Composer) -> Composer {
  let bounds = line_bounds(composer.text, composer.cursor)
  with_text(composer, composer.text, bounds.start)
}

## Move the cursor after the last scalar of the current line.
export pure end(composer: Composer) -> Composer {
  let bounds = line_bounds(composer.text, composer.cursor)
  with_text(composer, composer.text, bounds.end)
}

## Remove text from the start of the current line to the cursor.
export pure clear_line(composer: Composer) -> Composer {
  let bounds = line_bounds(composer.text, composer.cursor)
  let length = composer.text.count_chars()
  let text = composer.text[0..bounds.start] + composer.text[composer.cursor..length]
  with_text(composer, text, bounds.start)
}

## Remove text from the cursor to the end of the current line.
export pure kill_line(composer: Composer) -> Composer {
  let bounds = line_bounds(composer.text, composer.cursor)
  let length = composer.text.count_chars()
  with_text(composer, composer.text[0..composer.cursor] + composer.text[bounds.end..length], composer.cursor)
}

## Remove the word before the cursor, skipping preceding spaces first.
export pure back_word(composer: Composer) -> Composer {
  let text = composer.text
  var start = composer.cursor
  loop {
    break when start == 0
    break when text[start - 1..start] != " "
    start -= 1
  }
  loop {
    break when start == 0
    break when text[start - 1..start] == " "
    start -= 1
  }
  with_text(composer, text[0..start] + text[composer.cursor..text.count_chars()], start)
}

## Visual rows of the draft at width cells: word wrap within logical lines, long words
## broken at the cell limit, and the last row of a logical line showing its trailing spaces.
export pure segments(text: Str, width: Int) -> List[Segment] {
  let limit = if width < 1 { 1 } else { width }
  let total = text.count_chars()
  var out: List[Segment] = []
  var line_start = 0
  loop {
    var line_end = line_start
    loop {
      break when line_end >= total
      break when text[line_end..line_end + 1] == "\n"
      line_end += 1
    }
    if line_start == line_end {
      out += [Segment(start: line_start, end: line_start)]
    } else {
      var words: List[Segment] = []
      var p = line_start
      loop {
        break when p >= line_end
        if text[p..p + 1] == " " {
          p += 1
          continue
        }
        var we = p
        loop {
          break when we >= line_end
          break when text[we..we + 1] == " "
          we += 1
        }
        words += [Segment(start: p, end: we)]
        p = we
      }
      var row_start = -1
      var row_end = -1
      for word in words {
        if row_start < 0 {
          if tui.cell_width(text[word.start..word.end]) <= limit {
            row_start = word.start
            row_end = word.end
            continue
          }
          # hard-break a word wider than a row
          var chunk_start = word.start
          var chunk_width = 0
          for index in range(word.start, word.end) {
            let w = tui.cell_width(text[index..index + 1])
            if chunk_width + w > limit and index > chunk_start {
              out += [Segment(start: chunk_start, end: index)]
              chunk_start = index
              chunk_width = 0
            }
            chunk_width += w
          }
          row_start = chunk_start
          row_end = word.end
          continue
        }
        if tui.cell_width(text[row_start..word.end]) <= limit {
          row_end = word.end
          continue
        }
        out += [Segment(start: row_start, end: row_end)]
        row_start = word.start
        row_end = word.end
      }
      if row_start >= 0 {
        out += [Segment(start: row_start, end: line_end)]
      }
    }
    break when line_end >= total
    line_start = line_end + 1
  }
  out
}

## The text shown on one visual row.
export pure row_text(text: Str, segment: Segment) -> Str {
  text[segment.start..segment.end]
}

## The visual row and cell column of a cursor position in the draft at width cells.
export pure cursor_at(text: Str, cursor: Int, width: Int) -> Cursor {
  let segs = segments(text, width)
  var row = segs.len() - 1
  var col = 0
  for index in range(segs.len()) {
    let seg = segs[index]
    if cursor <= seg.end {
      row = index
      let from = if cursor < seg.start { seg.start } else { cursor }
      col = tui.cell_width(text[seg.start..from])
      break
    }
  }
  Cursor(row:, col:)
}

# The char index in a segment closest to a cell column, clamped to the segment.
pure index_at_col(text: Str, seg: Segment, col: Int) -> Int {
  var cursor = seg.start
  var used = 0
  loop {
    break when cursor >= seg.end
    let w = tui.cell_width(text[cursor..cursor + 1])
    break when used + w > col
    used += w
    cursor += 1
  }
  cursor
}

## Recall the previous history entry: the newest first, then the cursor to the draft
## start, then older entries. The current draft is saved once.
export pure history_up(composer: Composer) -> Composer {
  return composer when composer.history.is_empty()
  if composer.position < 0 {
    let position = composer.history.len() - 1
    let text = composer.history[position]
    return Composer(text:, cursor: text.count_chars(), history: composer.history, position:, draft: composer.text)
  }
  if composer.cursor > 0 {
    return with_text(composer, composer.text, 0)
  }
  return composer when composer.position == 0
  let position = composer.position - 1
  let text = composer.history[position]
  Composer(text:, cursor: text.count_chars(), history: composer.history, position:, draft: composer.draft)
}

## Move forward in history and restore the draft after the newest entry.
export pure history_down(composer: Composer) -> Composer {
  guard composer.position >= 0 else { return composer }
  let next = composer.position + 1
  if next < composer.history.len() {
    let text = composer.history[next]
    return Composer(text:, cursor: text.count_chars(), history: composer.history, position: next, draft: composer.draft)
  }
  Composer(text: composer.draft, cursor: composer.draft.count_chars(), history: composer.history, position: -1, draft: "")
}

## Up or Down: history when the draft fits one visual row, otherwise move between rows.
export pure move_vertical(composer: Composer, width: Int, up: Bool) -> Composer {
  let segs = segments(composer.text, width)
  if segs.len() <= 1 {
    return history_up(composer) when up
    return history_down(composer)
  }
  let here = cursor_at(composer.text, composer.cursor, width)
  let target = if up { here.row - 1 } else { here.row + 1 }
  if target < 0 {
    return history_up(composer) when up
    return composer
  }
  return composer when target >= segs.len()
  with_text(composer, composer.text, index_at_col(composer.text, segs[target], here.col))
}

## PageUp or PageDown in a multiline draft: move the cursor `rows` visual rows up or down,
## clamped to the first or last row, keeping its cell column. A one-row draft is unchanged.
export pure page_vertical(composer: Composer, width: Int, rows: Int, up: Bool) -> Composer {
  let segs = segments(composer.text, width)
  if segs.len() <= 1 { return composer }
  let here = cursor_at(composer.text, composer.cursor, width)
  let step = if rows < 1 { 1 } else { rows }
  var target = if up { here.row - step } else { here.row + step }
  if target < 0 { target = 0 }
  if target >= segs.len() { target = segs.len() - 1 }
  return composer when target == here.row
  with_text(composer, composer.text, index_at_col(composer.text, segs[target], here.col))
}

## Record a nonempty draft in history and reset the editing state.
export proc submit(composer: Composer) -> Composer {
  submit_with(composer, true)
}

## Reset the editing state after a submission, adding the draft to composer history only
## when history recording is on (`prompt_history.enabled`).
export proc submit_with(composer: Composer, record: Bool) -> Composer {
  var history = composer.history
  if record and !composer.text.trim().is_empty() and (history.is_empty() or history[-1] != composer.text) {
    history = [@history, composer.text]
  }
  Composer(text: "", cursor: 0, history:, position: -1, draft: "")
}

## Apply one key to the composer; Enter, interrupt, EOF, editor and Up/Down are caller events.
export pure apply(composer: Composer, key: Key) -> Composer {
  match key {
    Insert(value) | Paste(value) => insert(composer, value)
    Newline => newline(composer)
    Backspace => backspace(composer)
    Delete => delete(composer)
    Left => left(composer)
    Right => right(composer)
    Home => home(composer)
    End => end(composer)
    ClearLine => clear_line(composer)
    KillLine => kill_line(composer)
    BackWord => back_word(composer)
    Enter | Up | Down | Tab | BackTab | Escape | Interrupt | Eof | Editor | PageUp | PageDown | FullTranscript => composer
  }
}
