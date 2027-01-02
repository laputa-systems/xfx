##! FX theme files: scan the profile's `themes` folder, parse native theme files and map
##! their colour slots onto the renderer's palette.
##!
##! FX lists `off`, `fx`, the themes it ships and then every `.json` file in
##! `<home>/themes` (`src/core/themes/catalog.zig`), each described as `your file` plus its
##! mode or why it does not load, and loads a named file in place of a shipped theme of the
##! same name (`src/core/themes/source.zig`). The file format is FX's native slot schema
##! (`src/core/shared/theme.zig` `parseNative`): `type`, `name`, `background`, `colors` and
##! `syntax`, where a slot is `"#rgb"`/`"#rrggbb"` or `{fg, bg, bold, italic}`. Slots the
##! renderer has no use for (diff, agent, syntax colours) and the terminal `background`
##! and `foreground` slots are parsed and validated but not painted; see
##! docs/xfx2-tui-parity.md.

use fs
use json
use tui.commands
use tui.style

const MAX_THEME_BYTES = 1048576
const MAX_NAME_CHARS = 64
const MAX_LISTED_CHOICES = 24
const SHIPPED = ["geist", "breadbin", "dotmatrix", "beige"]
const RESERVED = ["off", "fx", "light", "dark"]
const COLOR_KEYS = ["divider", "hint", "statusline", "tag", "subtitle", "system_notice_label", "system_notice_text", "dim", "warning", "green", "red", "diff_added", "diff_removed", "diff_added_word", "diff_removed_word", "approval_button_inactive", "selected_completion", "permission_auto", "accent", "user_card_marker", "user_card_accent", "inline_code", "task_completed", "heading", "quote", "list_marker", "rule", "tool_stdout", "tool_stderr", "link", "agent_1", "agent_2", "agent_3", "agent_4", "agent_5", "agent_6", "diff_added_marker", "diff_removed_marker", "foreground"]
const SYNTAX_KEYS = ["keyword", "string", "number", "comment", "function", "variable", "operator", "constant", "type", "punctuation"]
const SINGLE_COLOR_KEYS = ["diff_added_marker", "diff_removed_marker", "foreground"]

## One theme row the /theme list offers: its name and FX's description of it.
export type Choice = {name: Str, description: Str}

# One slot's parsed colour and attributes.
type Spec = {fg: Str?, bg: Str?, bold: Bool, italic: Bool}

# The colours of a parsed theme file and the terminal mode it is for.
type Parsed = {light: Bool, colors: Map[Str]}

## One theme file read from the profile's `themes` folder: its name, its mode, why it does
## not load, and its parsed colour slots.
export type Found = {
  name: Str,
  light: Bool,
  problem: Str?,
  detail: Str?,
  colors: Map[Str],
}

## What `/theme <name>` resolves to for a dark terminal: the palette to apply, or why the
## theme did not apply (no such theme, a broken file with its reason, or a light-only theme).
export enum Outcome {
  Palette(commands.Palette),
  Missing,
  Broken(Str),
  NotDark,
}

## FX's `validThemeName`: 1 to 64 letters, digits, `-`, `_` or `.`, and not a dot path.
export pure valid_name(name: Str) -> Bool {
  let count = name.count_chars()
  if count == 0 or count > MAX_NAME_CHARS { return false }
  if name == "." or name == ".." { return false }
  for index in range(count) {
    let ch = name[index..index + 1]
    let code = ch.byte_at(0) ?? 0
    let letter = (code >= 48 and code <= 57) or (code >= 65 and code <= 90) or (code >= 97 and code <= 122)
    if !letter and ch != "-" and ch != "_" and ch != "." { return false }
  }
  true
}

## Whether a name is one of fx's reserved theme values (`off`, `fx`, `light`, `dark`).
export pure reserved(name: Str) -> Bool {
  let lowered = name.lower()
  for word in RESERVED {
    if lowered == word { return true }
  }
  false
}

