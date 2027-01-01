##! Terminal ownership: raw mode, FX's mode sequences, framed painting and input reads.

use bytes
use tui.input
use tui.style
use tui.view

# FX's interactive mode enable sequence (src/ui/terminal/terminal.zig
# interactive_mode_enable_sequence): modifyOtherKeys, kitty keyboard protocol,
# bracketed paste, paste events, autowrap off — on the main screen, never the
# alternate screen.
const ENTER_SEQ = "\u{1b}[>4;2m\u{1b}[>1u\u{1b}[?2004h\u{1b}[?5522h\u{1b}[?7l"
# FX's shutdown sequence (T11 tape frame 24-25 plus app_lifecycle.zig:1862):
# every input mode restored, origin mode reset (which homes the cursor),
# terminal colours returned, the window title cleared, autowrap re-enabled.
# No alternate screen to leave. FX writes the trailing `?7h` after its own
# recorder stops, so the frozen FX tape omits it while tmux reports
# wrap_flag=1 after FX exits; XFX's stdout is recorded by the pane, so the
# final replayed screen shows autowrap on.
const LEAVE_SEQ = "\u{1b}[?2031l\u{1b}[?2026l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1004l\u{1b}[?1006l\u{1b}[?1l\u{1b}>\u{1b}[4l\u{1b}[?6l\u{1b}[?2004l\u{1b}]110\u{1b}\\\u{1b}]111\u{1b}\\\u{1b}]7501;state=clear\u{1b}\\\u{1b}[?5522l\u{1b}[<u\u{1b}[>4;0m\u{1b}]0;\u{1b}\\\u{1b}[?7h\u{1b}[0m"

## Terminal attributes as reported by the host.
export type TtyAttrs = {cflag: Int, control_chars: List[Int], crnl: Bool, echo: Bool, iflag: Int, ispeed: Int, lflag: Int, line: Int, oflag: Int, ospeed: Int, raw: Bool}

## Terminal window size in cells.
export type Size = {cols: Int, rows: Int}

## One decoded terminal read: complete keys with what stays pending, a timeout or EOF.
export enum Input { Keys(input.Decoded, input.Incomplete), Timeout(input.Incomplete), Eof(input.Incomplete) }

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

## Encode one frame: clear the main screen, paint every row at its absolute position, then
## place the cursor (visible only when the frame says so).
export pure frame(content: view.Frame) -> Str {
  var out = "\u{1b}[?25l\u{1b}[2J"
  for index in range(content.rows.len()) {
    out += f"\u{1b}[{index + 1};1H"
    out += style.ansi(content.rows[index])
  }
  out += f"\u{1b}[{content.cursor_row + 1};{content.cursor_col + 1}H"
  out += "\u{1b}[?25h" when content.cursor_visible
  out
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

## Enter the interactive screen: FX's mode sequences, main screen, hidden cursor until painted.
export proc enter_screen(fd: Int) -> Result[Unit, Error] {
  write(fd, ENTER_SEQ + "\u{1b}[?25l")
}

## Restore the terminal on exit: FX's shutdown sequence, leaving the last frame on screen.
export proc leave_screen(fd: Int) -> Result[Unit, Error] {
  write(fd, LEAVE_SEQ)
}

## Wait up to timeout_ms for input, keeping split escapes and split UTF-8 characters pending.
export proc read(fd: Int, pending: input.Incomplete, timeout_ms: Int) -> Result[Input, Error] {
  let ready = unix.poll_fd(fd, ["readable"], timeout_ms:)?
  if ready.is_empty() {
    let flushed = input.flush_incomplete(pending)
    return Ok(Keys(flushed.decoded, flushed.rest)) when !flushed.decoded.keys.is_empty()
    return Ok(Timeout(flushed.rest))
  }
  let chunk = unix.read_fd(fd, 4096)?
  return Ok(Eof(pending)) when chunk.is_empty()
  let fed = input.feed(pending, chunk)
  Ok(Keys(fed.decoded, fed.rest))
}
