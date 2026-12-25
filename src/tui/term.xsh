##! Terminal ownership: raw mode, alternate screen and framed drawing.

use bytes
use tui.input
use tui.view

const ENTER_SEQ = "\u{1b}[?1049h\u{1b}[?25l\u{1b}[?2004h"
const LEAVE_SEQ = "\u{1b}[?2004l\u{1b}[?25h\u{1b}[?1049l"
const CLEAR_SEQ = "\u{1b}[H\u{1b}[2J"

## Terminal attributes as reported by the host.
export type TtyAttrs = {cflag: Int, control_chars: List[Int], crnl: Bool, echo: Bool, iflag: Int, ispeed: Int, lflag: Int, line: Int, oflag: Int, ospeed: Int, raw: Bool}

## Terminal window size in cells.
export type Size = {cols: Int, rows: Int}

## One decoded terminal read.
export enum Input { Keys(input.Decoded), Timeout, Eof }

## Put a terminal descriptor into raw mode and return its saved attributes.
export proc enter_raw(fd: Int) -> Result[TtyAttrs, Error] {
  let saved = unix.tty_attrs(fd)?
  let mode = unix.tty_mode(saved, "raw")?
  unix.set_tty_attrs(mode, fd:)
  Ok(saved)
}

## Restore terminal attributes saved by enter_raw.
export proc restore_raw(fd: Int, attrs: TtyAttrs) -> Result[Unit, Error] {
  unix.set_tty_attrs(attrs, fd:)
}

## Return the terminal size in cells, falling back to 80 by 24.
export proc window(fd: Int) -> Size {
  if let Ok(found) = unix.window_size(fd) {
    return Size(cols: found.cols, rows: found.rows) when found.cols > 0 and found.rows > 0
  }
  Size(cols: 80, rows: 24)
}

## Encode a full-screen alternate-mode frame for one rendered view.
export pure frame(content: view.View, size: Size) -> Str {
  let footer_row = if size.rows < 1 { 1 } else { size.rows }
  CLEAR_SEQ + content.lines.join("\r\n") + f"\u{1b}[{footer_row};1H\u{1b}[2K" + content.footer
}

## Write all bytes of terminal text to a descriptor, handling short writes.
export proc write(fd: Int, text: Str) -> Result[Unit, Error] {
  let data = bytes.from_text(text)
  var offset = 0
  loop {
    break when offset >= data.len()
    let count = unix.write_fd(fd, data[offset..])?
    fail "terminal write made no progress" when count == 0
    offset += count
  }
  Ok(())
}

## Enter the alternate screen with hidden cursor and bracketed paste.
export proc enter_screen(fd: Int) -> Result[Unit, Error] {
  write(fd, ENTER_SEQ)
}

## Leave the alternate screen, restoring cursor and paste state.
export proc leave_screen(fd: Int) -> Result[Unit, Error] {
  write(fd, LEAVE_SEQ)
}

## Wait up to timeout_ms for input, decoding bytes and retaining split escapes.
export proc read(fd: Int, pending: Str, timeout_ms: Int) -> Result[Input, Error] {
  let ready = unix.poll_fd(fd, ["readable"], timeout_ms:)?
  if ready.is_empty() {
    return Ok(Keys(input.flush(pending))) when !pending.is_empty()
    return Ok(Timeout)
  }
  let chunk = unix.read_fd(fd, 4096)?
  return Ok(Eof) when chunk.is_empty()
  let text = chunk.utf8() ?? { |_| "" }
  Ok(Keys(input.decode(pending, text)))
}
