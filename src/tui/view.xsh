##! Pure transcript viewport and footer rendering for the terminal UI.

## One rendered screen region; lines exclude the terminal control prefix.
export type View = {lines: List[Str], footer: Str}

## Sanitize one untrusted transcript line and clip it to the terminal width.
export pure line(text: Str, width: Int) -> Str {
  let safe = tui.safe_single_line(text)
  tui.cell_clip(safe, width)
}

## Render the visible transcript window above a one-line status footer.
## `scroll` is the number of lines hidden below the window's bottom edge and
## is clamped to the available transcript length.
export pure render(transcript: List[Str], width: Int, height: Int, scroll: Int, status: Str) -> View {
  let body_rows = if height > 1 { height - 1 } else { 1 }
  let rendered = [line(entry, width) for entry in transcript]
  let total = rendered.len()
  let hidden = if scroll < 0 { 0 } else if scroll > total { total } else { scroll }
  let end = total - hidden
  let start = if end > body_rows { end - body_rows } else { 0 }
  let lines = if start < end { rendered[start..end] } else { [] }
  let footer = line(status, width)
  View(lines:, footer:)
}
