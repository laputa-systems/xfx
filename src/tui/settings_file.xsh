##! Read and update the profile `settings.json` for the terminal UI's pickers and toggles.
##!
##! FX applies each choice the TUI saves as one typed patch to its settings store
##! (`src/core/config/settings_store.zig` `applyUserPatchToRoot`), which re-reads
##! `settings.json`, changes only the patched keys and atomically replaces the file; keys
##! it does not know stay as they were. This module does the same for the keys the /model
##! picker, the /settings rows, the /theme command and the permission switches change, with
##! FX's fresh-profile defaults for reading them back.

use fs
use json

## One key to change: its path under the settings root (object keys) and its new value.
export type Change = {path: List[Any], value: Any}

## The settings the terminal UI reads back, with FX's fresh-profile defaults.
export type Values = {
  provider: Str,
  models: Map[Str],
  statusline_context: Bool,
  statusline_session: Bool,
  statusline_workspace: Bool,
  slash_menu_categories: Bool,
  collapse_tool_calls: Bool,
  message_background: Bool,
  session_titles: Bool,
  prompt_history: Bool,
  rex_session_rename: Bool,
  sound_level: Str,
  fast_mode: Bool,
  ultrafast_mode: Bool,
  effort: Str?,
  permission_mode: Str?,
  theme: Str?,
  status_line: Map[Str],
}

const MAX_BYTES = 65536

# The decoded settings root; an absent file reads as an empty object, as FX's store does.
# A file that exists but cannot be read whole (too large, not a regular file, unreadable)
# fails the load instead of being treated as absent, so an update never overwrites it.
proc root_of(home: Path) -> Result[Any, Error] {
  let root = fs.open_root(home)?
  let present = root.exists(p"settings.json")?
  return Ok(json.decode("{}")?) unless present
  let snapshot = root.read_regular(p"settings.json", max_bytes: MAX_BYTES)?
  let text = snapshot.data.utf8() ?? { |_| fail "settings.json is not UTF-8" }
  let decoded = json.decode(text) ?? { |_| fail "settings.json is not valid JSON" }
  match decoded.require(Map[Any]) {
    Ok(_) => ()
    Err(_) => { fail "settings.json is not an object" }
  }
  Ok(decoded)
}

## One value at `path`, or `fallback` when the path is absent or of another type.
export pure value_at(root: Any, path: List[Any], fallback: Any) -> Any {
  return json.get(root, path, fallback)
}

## The boolean at `path`, or `fallback` when it is absent or not a boolean.
export pure bool_at(root: Any, path: List[Any], fallback: Bool) -> Bool {
  let found = json.get(root, path, fallback)
  if let Ok(flag) = found.require(Bool) { flag } else { fallback }
}

## The string at `path`, or `fallback` when it is absent or not a string.
export pure str_at(root: Any, path: List[Any], fallback: Str) -> Str {
  let found = json.get(root, path, fallback)
  if let Ok(text) = found.require(Str) { text } else { fallback }
}

## The value at `path` with `replacement` set, creating missing intermediate objects.
export proc set_path(value: Any, path: List[Any], replacement: Any) -> Result[Any, Error] {
  if path.is_empty() { return Ok(replacement) }
  var fields = value.require(Map[Any]) ?? { |_| fail "settings value is not an object" }
  let key = path[0]
  guard key is Str else { fail "settings path key is not a string" }
  let rest = path[1..]
  if rest.is_empty() {
    fields[key] = replacement
  } else {
    let child = fields.get(key) ?? null
    var updated: Any = {}
    if child is Map[Any] { updated = set_path(child, rest, replacement)? } else { updated = set_path({}, rest, replacement)? }
    fields[key] = updated
  }
  Ok(fields)
}