# A `#rgb` or `#rrggbb` colour as lowercase `#rrggbb`, or null.
pure hex_color(text: Str) -> Str? {
  let lowered = text.trim().lower()
  if !lowered.starts_with("#") { return null }
  let digits = lowered[1..lowered.count_chars()]
  for index in range(digits.count_chars()) {
    let ch = digits[index..index + 1]
    let code = ch.byte_at(0) ?? 0
    if !((code >= 48 and code <= 57) or (code >= 97 and code <= 102)) { return null }
  }
  let count = digits.count_chars()
  if count == 3 {
    let r = digits[0..1]
    let g = digits[1..2]
    let b = digits[2..3]
    return f"#{r}{r}{g}{g}{b}{b}"
  }
  return null unless count == 6
  "#" + digits
}

# Whether the text is a hex colour with an alpha part (`#rgba`, `#rrggbbaa`), which fx's
# own format refuses.
pure has_alpha(text: Str) -> Bool {
  let lowered = text.trim().lower()
  if !lowered.starts_with("#") { return false }
  let count = lowered.count_chars()
  return false unless count == 5 or count == 9
  for index in range(1, count) {
    let ch = lowered[index..index + 1]
    let code = ch.byte_at(0) ?? 0
    if !((code >= 48 and code <= 57) or (code >= 97 and code <= 102)) { return false }
  }
  true
}

# `colors.<slot> "<value>" is not a color: ...`, FX's first-error detail text.
pure color_error(path: Str, text: Str) -> Str {
  return f"{path} \"{text}\" has an alpha part, which fx's own format does not take" when has_alpha(text)
  f"{path} \"{text}\" is not a color: use \"#RGB\", \"#RRGGBB\", or {{\"fg\", \"bg\", \"bold\", \"italic\"}}"
}

# Parse one slot value (a colour string or an object of fg, bg, bold, italic) into a Spec,
# or the detail FX's parser reports for its first error. Keys FX ignores are dropped, as
# fx loads a file that has them.
pure parse_spec(section: Str, slot: Str, value: Any, single_color: Bool) -> Result[Spec, Error] {
  let path = f"{section}.{slot}"
  if value is Str {
    guard let text = value.require(Str) else { fail f"{path} is not a color" }
    guard let hex = hex_color(text) else {
      if single_color { fail f"{path} takes one color and no other style" }
      fail color_error(path, text)
    }
    return Ok(Spec(fg: hex, bg: null, bold: false, italic: false))
  }
  guard let fields = value.require(Map[Any]) else {
    let shown = json.encode(value) ?? ""
    fail f"{path} {shown} is not a color: use \"#RGB\", \"#RRGGBB\", or {{\"fg\", \"bg\", \"bold\", \"italic\"}}"
  }
  var fg: Str? = null
  var bg: Str? = null
  var bold = false
  var italic = false
  for {key, value: field} in fields {
    if key == "fg" or key == "bg" {
      guard let text = field.require(Str) else { fail f"{path}.{key} must be a color for fg and bg, and true or false for bold and italic" }
      guard let hex = hex_color(text) else { fail color_error(f"{path}.{key}", text) }
      if key == "fg" { fg = hex } else { bg = hex }
    } else if key == "bold" or key == "italic" {
      guard let flag = field.require(Bool) else { fail f"{path}.{key} must be a color for fg and bg, and true or false for bold and italic" }
      if key == "bold" { bold = flag } else { italic = flag }
    }
  }
  if single_color and (bg != null or bold or italic or fg == null) {
    fail f"{path} takes one color and no other style"
  }
  if fg == null and bg == null { fail f"{path} needs \"fg\" or \"bg\"" }
  Ok(Spec(fg:, bg:, bold:, italic:))
}

pure known(keys: List[Str], key: Str) -> Bool {
  key in keys
}

