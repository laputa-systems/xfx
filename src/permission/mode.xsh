##! Interactive permission modes, named as FX names them: ask, auto and full-access.

## How a tool action is decided beyond the explicit rules: ask the person, let FX's
## auto defaults decide, or allow everything (FX's older yolo name).
export enum Mode: Str { Ask = "ask", Auto = "auto", FullAccess = "full-access" }

## Parse a permission mode: ask, auto, full-access, full access or the older yolo.
export proc mode_of(text: Str) -> Mode? {
  let value = text.trim().lower()
  return Ask when value == "ask"
  return Auto when value == "auto"
  return FullAccess when value == "full-access" or value == "full access" or value == "yolo"
  null
}

## The name saved and accepted on the command line: ask, auto or full-access.
export pure mode_name(mode: Mode) -> Str {
  match mode {
    Ask => "ask"
    Auto => "auto"
    FullAccess => "full-access"
  }
}

## The statusline label FX prints: ask, auto or full access.
export pure mode_label(mode: Mode) -> Str {
  match mode {
    Ask => "ask"
    Auto => "auto"
    FullAccess => "full access"
  }
}

## The next mode in FX's Shift+Tab order: ask, auto, full access, ask.
export pure mode_cycle(mode: Mode) -> Mode {
  match mode {
    Ask => Auto
    Auto => FullAccess
    FullAccess => Ask
  }
}