## Apply every change to the profile's settings and atomically replace `settings.json`.
## Unrelated and unknown keys keep their values; the file stays one valid JSON object.
export proc update(home: Path, changes: List[Change]) -> Result[Unit, Error] {
  return Ok(()) when changes.is_empty()
  var value = root_of(home)?
  for change in changes {
    value = set_path(value, change.path, change.value)?
  }
  let text = json.encode(value)? + "\n"
  let root = fs.open_root(home)?
  root.write_atomic(p"settings.json", text, mode: 0o600, replace: "regular_or_absent")
}

## Save one string setting.
export proc set_str(home: Path, path: List[Any], value: Str) -> Result[Unit, Error] {
  update(home, [Change(path:, value: value)])
}

## Save one boolean setting.
export proc set_bool(home: Path, path: List[Any], value: Bool) -> Result[Unit, Error] {
  update(home, [Change(path:, value: value)])
}

## Save the model picker's choice as FX does: the provider's model under `models` and the
## provider itself, in one atomic write.
export proc set_model(home: Path, provider: Str, model: Str) -> Result[Unit, Error] {
  update(home, [Change(path: ["models", provider], value: model), Change(path: ["provider"], value: provider)])
}

## Save FX's sound level as its three `sound` switches (`applySoundLevelNow`).
export proc set_sound_level(home: Path, level: Str) -> Result[Unit, Error] {
  let on = level != "off"
  let max = level == "max"
  update(home, [
    Change(path: ["sound", "turn_end"], value: on),
    Change(path: ["sound", "attention_required"], value: on),
    Change(path: ["sound", "max"], value: max),
  ])
}

## Cycle FX's sound level options `off`, `on`, `max`; an unknown level starts from `off`.
export pure cycle_sound(current: Str, delta: Int) -> Str {
  let options = ["off", "on", "max"]
  var index = 0
  for i in range(options.len()) {
    if options[i] == current { index = i }
  }
  var next = index + delta
  while next < 0 { next += options.len() }
  while next >= options.len() { next -= options.len() }
  options[next]
}

## Save a model pick, or a speed change, as FX's `finishPickerChoiceFrom` and `/fast` do in
## one patch: the provider's model under `models` and the provider itself, the chosen
## `effort` (null to leave it as it is), `fast_mode` and `ultrafast_mode`, and FX's
## `fast_mode_model_bound` (a patch that names the model and fast mode binds them).
export proc set_model_pick(home: Path, provider: Str, model: Str, effort: Str?, fast_mode: Bool, ultrafast_mode: Bool) -> Result[Unit, Error] {
  var changes: List[Change] = [
    Change(path: ["models", provider], value: model),
    Change(path: ["provider"], value: provider),
    Change(path: ["fast_mode"], value: fast_mode),
    Change(path: ["ultrafast_mode"], value: ultrafast_mode),
    Change(path: ["fast_mode_model_bound"], value: true),
  ]
  if let chosen = effort {
    changes += [Change(path: ["effort"], value: chosen)]
  }
  update(home, changes)
}

## Save the reasoning effort setting (`auto` for the model's default, else the level name),
## as FX's `putString(..., "effort", value.label())` writes it.
export proc set_effort(home: Path, value: Str) -> Result[Unit, Error] {
  set_str(home, ["effort"], value)
}

## Save the permission mode; full access also records FX's `yolo_acknowledged`.
export proc set_permission_mode(home: Path, mode: Str) -> Result[Unit, Error] {
  var changes: List[Change] = [Change(path: ["permission_mode"], value: mode)]
  if mode == "full-access" or mode == "yolo" {
    changes += [Change(path: ["yolo_acknowledged"], value: true)]
  }
  update(home, changes)
}

# FX's sound level from the three `sound` switches (`settings_catalog.notificationLevel`).
pure sound_level(root: Any) -> Str {
  let turn_end = bool_at(root, ["sound", "turn_end"], false)
  let attention = bool_at(root, ["sound", "attention_required"], false)
  return "off" when !turn_end and !attention
  return (if bool_at(root, ["sound", "max"], false) { "max" } else { "on" }) when turn_end and attention
  "custom"
}