# Parse a native theme file's text: its mode and its `colors` slots, keyed by slot name.
proc parse_theme(text: Str) -> Result[Parsed, Error] {
  let decoded = json.decode(text) ?? { |_| fail "not json" }
  guard let root = decoded.require(Map[Any]) else { fail "is not a JSON object" }
  var light = false
  if "type" in root {
    let type_value = root["type"]
    let shown = if type_value is Str { if let Ok(text) = type_value.require(Str) { text } else { "" } } else { "" }
    if shown.lower() == "light" {
      light = true
    } else if shown.lower() != "dark" {
      fail f"type \"{shown}\" must be \"dark\" or \"light\""
    }
  }
  if "name" in root {
    let name_value = root["name"]
    let shown = if name_value is Str { if let Ok(text) = name_value.require(Str) { text } else { "" } } else { "" }
    if shown.is_empty() { fail "name must be a string that is not empty" }
  }
  if "background" in root {
    let background = root["background"]
    guard let text = background.require(Str) else { fail "background is not a color: use \"#RGB\" or \"#RRGGBB\"" }
    guard hex_color(text) != null else { fail f"background \"{text}\" is not a color: use \"#RGB\" or \"#RRGGBB\"" }
  }
  var colors: Map[Str] = {}
  if "colors" in root {
    guard let group = root["colors"].require(Map[Any]) else { fail "colors must be an object of slots" }
    let keys = json.declared_keys(text, ["colors"]) ?? { |_| return Ok(Parsed(light: false, colors: {})) }
    for key in keys {
      continue unless known(COLOR_KEYS, key)
      let spec = parse_spec("colors", key, group[key], key in SINGLE_COLOR_KEYS)?
      if spec.fg != null { colors[key + ".fg"] = spec.fg ?? "" }
      if spec.bg != null { colors[key + ".bg"] = spec.bg ?? "" }
      if spec.bold { colors[key + ".bold"] = "1" }
      if spec.italic { colors[key + ".italic"] = "1" }
    }
  }
  if "syntax" in root {
    let syntax_value = root["syntax"]
    if syntax_value is Bool {
      let _ = syntax_value
    } else {
      guard let group = syntax_value.require(Map[Any]) else { fail "syntax must be an object of code slots, or false" }
      let keys = json.declared_keys(text, ["syntax"]) ?? { |_| return Ok(Parsed(light: false, colors: {})) }
      for key in keys {
        continue unless known(SYNTAX_KEYS, key)
        let _ = parse_spec("syntax", key, group[key], false)?
      }
    }
  }
  Ok(Parsed(light:, colors:))
}

## Read a theme file's text into its colour slots (`<slot>.fg` and friends) and mode, or the
## detail FX's parser reports for its first error.
export proc read_text(text: Str) -> Result[Parsed, Error] {
  parse_theme(text)
}

# Read one theme file from the profile's `themes` folder; `problem` names why it does not load.
proc read_file(home: Path, stem: Str) -> Found {
  let missing = Found(name: stem, light: false, problem: "unreadable", detail: null, colors: {})
  let root = fs.open_root(home) ?? { |_| return {...missing, problem: "unreadable"} }
  let rel = fp"themes/{stem}.json".require(RelPath) ?? { |_| return {...missing, problem: "not a file"} }
  let present = root.exists(rel) ?? { |_| false }
  return {...missing, problem: "missing"} unless present
  let meta = root.metadata(rel) ?? { |_| return {...missing, problem: "unreadable"} }
  if meta.kind != "file" { return {...missing, problem: "not a file"} }
  if meta.size > MAX_THEME_BYTES { return {...missing, problem: "too large"} }
  let snapshot = root.read_regular(rel, max_bytes: MAX_THEME_BYTES) ?? { |_| return missing }
  let text = snapshot.data.utf8() ?? { |_| return missing }
  match read_text(text) {
    Ok(parsed) => Found(name: stem, light: parsed.light, problem: null, detail: null, colors: parsed.colors)
    Err(cause) => {
      return Found(name: stem, light: false, problem: "not json", detail: null, colors: {}) when cause.message == "not json"
      Found(name: stem, light: false, problem: "not a theme", detail: cause.message, colors: {})
    }
  }
}

## FX's `Problem.text()` wording for a file that does not load.
export pure problem_text(problem: Str) -> Str {
  return "is not valid JSON" when problem == "not json"
  return "is not a theme fx can read" when problem == "not a theme"
  return "is over 1 MB" when problem == "too large"
  return "is not a file" when problem == "not a file"
  return "can't be read" when problem == "unreadable"
  return "has a name fx keeps for its own values" when problem == "reserved name"
  "has a name /theme can't take"
}

