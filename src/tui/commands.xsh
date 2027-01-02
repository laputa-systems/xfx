##! FX's slash command catalog, settings rows and theme palettes for the terminal UI.
##!
##! The command rows, categories and descriptions follow FX's
##! `src/builtins/commands.zig` `slash_specs_src` (without the fleet-excluded
##! and experiment-hidden entries) and the settings rows, theme list and
##! palettes follow `settings_catalog.zig`, `themes/catalog.zig` and the
##! shipped `*-dark.json` theme files.
use tui.style

## One visible slash command: its name, description and help category.
export type SlashCommand = {name: Str, description: Str, category: Str, has_args: Bool}

## One settings overlay row: its label, selectable values (empty for free text) and current value.
export type Setting = {label: Str, options: List[Str], value: Str}

## One theme the /theme list offers.
export type Theme = {name: Str, description: Str}

## A theme's colour slots, as styles the renderer uses.
export type Palette = {
  name: Str,
  statusline: style.Style,
  dim: style.Style,
  divider: style.Style,
  hint: style.Style,
  marker: style.Style,
  accent: style.Style,
  selected: style.Style,
  notice_label: style.Style,
  notice_text: style.Style,
  warning: style.Style,
  success: style.Style,
  failure: style.Style,
  tool_detail: style.Style,
}

## The 37 commands the slash menu and /help list, in FX's registry order.
export pure command_list() -> List[SlashCommand] {
  [
    SlashCommand(name: "/help", description: "show available slash commands", category: "General", has_args: false),
    SlashCommand(name: "/clear", description: "start a fresh conversation while keeping managed processes", category: "General", has_args: false),
    SlashCommand(name: "/new", description: "start a fresh session", category: "Session", has_args: false),
    SlashCommand(name: "/reset", description: "reset the current session context", category: "Session", has_args: false),
    SlashCommand(name: "/resume", description: "resume a saved session", category: "Session", has_args: false),
    SlashCommand(name: "/launch", description: "start another fx instance on this host", category: "Session", has_args: true),
    SlashCommand(name: "/close", description: "close the fx instance on screen", category: "Session", has_args: false),
    SlashCommand(name: "/agents", description: "list the open agents and switch to one", category: "Session", has_args: false),
    SlashCommand(name: "/rename", description: "rename the session, or name it again from recent messages", category: "Session", has_args: true),
    SlashCommand(name: "/fork", description: "fork the session as it is, or before a prompt", category: "Session", has_args: false),
    SlashCommand(name: "/provider", description: "choose the model provider and how it signs in", category: "Account", has_args: true),
    SlashCommand(name: "/stats", description: "show terminal rendering counters", category: "Account", has_args: false),
    SlashCommand(name: "/status", description: "show runtime configuration and the session ID", category: "General", has_args: false),
    SlashCommand(name: "/image", description: "attach an image by path", category: "Media", has_args: true),
    SlashCommand(name: "/images", description: "manage pending image attachments", category: "Media", has_args: true),
    SlashCommand(name: "/model", description: "choose what model and reasoning effort to use", category: "Model", has_args: true),
    SlashCommand(name: "/effort", description: "choose the reasoning effort for the current model", category: "Model", has_args: true),
    SlashCommand(name: "/permissions", description: "choose what fx is allowed to do", category: "Security", has_args: true),
    SlashCommand(name: "/allowlist", description: "manage trusted commands, tools, and URLs", category: "Security", has_args: true),
    SlashCommand(name: "/undo", description: "undo the latest tracked file operation", category: "Session", has_args: false),
    SlashCommand(name: "/mcp", description: "manage MCP servers and their logins", category: "Extensions", has_args: true),
    SlashCommand(name: "/hook", description: "list, trust, and test hooks", category: "Extensions", has_args: true),
    SlashCommand(name: "/skills", description: "browse and manage skills", category: "Extensions", has_args: true),
    SlashCommand(name: "/copy", description: "copy the latest reply or a named target from recent replies", category: "Session", has_args: true),
    SlashCommand(name: "/trace", description: "copy a private diagnostic trace as JSONL", category: "Product", has_args: false),
    SlashCommand(name: "/compact", description: "summarize context into a fresh window", category: "Session", has_args: false),
    SlashCommand(name: "/settings", description: "browse and update settings", category: "Appearance", has_args: true),
    SlashCommand(name: "/paste", description: "attach an image from the clipboard when supported", category: "Media", has_args: false),
    SlashCommand(name: "/fast", description: "toggle Fast mode when supported", category: "Model", has_args: true),
    SlashCommand(name: "/statusline", description: "toggle status line segments", category: "Appearance", has_args: true),
    SlashCommand(name: "/sound", description: "toggle sounds and terminal bells", category: "Appearance", has_args: true),
    SlashCommand(name: "/theme", description: "choose the color theme", category: "Appearance", has_args: true),
    SlashCommand(name: "/workspace", description: "manage additional workspace directories", category: "Workspace", has_args: true),
    SlashCommand(name: "/shell", description: "reload shell startup files for commands", category: "Workspace", has_args: true),
    SlashCommand(name: "/trust", description: "trust this folder's hooks and .mcp.json servers, after a list of each", category: "Extensions", has_args: true),
    SlashCommand(name: "/version", description: "show the fx version", category: "General", has_args: false),
    SlashCommand(name: "/quit", description: "exit the interactive shell", category: "General", has_args: false),
  ]
}