## Read the TUI-visible settings from the profile's `settings.json`, with FX's defaults.
export proc load(home: Path) -> Values {
  let fallback = Values(
    provider: "", models: {},
    statusline_context: true, statusline_session: false, statusline_workspace: false,
    slash_menu_categories: true, collapse_tool_calls: false, message_background: false,
    session_titles: true, prompt_history: true, rex_session_rename: true,
    sound_level: "off", fast_mode: false, ultrafast_mode: false, effort: null, permission_mode: null, theme: null, status_line: {},
  )
  let root = root_of(home) ?? { |_| return fallback }
  var models: Map[Str] = {}
  if let Ok(configured) = (json.get(root, ["models"]) ?? null).require(Map[Any]) {
    for {key, value} in configured {
      if let Ok(text) = value.require(Str) { models[key] = text }
    }
  }
  var status_line: Map[Str] = {}
  if let Ok(group) = (json.get(root, ["status_line"]) ?? null).require(Map[Any]) {
    for {key, value} in group {
      if let Ok(flag) = value.require(Bool) { status_line[key] = if flag { "on" } else { "off" } }
    }
  }
  let effort = json.get(root, ["effort"], null)
  let permission = json.get(root, ["permission_mode"], null)
  let theme = json.get(root, ["theme"], null)
  Values(
    provider: str_at(root, ["provider"], ""),
    models:,
    statusline_context: bool_at(root, ["status_line", "context"], true),
    statusline_session: bool_at(root, ["status_line", "session"], false),
    statusline_workspace: bool_at(root, ["status_line", "workspace"], false),
    slash_menu_categories: bool_at(root, ["slash_menu_categories"], true),
    collapse_tool_calls: bool_at(root, ["collapse_tool_calls"], false),
    message_background: bool_at(root, ["message_background"], false),
    session_titles: bool_at(root, ["session_titles"], true),
    prompt_history: bool_at(root, ["prompt_history", "enabled"], true),
    rex_session_rename: bool_at(root, ["rex_session_rename"], true),
    sound_level: sound_level(root),
    fast_mode: bool_at(root, ["fast_mode"], false),
    ultrafast_mode: bool_at(root, ["ultrafast_mode"], false),
    effort: if effort is Str { if let Ok(text) = effort.require(Str) { text } else { null } } else { null },
    permission_mode: if permission is Str { if let Ok(text) = permission.require(Str) { text } else { null } } else { null },
    theme: if theme is Str { if let Ok(text) = theme.require(Str) { text } else { null } } else { null },
    status_line:,
  )
}

# Names in ascending case-insensitive order, as FX's catalog sorts theme names.
pure sorted_names(names: List[Str]) -> List[Str] {
  var out: List[Str] = []
  for name in names {
    var at = out.len()
    for index in range(out.len()) {
      if name.lower() < out[index].lower() {
        at = index
        break
      }
    }
    out = [@out[0..at], name, @out[at..out.len()]]
  }
  out
}

## Every model the profile knows for `provider`: the configured model first, then the other
## model ids the connection's `model_metadata` declares, sorted. The /model picker lists
## these rows where FX lists its provider catalog's models.
export proc models_for(home: Path, provider: Str, configured: Str) -> List[Str] {
  var out: List[Str] = [configured]
  let root = root_of(home) ?? { |_| return out }
  let metadata = json.get(root, ["providers", provider, "model_metadata"]) ?? null
  if let Ok(fields) = metadata.require(Map[Any]) {
    var others: List[Str] = []
    for {key, value} in fields {
      let _ = value
      if key != configured and !(key in others) { others += [key] }
    }
    for name in sorted_names(others) { out += [name] }
  }
  out
}

## The context window `model_metadata` gives `model` on `provider`, or null when it has none.
export proc context_window(home: Path, provider: Str, model: Str) -> Int? {
  let root = root_of(home) ?? { |_| return null }
  let value = json.get(root, ["providers", provider, "model_metadata", model, "context_window"]) ?? null
  if let Ok(window) = value.require(Int) {
    if window >= 1 { return window }
  }
  null
}