# Insertion-sort the file entries case-insensitively by name, as FX's catalog orders them.
pure sorted(entries: List[Found]) -> List[Found] {
  var out: List[Found] = []
  for entry in entries {
    var at = out.len()
    for index in range(out.len()) {
      if entry.name.lower() < out[index].name.lower() {
        at = index
        break
      }
    }
    out = [@out[0..at], entry, @out[at..out.len()]]
  }
  out
}

## The theme files in `<home>/themes`, sorted by name as FX's catalog lists them.
export proc files(home: Path) -> List[Found] {
  let root = fs.open_root(home) ?? { |_| return [] }
  let listing = root.children(p"themes", ordered: true) ?? { |_| return [] }
  var found: List[Found] = []
  for child in listing.children {
    let name = child.name()
    continue unless name.ends_with(".json") and name.count_chars() > 5
    let stem = name[0..name.count_chars() - 5]
    if !valid_name(stem) {
      found += [Found(name: stem, light: false, problem: "bad name", detail: null, colors: {})]
    } else if reserved(stem) {
      found += [Found(name: stem, light: false, problem: "reserved name", detail: null, colors: {})]
    } else {
      found += [read_file(home, stem)]
    }
  }
  sorted(found)
}

## The `/theme` list: `off`, `fx`, the shipped themes a file of that name does not replace,
## then the profile's theme files.
export proc catalog(home: Path) -> List[Choice] {
  let listed = files(home)
  var out: List[Choice] = []
  for item in commands.themes() {
    var shadowed = false
    if item.name in SHIPPED {
      for entry in listed {
        if entry.name == item.name { shadowed = true }
      }
    }
    continue when shadowed
    out += [Choice(name: item.name, description: item.description)]
  }
  for entry in listed {
    let description = if entry.problem == null {
      f"your file, {if entry.light { "light" } else { "dark" }}"
    } else {
      f"your file {problem_text(entry.problem ?? "")}"
    }
    out += [Choice(name: entry.name, description:)]
  }
  out
}

## The profile display root FX messages name: `$FX_HOME` when FX_HOME is set, else `~/.fx`,
## with a profile folder under it appended. `home` is the profile home.
export proc display_home(home: Path) -> Str {
  let base = (e"FX_HOME" ?? "").trim()
  let path = home.display()
  if !base.is_empty() {
    if path == base { return "$FX_HOME" }
    if path.starts_with(base + "/") {
      return "$FX_HOME/" + path[base.count_chars() + 1..path.count_chars()]
    }
  }
  let default_root = (e"HOME" ?? "") + "/.fx"
  if path == default_root { return "~/.fx" }
  if path.starts_with(default_root + "/") {
    return "~/.fx/" + path[default_root.count_chars() + 1..path.count_chars()]
  }
  "~/.fx"
}

## Where a theme file lives, as FX's messages name it: `$FX_HOME/themes/<name>.json`.
export proc display_path(home: Path, name: Str) -> Str {
  f"{display_home(home)}/themes/{name}.json"
}

## The choices FX's `/theme` unknown-name message lists: the reserved words, then every
## theme that loads, or the count of the rest.
export proc choices_text(home: Path) -> Str {
  var names: List[Str] = ["off", "fx", "light", "dark"]
  var more = 0
  for item in catalog(home) {
    if item.name == "off" or item.name == "fx" { continue }
    if item.description.starts_with("your file ") { continue }
    if item.description == "is not valid JSON" or item.description == "is not a theme fx can read" or item.description == "is over 1 MB" or item.description == "is not a file" or item.description == "can't be read" { continue }
    if item.description == "has a name fx keeps for its own values" or item.description == "has a name /theme can't take" { continue }
    if names.len() == MAX_LISTED_CHOICES {
      more += 1
      continue
    }
    names += [item.name]
  }
  var out = ""
  for index in range(names.len()) {
    if index > 0 {
      if index + 1 == names.len() and more == 0 { out += ", or " } else { out += ", " }
    }
    out += names[index]
  }
  if more > 0 { out += f", or one of {more} more that /theme lists" }
  out
}

