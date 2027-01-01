##! Typed terminal key decoding and single-line editing for the terminal UI.

## One decoded input event from the terminal.
export enum Key {
  Insert(Str),
  Paste(Str),
  Enter,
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
}

## Decoder result: complete keys and an incomplete trailing escape prefix.
export type Decoded = {keys: List[Key], rest: Str}

const ESC = "\u{1b}"
const PASTE_START = "\u{1b}[200~"
const PASTE_END = "\u{1b}[201~"

pure digit(ch: Str) -> Bool {
  ch == "0" or ch == "1" or ch == "2" or ch == "3" or ch == "4" or ch == "5" or ch == "6" or ch == "7" or ch == "8" or ch == "9"
}

pure ignored(ch: Str) -> Bool {
  ch == "\u{0}" or ch == "\u{f}" or ch == "\u{11}" or ch == "\u{12}" or ch == "\u{13}" or ch == "\u{14}" or ch == "\u{16}" or ch == "\u{18}" or ch == "\u{19}" or ch == "\u{1a}" or ch == "\u{1c}" or ch == "\u{1d}" or ch == "\u{1e}" or ch == "\u{1f}"
}

pure control(ch: Str) -> Key? {
  return Enter when ch == "\r" or ch == "\n"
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

pure ss3_key(seq: Str) -> Key? {
  return Up when seq == "\u{1b}OA"
  return Down when seq == "\u{1b}OB"
  return Right when seq == "\u{1b}OC"
  return Left when seq == "\u{1b}OD"
  return Home when seq == "\u{1b}OH"
  return End when seq == "\u{1b}OF"
  null
}

pure paste_body(body: Str) -> Str {
  body.replace("\r", with: "").replace("\n", with: " ")
}

## Decode one chunk of terminal input, retaining an incomplete escape prefix.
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
            if !digit(c) and c != ";" {
              complete = true
              break
            }
          }
          break unless complete
          let seq = text[index..pos]
          if let found = csi_key(seq) {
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

## One editable input line with recency history.
export type Line = {text: Str, cursor: Int, history: List[Str], position: Int, draft: Str}

## An empty input line with no history.
export pure empty_line() -> Line {
  Line(text: "", cursor: 0, history: [], position: -1, draft: "")
}

pure with_text(line: Line, text: Str, cursor: Int) -> Line {
  Line(text:, cursor:, history: line.history, position: line.position, draft: line.draft)
}

## Insert text at the cursor and advance it past the inserted text.
export pure insert(line: Line, value: Str) -> Line {
  let length = line.text.count_chars()
  let text = line.text[0..line.cursor] + value + line.text[line.cursor..length]
  with_text(line, text, line.cursor + value.count_chars())
}

## Replace the whole draft with edited text and leave history browsing.
export pure replace(line: Line, text: Str) -> Line {
  Line(text:, cursor: text.count_chars(), history: line.history, position: -1, draft: "")
}

## Delete the scalar before the cursor; at the start the line is unchanged.
export pure backspace(line: Line) -> Line {
  return line when line.cursor == 0
  let text = line.text[0..line.cursor - 1] + line.text[line.cursor..line.text.count_chars()]
  with_text(line, text, line.cursor - 1)
}

## Delete the scalar under the cursor; at the end the line is unchanged.
export pure delete(line: Line) -> Line {
  let length = line.text.count_chars()
  return line when line.cursor >= length
  let text = line.text[0..line.cursor] + line.text[line.cursor + 1..length]
  with_text(line, text, line.cursor)
}

## Move the cursor one scalar left, clamped at the start.
export pure left(line: Line) -> Line {
  with_text(line, line.text, if line.cursor > 0 { line.cursor - 1 } else { 0 })
}

## Move the cursor one scalar right, clamped at the end.
export pure right(line: Line) -> Line {
  let length = line.text.count_chars()
  with_text(line, line.text, if line.cursor < length { line.cursor + 1 } else { length })
}

## Move the cursor before the first scalar.
export pure home(line: Line) -> Line {
  with_text(line, line.text, 0)
}

## Move the cursor after the last scalar.
export pure end(line: Line) -> Line {
  with_text(line, line.text, line.text.count_chars())
}

## Remove all text and place the cursor at the start.
export pure clear_line(line: Line) -> Line {
  with_text(line, "", 0)
}

## Remove text from the cursor to the end.
export pure kill_line(line: Line) -> Line {
  with_text(line, line.text[0..line.cursor], line.cursor)
}

## Remove the word before the cursor, skipping preceding spaces first.
export pure back_word(line: Line) -> Line {
  let text = line.text
  var start = line.cursor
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
  with_text(line, text[0..start] + text[line.cursor..text.count_chars()], start)
}

## Recall the previous history entry, saving the current draft once.
export pure up(line: Line) -> Line {
  return line when line.history.is_empty()
  if line.position < 0 {
    let position = line.history.len() - 1
    let text = line.history[position]
    Line(text:, cursor: text.count_chars(), history: line.history, position:, draft: line.text)
  } else if line.position > 0 {
    let position = line.position - 1
    let text = line.history[position]
    Line(text:, cursor: text.count_chars(), history: line.history, position:, draft: line.draft)
  } else {
    line
  }
}

## Move forward in history and restore the draft after the newest entry.
export pure down(line: Line) -> Line {
  guard line.position >= 0 else { return line }
  let next = line.position + 1
  if next < line.history.len() {
    let text = line.history[next]
    Line(text:, cursor: text.count_chars(), history: line.history, position: next, draft: line.draft)
  } else {
    Line(text: line.draft, cursor: line.draft.count_chars(), history: line.history, position: -1, draft: "")
  }
}

## Record a nonempty line in history and reset the editing state.
export proc submit(line: Line) -> Line {
  var history = line.history
  if !line.text.is_empty() and (history.is_empty() or history[-1] != line.text) {
    history = [@history, line.text]
  }
  Line(text: "", cursor: 0, history:, position: -1, draft: "")
}

## Apply one key to the line; Enter, interrupt, EOF and editor keys are caller events.
export pure apply(line: Line, key: Key) -> Line {
  match key {
    Insert(value) | Paste(value) => insert(line, value)
    Backspace => backspace(line)
    Delete => delete(line)
    Left => left(line)
    Right => right(line)
    Up => up(line)
    Down => down(line)
    Home => home(line)
    End => end(line)
    ClearLine => clear_line(line)
    KillLine => kill_line(line)
    BackWord => back_word(line)
    Enter | Tab | BackTab | Escape | Interrupt | Eof | Editor | PageUp | PageDown => line
  }
}