## The category tabs of /help, in FX's enum order.
export pure help_categories() -> List[Str] {
  ["General", "Session", "Account", "Model", "Appearance", "Security", "Workspace", "Media", "Agents", "Extensions", "Product"]
}

## Whether the slash completion query matches a command name: "/" matches every
## command and any other query is a case-sensitive subsequence of the name.
export pure matches(name: Str, query: Str) -> Bool {
  let trimmed = query.trim()
  if trimmed.is_empty() or trimmed == "/" { return true }
  let total = name.count_chars()
  let wanted = trimmed.count_chars()
  if wanted > total { return false }
  var at = 0
  for index in range(wanted) {
    let ch = trimmed[index..index + 1]
    var found = false
    loop {
      break when at >= total
      let candidate = name[at..at + 1]
      at += 1
      if candidate == ch or candidate.lower() == ch.lower() {
        found = true
        break
      }
    }
    return false unless found
  }
  true
}

## The commands the slash completion menu lists for one query, in registry order.
export pure completions(query: Str) -> List[SlashCommand] {
  collect {
    for item in command_list() {
      yield item when matches(item.name, query)
    }
  }
}

## The exact command one text names, or null.
export pure lookup(name: Str) -> SlashCommand? {
  for item in command_list() {
    if item.name == name { return item }
  }
  null
}

## Whether a text names a slash command (with or without arguments).
export pure names_command(text: Str) -> Bool {
  let trimmed = text.trim()
  if !trimmed.starts_with("/") { return false }
  let words = trimmed.split(" ")
  lookup(words[0]) != null
}

## The commands of one category in /help, in registry order; an empty string
## (and the index 0 tab) selects all commands grouped by category order.
export pure help_items(category: Str) -> List[SlashCommand] {
  let all = command_list()
  let order = help_categories()
  let wanted = if category == "All" { "" } else { category }
  collect {
    for name in order {
      continue when !wanted.is_empty() and name != wanted
      for item in all {
        yield item when item.category == name
      }
    }
  }
}

## The settings values the /settings overlay shows: the profile's settings as read back
## (`settings_file.Values`) plus the run's model, effort and permission mode.
export type SettingValues = {
  model: Str,
  effort: Str,
  fast_mode: Bool,
  ultrafast_mode: Bool,
  permission_mode: Str,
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
  effort_levels: List[Str],
  fast_supported: Bool,
  ultrafast_supported: Bool,
}

pure on_off(flag: Bool) -> Str {
  if flag { "on" } else { "off" }
}