# The style a slot's parsed colour and attributes paint.
pure slot_style(colors: Map[Str], slot: Str) -> style.Style {
  var fg: Str? = null
  var bg: Str? = null
  if slot + ".fg" in colors { fg = colors[slot + ".fg"] }
  if slot + ".bg" in colors { bg = colors[slot + ".bg"] }
  let bold = (slot + ".bold") in colors
  let italic = (slot + ".italic") in colors
  style.Style(fg: null, bg: null, bold:, faint: false, italic:, underline: false, reverse: false, fg_hex: fg, bg_hex: bg)
}

# The renderer's palette for one loaded theme file over fx's own palette.
pure palette_of(found: Found) -> commands.Palette {
  var result = commands.default_palette()
  let colors = found.colors
  if "statusline.fg" in colors or "statusline.bg" in colors { result = {...result, statusline: slot_style(colors, "statusline")} }
  if "dim.fg" in colors or "dim.bg" in colors {
    let painted = slot_style(colors, "dim")
    result = {...result, dim: painted, tool_detail: painted}
  }
  if "divider.fg" in colors or "divider.bg" in colors { result = {...result, divider: slot_style(colors, "divider")} }
  if "hint.fg" in colors or "hint.bg" in colors { result = {...result, hint: slot_style(colors, "hint")} }
  if "user_card_marker.fg" in colors or "user_card_marker.bg" in colors { result = {...result, marker: slot_style(colors, "user_card_marker")} }
  if "accent.fg" in colors or "accent.bg" in colors {
    result = {...result, accent: slot_style(colors, "accent")}
  } else if "permission_auto.fg" in colors or "permission_auto.bg" in colors {
    result = {...result, accent: slot_style(colors, "permission_auto")}
  }
  if "selected_completion.fg" in colors or "selected_completion.bg" in colors { result = {...result, selected: slot_style(colors, "selected_completion")} }
  if "system_notice_label.fg" in colors or "system_notice_label.bg" in colors { result = {...result, notice_label: slot_style(colors, "system_notice_label")} }
  if "system_notice_text.fg" in colors or "system_notice_text.bg" in colors { result = {...result, notice_text: slot_style(colors, "system_notice_text")} }
  if "warning.fg" in colors or "warning.bg" in colors { result = {...result, warning: slot_style(colors, "warning")} }
  if "green.fg" in colors or "green.bg" in colors { result = {...result, success: slot_style(colors, "green")} }
  if "red.fg" in colors or "red.bg" in colors { result = {...result, failure: slot_style(colors, "red")} }
  {...result, name: found.name}
}

## Resolve `/theme <name>` for a dark terminal whose base palette is fx's own. A profile
## file of that name loads or says why it did not, and a file that is for a light terminal
## is not applied, as FX's `resolveNamed` does for a dark terminal without a sibling file.
export proc resolve(home: Path, name: Str) -> Outcome {
  if name == "off" or name == "fx" { return Palette(commands.palette(name)) }
  return Missing unless valid_name(name) and !reserved(name)
  let found = read_file(home, name)
  if found.problem == "missing" {
    # A name the file lookup did not find falls back to a theme fx ships.
    return Palette(commands.palette(name)) when name in SHIPPED
    return Missing
  }
  if found.problem != null {
    return Broken(problem_text(found.problem ?? "")) when found.problem == "not json"
    return Broken(f"is not a theme fx can read ({found.detail ?? ""})")
  }
  return NotDark when found.light
  Palette(palette_of(found))
}

## Whether `/theme <name>` names one of the reserved or shipped themes or a theme file.
export proc exists(home: Path, name: Str) -> Bool {
  return true when name == "off" or name == "fx" or name in SHIPPED
  return false unless valid_name(name) and !reserved(name)
  for found in files(home) {
    if found.name == name { return true }
  }
  false
}