## The 15 settings rows /settings lists, with the current value of each (`settings_catalog`
## `settingId` rows and value lists).
export pure settings(values: SettingValues) -> List[Setting] {
  # FX's `optionCount`: the effort row offers `default` and the model's levels when the
  # model declares any or a non-default effort is in use; the speed rows offer off/on
  # when the model supports the mode or it is already on (`settings_catalog.zig`).
  let levels = values.effort_levels
  let effort_options: List[Str] = if levels.len() > 0 or values.effort.lower() != "default" { ["default", @levels] } else { [] }
  let fast_options: List[Str] = if values.fast_supported or values.fast_mode { ["off", "on"] } else { [] }
  let ultrafast_options: List[Str] = if values.ultrafast_supported or values.ultrafast_mode { ["off", "on"] } else { [] }
  [
    Setting(label: "Status line context", options: ["off", "on"], value: on_off(values.statusline_context)),
    Setting(label: "Status line session", options: ["off", "on"], value: on_off(values.statusline_session)),
    Setting(label: "Status line workspace", options: ["off", "on"], value: on_off(values.statusline_workspace)),
    Setting(label: "Slash menu categories", options: ["off", "on"], value: on_off(values.slash_menu_categories)),
    Setting(label: "Collapse tool calls", options: ["off", "on"], value: on_off(values.collapse_tool_calls)),
    Setting(label: "Message background", options: ["off", "on"], value: on_off(values.message_background)),
    Setting(label: "Model", options: [], value: values.model),
    Setting(label: "Reasoning effort", options: effort_options, value: values.effort),
    Setting(label: "Fast mode", options: fast_options, value: on_off(values.fast_mode)),
    Setting(label: "Ultrafast mode", options: ultrafast_options, value: on_off(values.ultrafast_mode)),
    Setting(label: "Permission mode", options: ["ask", "auto", "full access"], value: values.permission_mode),
    Setting(label: "Session titles", options: ["off", "on"], value: on_off(values.session_titles)),
    Setting(label: "Sound level", options: ["off", "on", "max"], value: values.sound_level),
    Setting(label: "Prompt history", options: ["off", "on"], value: on_off(values.prompt_history)),
    Setting(label: "Rex session names", options: ["off", "on"], value: on_off(values.rex_session_rename)),
  ]
}

## The /settings category tabs, in FX's enum order.
export pure settings_categories() -> List[Str] {
  ["All", "Interface", "Agent", "Notifications", "Advanced"]
}

## The themes /theme lists, in FX's catalog order.
export pure themes() -> List[Theme] {
  [
    Theme(name: "off", description: "the terminal's own colors"),
    Theme(name: "fx", description: "fx's own colors, the default"),
    Theme(name: "geist", description: "grays and teal, only colors from the Geist palette"),
    Theme(name: "breadbin", description: "light blue and lavender, like an 8-bit home computer"),
    Theme(name: "dotmatrix", description: "olive greens, like a handheld game screen"),
    Theme(name: "beige", description: "cream, brown, and olive, like a beige PC"),
  ]
}

pure slot_hex(colour: Str) -> style.Style {
  style.colour_hex(colour)
}

pure slot_bold(colour: Str) -> style.Style {
  style.bolded(style.colour_hex(colour))
}

pure slot_indices(fg: Int, bold: Bool = false) -> style.Style {
  let base = style.colour(fg)
  return style.bolded(base) when bold
  base
}

pure shipped(name: Str, statusline: Str, dim: Str, divider: Str, hint: Str, marker: Str, selected: Str, auto: Str, notice_label: Str, notice_text: Str, warning: Str, green: Str, red: Str) -> Palette {
  Palette(
    name: name,
    statusline: slot_hex(statusline),
    dim: slot_hex(dim),
    divider: slot_hex(divider),
    hint: slot_hex(hint),
    marker: slot_hex(marker),
    accent: slot_hex(auto),
    selected: slot_bold(selected),
    notice_label: slot_bold(notice_label),
    notice_text: slot_hex(notice_text),
    warning: slot_hex(warning),
    success: slot_hex(green),
    failure: slot_hex(red),
    tool_detail: slot_hex(dim),
  )
}

## The colour palette for a theme name; unknown names keep fx's own colours.
export pure palette(name: Str) -> Palette {
  return shipped("geist", "#a1a1a1", "#a1a1a1", "#878787", "#ededed", "#0ac7b4", "#0ac7b4", "#0ac7b4", "#0ac7b4", "#ededed", "#f2a20d", "#62c073", "#ff6166") when name == "geist"
  return shipped("breadbin", "#acacac", "#a5a5a5", "#828296", "#d8d7e6", "#b9b8fe", "#b9b8fe", "#b9b8fe", "#b9b8fe", "#d8d7e6", "#e8cc6a", "#8df695", "#fc9288") when name == "breadbin"
  return shipped("dotmatrix", "#a9af9b", "#9fa692", "#748373", "#d6dacc", "#a9cb2d", "#a9cb2d", "#a9cb2d", "#a9cb2d", "#d6dacc", "#f2cc60", "#8df695", "#fc9288") when name == "dotmatrix"
  return shipped("beige", "#bab09c", "#ada490", "#8b836f", "#ddd7c9", "#fca67a", "#fca67a", "#fca67a", "#fca67a", "#ddd7c9", "#f2cc60", "#8df695", "#fc9288") when name == "beige"
  return off_palette() when name == "off"
  default_palette()
}

## `off`: the terminal's own colours.
export pure off_palette() -> Palette {
  Palette(
    name: "off",
    statusline: style.plain(),
    dim: style.plain(),
    divider: style.plain(),
    hint: style.plain(),
    marker: style.plain(),
    accent: style.plain(),
    selected: style.strong(),
    notice_label: style.strong(),
    notice_text: style.plain(),
    warning: style.plain(),
    success: style.plain(),
    failure: style.plain(),
    tool_detail: style.plain(),
  )
}

## fx's own palette (`fx`, the default): the fx_dark slot colours.
export pure default_palette() -> Palette {
  Palette(
    name: "fx",
    statusline: slot_indices(245),
    dim: slot_indices(245),
    divider: slot_indices(240),
    hint: slot_indices(255),
    marker: slot_indices(255),
    accent: slot_indices(252),
    selected: slot_indices(255, bold: true),
    notice_label: slot_indices(255, bold: true),
    notice_text: slot_indices(250),
    warning: slot_indices(252),
    success: slot_indices(252),
    failure: slot_indices(252),
    tool_detail: slot_indices(245),
  )
}

## What one submitted composer line asks the terminal UI to do.
export enum Action {
  HelpMenu,
  SettingsMenu,
  ModelPicker,
  EffortCommand(Str),
  FastCommand(Str),
  ThemeArgList,
  PickTheme(Str),
  AgentsMenu,
  SkillsMenu,
  McpPanel,
  PermissionsAction,
  StatusPanel,
  ResumeSession(Str),
  ForkMenu,
  CompactRun(Str),
  NewSession,
  RenameSession(Str),
  QuitApp,
  VersionInfo,
  ClearScreen,
  ResetContext,
  SessionList,
  UnsupportedCommand(Str),
  UnknownCommand,
  PlainPrompt,
}

## Classify one submitted line: a slash command with its argument, or a plain prompt.
export pure action(text: Str) -> Action {
  let trimmed = text.trim()
  return PlainPrompt unless trimmed.starts_with("/")
  let words = trimmed.split(" ")
  let name = words[0]
  let rest = if words.len() > 1 { words[1..words.len()].join(" ").trim() } else { "" }
  if name == "/sessions" { return SessionList }
  match name {
    "/help" => HelpMenu
    "/settings" => SettingsMenu
    "/model" => ModelPicker
    "/effort" => EffortCommand(rest)
    "/fast" => FastCommand(rest)
    "/theme" => if rest.is_empty() { ThemeArgList } else { PickTheme(rest) }
    "/agents" => AgentsMenu
    "/skills" => SkillsMenu
    "/mcp" => McpPanel
    "/permissions" => PermissionsAction
    "/status" => StatusPanel
    "/resume" => ResumeSession(rest)
    "/fork" => ForkMenu
    "/compact" => CompactRun(rest)
    "/new" => NewSession
    "/rename" => RenameSession(rest)
    "/quit" => QuitApp
    "/exit" => QuitApp
    "/version" => VersionInfo
    "/clear" => ClearScreen
    "/reset" => ResetContext
    else => if lookup(name) == null { UnknownCommand } else { UnsupportedCommand(name) }
  }
}

## The /theme list row that names a theme; an unknown name selects fx's own colours.
export pure theme_row(items: List[Theme], name: Str) -> Int {
  for index in range(items.len()) {
    if items[index].name == name { return index }
  }
  1
}

## The /theme list row the first theme whose name or description contains the query.
export pure theme_match(items: List[Theme], query: Str) -> Int {
  let lowered = query.trim().lower()
  for index in range(items.len()) {
    if lowered.is_empty() or lowered in items[index].name.lower() or lowered in items[index].description.lower() { return index }
  }
  -1
}
