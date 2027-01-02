##! Interactive terminal session over the shared turn runtime.

use bytes
use composition.context
use config.identity
use json
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use session.child
use session.compact
use session.store
use skills.load as skills
use time
use tui
use tui.catalog
use tui.commands as tui_commands
use tui.editor
use tui.fixtures as tui_fixtures
use tui.input
use tui.overlay
use tui.panels
use tui.screen
use tui.sessions
use tui.settings_file as settings_file
use tui.story
use tui.term
use tui.themes as tui_themes
use tui.title as tui_title
use tui.view
use tui.workspace as workspace_id
use turn.runtime
use unix

const POLL_MS = 25
# FX's armed-interrupt window (`gesture_state.escape_interrupt_window_ms`).
const INTERRUPT_WINDOW_NS = 1000000000

type EventBatch = {events: List[Map[Any]], seen: Int}
type CompactionWork = {session: Str, workspace: Str, instructions: Str, model: Str}
type TitleWork = {session: Str, workspace: Str, prompt: Str, model: Str}
type Resumed = {session: Str, entries: List[screen.Entry], inputs: Int, outputs: Int, title: Str, turns: Int, rules: List[Str]}

enum PermissionsCommand {
  Show,
  Set(pmode.Mode),
  Reset,
  Usage,
}

enum Work {
  Poll(input.Incomplete),
  Turn(identity.Ask, Path),
  Compact(CompactionWork),
  Title(TitleWork),
}

enum Done {
  Ticked(List[input.Key], input.Incomplete, Bool, term.Size),
  Turned(runtime.Outcome),
  TurnFailed(Str),
  Compacted(compact.Outcome),
  CompactFailed(Str),
  Titled(Str, tui_title.Outcome),
  TitleSkipped,
}

proc field_text(fields: Map[Any], key: Str) -> Str {
  let value = fields.get(key) ?? null
  if let Ok(text) = value.require(Str) { text } else { "" }
}

proc field_int(fields: Map[Any], key: Str) -> Int {
  let value = fields.get(key) ?? null
  if let Ok(found) = value.require(Int) { found } else { 0 }
}

proc clip_text(text: Str, limit: Int) -> Str {
  let safe = tui.safe_single_line(text)
  return safe when safe.count_chars() <= limit
  safe[0..limit] + "..."
}

# Fold one turn-contract event written by the turn runtime.
proc fold(current: screen.Screen, event: Map[Any]) -> screen.Screen {
  let kind = field_text(event, "kind")
  if kind == "step" {
    return screen.apply(current, .StepDone(field_text(event, "text"), field_int(event, "outputs")))
  }
  if kind == "tool_start" {
    let name = field_text(event, "name")
    if name == "ask_user_question" { return current }
    var arguments: Map[Any] = {}
    if let Ok(found) = (event.get("arguments") ?? null).require(Map[Any]) { arguments = found }
    return screen.apply(current, .ToolBegan(field_text(event, "call_id"), name, arguments))
  }
  if kind == "tool_end" {
    let name = field_text(event, "name")
    if name == "ask_user_question" { return current }
    return screen.apply(current, .ToolEnded(field_text(event, "call_id"), field_text(event, "status"), clip_text(field_text(event, "text"), 400)))
  }
  if kind == "compacted" {
    let raw = event.get("count") ?? null
    let count = if let Ok(found) = raw.require(Int) { found } else { 0 }
    let message = if count == 1 { "compacted 1 message into a summary; conversation continues" } else { f"compacted {count} messages into a summary; conversation continues" }
    return screen.apply(current, .ShowNotice(message))
  }
  current
}

# Fold one provider progress record written by the stream decoder, retry schedule or rejection path.
proc fold_progress(current: screen.Screen, event: Map[Any]) -> screen.Screen {
  let op = field_text(event, "op")
  if op == "start" {
    return screen.apply(current, .StreamStart)
  }
  if op == "delta" {
    return screen.apply(current, .Delta(field_text(event, "text")))
  }
  if op == "retry" {
    let seconds = field_int(event, "seconds")
    let attempt = field_int(event, "try")
    return screen.apply(current, .RetryRow(f"{field_text(event, "label")} · retrying in {seconds}s (try {attempt})"))
  }
  if op == "reject" {
    return screen.apply(current, .RejectedBody(field_text(event, "body")))
  }
  current
}

# Fold one record of the turn's event stream: provider progress carries `op`, turn events `kind`.
proc fold_record(current: screen.Screen, event: Map[Any]) -> screen.Screen {
  if "op" in event {
    return fold_progress(current, event)
  }
  fold(current, event)
}

proc stop_of(stop: runtime.Stop) -> screen.Stop {
  match stop {
    runtime.EndTurn => screen.EndTurn
    runtime.Cancelled => screen.Cancelled
    runtime.Refused => screen.Refused
    runtime.MaxTurnRequests => screen.MaxTurnRequests
    runtime.MaxTokens => screen.MaxTokens
    runtime.StoppedOn => screen.StoppedOn
  }
}

# Read complete JSON lines appended after `seen`; a partially written final line stays for later.
proc new_events(path: Path, seen: Int) -> EventBatch {
  let raw = if let Ok(text) = path.read_text() { text } else { "" }
  var lines = raw.split("\n")
  if !raw.ends_with("\n") and !lines.is_empty() {
    lines = lines[0..lines.len() - 1]
  }
  var count = 0
  let events = collect {
    for line in lines {
      continue when line.is_empty()
      count += 1
      continue when count <= seen
      if let Ok(value) = json.decode(line) {
        if let Ok(fields) = value.require(Map[Any]) {
          yield fields
        }
      }
    }
  }
  EventBatch(events:, seen: count)
}

proc make_ask(cfg: identity.AcpConfig, workspace: Str, id: Str, text: Str, system: Str, mode: pmode.Mode, effort: identity.Effort, fast_mode: Bool, ultrafast_mode: Bool) -> Result[identity.Ask, Error] {
  let policy = cfg.permission
  var rules = permission.decode(policy.get("read") ?? "deny")
  var tools = cfg.tools
  if mode == .FullAccess {
    rules = permission.Scope(true, [])
    tools = identity.TOOLS
  } else if "ask_user_question" not in tools {
    tools = [@tools, "ask_user_question"]
  }
  Ok(identity.Ask(
    home: cfg.home, provider: cfg.provider, route: cfg.route, url: cfg.url, model: cfg.model, effort:,
    prompt: text, mode: .Interactive, resume: id, save: true, steps: cfg.steps, timeout: cfg.deadline_ms * 1ms, timeout_ms: cfg.deadline_ms,
    rules:, policy:, permission_mode: mode, workspace:, mcp_limit: cfg.mcp_limit, system:, tools:, auth_path: cfg.auth_path,
    subagent: cfg.subagent, compaction: cfg.compaction, fast_mode:, ultrafast_mode:,
  ))
}

proc explicit_prompt(listing: skills.Listing, text: Str) -> Result[Str, Error] {
  guard text.starts_with("/") else { return Ok(text) }
  let words = text.split(" ")
  let first = words[0]
  let name = first[1..first.count_chars()]
  guard let found = skills.find(listing, name) else { return Ok(text) }
  let rest = words[1..words.len()].join(" ")
  skills.invocation_prompt(found, rest)
}

proc permissions_command(text: Str) -> PermissionsCommand? {
  return Show when text == "/permissions"
  return null unless text.starts_with("/permissions ")
  let rest = text[13..text.count_chars()].trim()
  return Reset when rest == "reset"
  if let found = pmode.mode_of(rest) { return Set(found) }
  Usage
}

proc permissions_summary(mode: pmode.Mode, policy: Map[Any]) -> Str {
  let rules = json.encode(policy) ?? "{}"
  f"permissions: {pmode.mode_label(mode)}\npermission rules: {rules}\nusage: /permissions [ask|auto|full-access|reset]"
}

proc pending_signals() -> List[Str] {
  if let Ok(found) = unix.take_signals() { found } else { [] }
}

# What the session's model controls hold: the provider catalog, the chosen model, the
# saved effort wish (empty for the model's own default) and the speed modes.
type ModelState = {
  catalog: catalog.Catalog,
  route: Str,
  model: Str,
  wish: Str,
  fast_mode: Bool,
  ultrafast_mode: Bool,
  context_window: Int?,
}

# The catalog entries the profile's `model_metadata` declares, in settings order: the
# starting catalog the provider's own list is merged into.
proc declared_models(cfg: identity.AcpConfig) -> List[catalog.Model] {
  [catalog.Model(id: meta.id, levels: meta.levels, fast: false, ultrafast: false, context_window: meta.context_window) for meta in cfg.model_metadata]
}

# Whether the terminal takes truecolor, as FX's `truecolorSupportedForValues` decides it:
# COLORTERM names it, and TERM_PROGRAM=Apple_Terminal does not.
proc terminal_truecolor() -> Bool {
  let colorterm = (e"COLORTERM" ?? "").lower()
  if "truecolor" in colorterm or "24bit" in colorterm { return true }
  return false when (e"TERM_PROGRAM" ?? "") == "Apple_Terminal"
  true
}

# The context window `id` has in the catalog, else `fallback`.
proc window_for(cat: catalog.Catalog, id: Str, fallback: Int?) -> Int? {
  let found = catalog.model_for(cat, id).context_window
  return found when found != null
  fallback
}

# The row the /model picker starts on: the current model's row, else 0 (FX's
# `picker_columns.highlightRow` with the model in use).
proc model_row(models: List[Str], id: Str) -> Int {
  for index in range(models.len()) {
    if models[index] == id { return index }
  }
  0
}

# The label the statusline and the settings row show for a model's effort: the level the
# model runs at (`effectiveEffort`), or `default`.
proc effort_label_of(cat: catalog.Catalog, model: Str, wish: Str) -> Str {
  let info = catalog.model_for(cat, model)
  return "default" when info.levels.is_empty()
  catalog.effort_label(info.levels, wish)
}

# The effort a turn's request carries. A model that declares levels runs at the level
# `effectiveEffort` fits the wish to (or `auto`, no effort). A model that declares none
# sends no effort on the gateway route, as FX's `resolveProviderOptionsForCapabilities`
# does; XFX's own chat-completions routes keep sending the saved level, and `auto` for
# XFX's `low` default.
proc turn_effort(route: Str, cat: catalog.Catalog, model: Str, wish: Str) -> identity.Effort {
  let info = catalog.model_for(cat, model)
  if !info.levels.is_empty() {
    let label = catalog.effort_label(info.levels, wish)
    return identity.Auto when label == "default"
    if let Ok(found) = identity.effort_of_any(label) { return found }
    return identity.Auto
  }
  return identity.Auto when route == "gateway" or catalog.is_default(wish)
  if let Ok(found) = identity.effort_of_any(wish) { return found }
  identity.Auto
}

# The statusline and the settings overlay show the picked model and the highlighted level
# while the /model picker's inline columns are open (FX's picker previews).
proc preview_level(levels: List[Str], rows: List[Str], selected: Int) -> Str {
  return "default" when rows.is_empty()
  let row = rows[selected % rows.len()]
  catalog.effort_choice(levels, row)
}

proc chrome_now(cfg: identity.AcpConfig, mode: pmode.Mode, theme: Str, palette: tui_commands.Palette, workspace: Str, ms: ModelState, settings: settings_file.Values, session_title: Str, branch: Str, ov: overlay.State, panel_ctx: overlay.Context) -> view.Chrome {
  var shown_model = ms.model
  var shown_window = ms.context_window
  var info = catalog.model_for(ms.catalog, ms.model)
  var shown_effort = catalog.effort_label(info.levels, ms.wish)
  var shown_fast = catalog.fast_mark(info, ms.fast_mode)
  var shown_ultrafast = catalog.ultrafast_mark(ms.route, info, ms.ultrafast_mode)
  if ov.surface is overlay.ModelEffort or ov.surface is overlay.ModelSpeed {
    shown_model = panel_ctx.picker_model
    shown_window = window_for(ms.catalog, shown_model, null)
    info = catalog.model_for(ms.catalog, shown_model)
    if ov.surface is overlay.ModelEffort {
      let rows = overlay.filter_rows(catalog.effort_rows(info.levels), ov.query)
      shown_effort = preview_level(info.levels, rows, ov.selected)
      shown_fast = catalog.fast_mark(info, ms.fast_mode)
      shown_ultrafast = catalog.ultrafast_mark(ms.route, info, ms.ultrafast_mode)
    } else {
      shown_effort = catalog.effort_label(info.levels, panel_ctx.picker_effort)
      let rows = overlay.filter_rows(panel_ctx.picker_speeds, ov.query)
      let row = if rows.is_empty() { "normal" } else { rows[ov.selected % rows.len()] }
      shown_fast = catalog.intrinsic_fast(info.id) or (info.fast and row == "fast")
      shown_ultrafast = row == "ultrafast" and catalog.ultra_supported(ms.route, info)
    }
  }
  var effort: Str? = null
  if shown_effort != "default" and !shown_effort.is_empty() { effort = shown_effort }
  view.Chrome(
    mode:, model: shown_model, context_window: shown_window, effort:, theme:, workspace:,
    statusline_context: settings.statusline_context, statusline_session: settings.statusline_session,
    statusline_workspace: settings.statusline_workspace, session_title:, git_branch: branch,
    theme_palette: palette, collapse_tool_calls: settings.collapse_tool_calls,
    message_background: settings.message_background,
    fast_indicator: shown_fast, ultrafast_indicator: shown_ultrafast, truecolor: terminal_truecolor(),
  )
}

# The /settings overlay's 15 rows from the profile settings and the run's model, effort,
# model capabilities and permission mode.
proc setting_rows(settings: settings_file.Values, model: Str, effort: Str, levels: List[Str], fast_supported: Bool, ultrafast_supported: Bool, fast_mode: Bool, ultrafast_mode: Bool, mode: pmode.Mode) -> List[tui_commands.Setting] {
  tui_commands.settings(tui_commands.SettingValues(
    model:, effort:, fast_mode:, ultrafast_mode:, permission_mode: pmode.mode_label(mode),
    statusline_context: settings.statusline_context, statusline_session: settings.statusline_session,
    statusline_workspace: settings.statusline_workspace, slash_menu_categories: settings.slash_menu_categories,
    collapse_tool_calls: settings.collapse_tool_calls, message_background: settings.message_background,
    session_titles: settings.session_titles, prompt_history: settings.prompt_history,
    rex_session_rename: settings.rex_session_rename, sound_level: settings.sound_level,
    effort_levels: levels, fast_supported:, ultrafast_supported:,
  ))
}

# Refresh the overlay context's derived panels after a setting, model, effort, speed, theme
# or mode change: the catalog-derived capability fields, the settings rows and the models.
proc refresh_panel(panel_ctx: overlay.Context, settings: settings_file.Values, cat: catalog.Catalog, route: Str, model: Str, wish: Str, fast_mode: Bool, ultrafast_mode: Bool, context_window: Int?, mode: pmode.Mode, theme: Str, themes: List[tui_commands.Theme]) -> overlay.Context {
  let info = catalog.model_for(cat, model)
  let ultra = catalog.ultra_supported(route, info)
  let label = catalog.effort_label(info.levels, wish)
  {...panel_ctx,
    model: model, mode_label: pmode.mode_label(mode), theme: theme, themes: themes,
    models: catalog.model_ids(cat), catalog_note: cat.note,
    effort_levels: info.levels, effort_wish: wish, fast_supported: info.fast, ultrafast_supported: ultra,
    settings: setting_rows(settings, model, label, info.levels, info.fast, ultra, fast_mode, ultrafast_mode, mode),
    slash_categories: settings.slash_menu_categories,
  }
}

# What `/theme <name>` does: the theme and palette to apply, or the wording FX prints when
# the theme is missing, broken or for a light terminal (FX's `handleThemeCommand`).
type ThemeResult = {theme: Str, palette: tui_commands.Palette, notice: Str, failure: Str}

proc resolve_theme(cfg: identity.AcpConfig, name: Str, current: Str, current_palette: tui_commands.Palette) -> ThemeResult {
  match tui_themes.resolve(cfg.settings_home, name) {
    tui_themes.Palette(found) => ThemeResult(theme: name, palette: found, notice: f"theme: {name}", failure: "")
    tui_themes.Missing => ThemeResult(theme: current, palette: current_palette, notice: "", failure: f"no theme named {name}; choose {tui_themes.choices_text(cfg.settings_home)}")
    tui_themes.Broken(reason) => ThemeResult(theme: current, palette: current_palette, notice: "", failure: f"{tui_themes.display_path(cfg.settings_home, name)} {reason}, so fx keeps {current} · fix the file, or pick another with /theme")
    tui_themes.NotDark => ThemeResult(theme: current, palette: current_palette, notice: "", failure: f"{name} · not a dark theme, so fx shows its own colors in this dark terminal")
  }
}

# The screen of a just-forked session: the fork's restored transcript, then FX's notice
# `» session forked: <title>` and the raw lines naming the resume command for the source.
proc forked_screen(entries: List[screen.Entry], inputs: Int, outputs: Int, title: Str, source_id: Str) -> screen.Screen {
  var rows = entries
  rows += [screen.SystemLine("session forked", title)]
  rows += [screen.RawLine(f"Resume the original session with:\nfx --resume {source_id}")]
  screen.restore(rows, screen.Usage(inputs:, outputs:, context: 0))
}

# What the TUI replaces when it switches to a fork: the fork's session id and title, its
# screen with the fork notice, the composer (the fork point's prompt put back) and its turns.
type ForkSwitch = {session: Str, title: Str, screen: screen.Screen, composer: input.Composer, turns: Int}

# Fork the session on screen at the `/fork` row `at` (the committed turns kept): `store.fork`
# writes the fork under a fresh id and records the origin it is pinned to, and `bring` copies
# the source's subagents at the fork point into the fork (`child.fork_children`). A child copy
# that fails leaves the fork without its copies and says so on the fork's screen.
proc fork_session(cfg: identity.AcpConfig, workspace: Str, model: Str, source_id: Str, base_title: Str, at: Int, prompts: List[Str], composer: input.Composer, bring: Bool) -> Result[ForkSwitch, Error] {
  let fresh = match random.secure_bytes(16) {
    Ok(picked) => picked.hex()
    Err(_) => ""
  }
  fail "unable to allocate a session id" if fresh.is_empty()
  let source_store = store.Store(home: cfg.home, id: source_id, workspace:, provider: cfg.provider, model:)
  let forked = store.fork(cfg.home, source_store, at, fresh, base_title, model)?
  var warning = ""
  if bring {
    match child.fork_children(cfg.home, source_id, fresh, forked.cut_ts) {
      Ok(_) => {}
      Err(cause) => { warning = f"Unable to bring the subagents into the fork: {clip_text(cause.message, 120)}" }
    }
  }
  let title = store.fork_title(base_title)
  let fork_store = store.Store(home: cfg.home, id: fresh, workspace:, provider: cfg.provider, model:)
  let totals = store.totals(fork_store) ?? { |_| store.Totals(inputs: 0, outputs: 0) }
  var view = forked_screen(restored_entries(cfg.home, fresh, []), totals.inputs, totals.outputs, title, source_id)
  if !warning.is_empty() { view = screen.apply(view, .ShowSystem("session", warning)) }
  let next_composer = if at < prompts.len() { input.replace(composer, prompts[at]) } else { composer }
  Ok(ForkSwitch(session: fresh, title:, screen: view, composer: next_composer, turns: committed_turns(cfg.home, fresh)))
}

# The /status Auth row: the auth kind the profile's route uses.
proc auth_label(cfg: identity.AcpConfig) -> Str {
  if cfg.auth_path != null { return "credential" }
  return "broker" when cfg.route is identity.Stencil
  "none"
}

# The overlay state after one composer edit: a slash prefix opens the completion menu,
# a /theme argument opens the theme list, anything else closes it.
proc completion_state(text: Str, theme: Str, themes: List[tui_commands.Theme]) -> overlay.State {
  let trimmed = text.trim()
  if !trimmed.starts_with("/") or "\n" in trimmed { return overlay.State() }
  let words = trimmed.split(" ")
  let first = words[0]
  if words.len() > 1 {
    return overlay.State() unless first == "/theme"
    let query = words[1..words.len()].join(" ").trim()
    var index = tui_commands.theme_row(themes, theme)
    if !query.is_empty() {
      let found = tui_commands.theme_match(themes, query)
      if found >= 0 { index = found }
    }
    return overlay.State(surface: overlay.ThemeList, selected: index, query: trimmed)
  }
  let items = tui_commands.completions(first)
  return overlay.State() when items.is_empty()
  overlay.State(surface: overlay.Slash, selected: 0, query: first)
}

# Move the open surface's selection by delta, wrapping as FX's `selected % count` does.
proc overlay_step(ov: overlay.State, delta: Int, ctx: overlay.Context) -> overlay.State {
  let count = overlay.item_count(ov, ctx)
  if count <= 0 { return ov }
  var next = ov.selected + delta
  if next < 0 { next = count - 1 }
  if next >= count { next = 0 }
  {...ov, selected: next}
}

# The Ctrl+O full transcript pager: open, rows from the top, and follow-tail while at the end.
type Pager = {active: Bool, offset: Int, follow: Bool, max_offset: Int}

# The readout of one painted frame: the inline scroll offset, the inline transcript's
# row count and the pager viewport.
type Painted = {scroll_top: Int, offset: Int, max_offset: Int, rows: Int}

# One placeholder call per restored turn so finished-in-this-run calls stay aligned with
# the transcript's replies; restored turns carry no call row yet.
proc restored_calls(entries: List[screen.Entry]) -> List[view.CallInfo] {
  var out: List[view.CallInfo] = []
  for entry in entries {
    match entry {
      screen.Summary(_, _, _, _) => { out += [view.CallInfo(model: "", seconds: 0, inputs: 0, outputs: 0, known: false)] }
      else => {}
    }
  }
  out
}

# FX's page step for a screen height: `inputRowLimit(content_bottom)` = content_bottom / 2 + 1
# with the three-row idle footer below the content.
proc page_rows(height: Int) -> Int {
  let content = if height > 3 { height - 3 } else { 0 }
  content / 2 + 1
}

proc paint(size: term.Size, state: screen.Screen, composer: input.Composer, chrome: view.Chrome, exit_hint: Bool, ov: overlay.State, ctx: overlay.Context, scroll_top: Int, rows_before: Int, pager: Pager, calls: List[view.CallInfo]) -> Painted {
  if pager.active {
    let now = time.now()
    let stamp = view.Stamp(clock: time.format_ms(now, "%H:%M:%S") ?? "", date: time.format_ms(now, "%b %-d %H:%M:%S") ?? "")
    let palette = view.chrome_palette(chrome)
    let rows = view.full_transcript_rows(state, size.cols, palette, chrome, stamp, calls)
    let page = view.compose_full_transcript(rows, size.cols, size.rows, palette, state.note, view.FullView(offset: pager.offset, follow: pager.follow))
    let _ = term.write(1, term.frame(page.frame))
    return Painted(scroll_top:, offset: page.offset, max_offset: page.max_offset, rows: rows_before)
  }
  let frame = view.compose(state, composer.text, composer.cursor, size.cols, size.rows, chrome, exit_hint, overlay.Activation(state: ov, ctx:), scroll_top, rows_before)
  let _ = term.write(1, term.frame(frame))
  Painted(scroll_top: frame.scroll_top, offset: 0, max_offset: 0, rows: frame.transcript_rows)
}

proc turn_emit(control: Path?, session: Str, mode: identity.Mode, event: Map[Any]) [fs, net, process, env, time, error, io] {
  let _ = session
  let _ = mode
  guard control != null else { return Ok(()) }
  let file = control / "events.jsonl"
  let fd = unix.open_fd(file, write: true, flags: ["append"]) ?? { |cause| return Err(cause) }
  defer { let _ = unix.close_fd(fd) }
  let row = json.encode(event)? + "\n"
  unix.write_all_fd(fd, bytes.from_text(row)) ?? { |cause| return Err(cause) }
  Ok(())
}

proc turn_decide(control: Path?, session: Str, policy: Map[Any], interactive: Bool, deadline: Int?, key: Str, path: Str?, raw_input: Map[Any], tool_name: Str, tool_kind: Str) [fs, net, process, env, time, error, io] -> Result[permission.Decision, Error] {
  let _ = session
  let _ = policy
  let _ = tool_name
  let _ = tool_kind
  return Ok(.Deny) when control == null or !interactive
  let top = control.parent()
  let request_path = control / "request.json"
  let reply_path = control / "reply.json"
  let id = f"perm-{time.now()}-{random.secure_bytes(4)?.hex()}"
  let request: Map[Any] = {id: id, key: key, path: path ?? "", raw_input: raw_input, tool_name: tool_name, tool_kind: tool_kind}
  request_path.write_atomic(json.encode(request)?) ?? { |cause| return Err(cause) }
  defer { let _ = request_path.remove() }
  loop {
    return Ok(.Cancel) when (top / "cancel").exists() ?? false
    return Ok(.Cancel) when (top / "signal").exists() ?? false
    if deadline != null {
      return Ok(.Cancel) when (time.monotonic() ?? 0) >= deadline
    }
    if reply_path.exists() ?? false {
      let raw = reply_path.read_text() ?? ""
      let _ = reply_path.remove()
      let decoded = json.decode(raw) ?? { |_| return Ok(.Stop) }
      let fields = decoded.require(Map[Any]) ?? { |_| return Ok(.Stop) }
      let answer_id = (fields.get("id") ?? null).require(Str) ?? { |_| return Ok(.Stop) }
      let answer = (fields.get("decision") ?? null).require(Str) ?? { |_| return Ok(.Stop) }
      continue unless answer_id == id
      return Ok(.Allow) when answer == "allow_once"
      return Ok(.Deny) when answer == "reject_once"
      return Ok(.Stop)
    }
    time.sleep(10ms)
  }
}

proc turn_cancelled(control: Path?, session: Str) [fs, net, process, env, time, error, io] -> Bool {
  let _ = session
  guard control != null else { return false }
  let top = control.parent()
  ((top / "cancel").exists() ?? false) or ((top / "signal").exists() ?? false)
}

proc turn_worker(ask: identity.Ask, turn_dir: Path) -> Result[runtime.Outcome, Error] {
  let servers = children.configured(ask.home, ask.workspace) ?? { |cause| return Err(cause) }
  let hooks = runtime.Hooks(emit: turn_emit, decide: turn_decide, cancelled: turn_cancelled)
  runtime.session_turn(ask, hooks, servers, turn_dir, null)
}

proc perform(work: Work, cfg: identity.AcpConfig, control: Path) -> Result[Done, Error] {
  match work {
    Poll(pending) => {
      let size = term.window(1)
      match term.read(0, pending, POLL_MS)? {
        term.Keys(decoded, rest) => Ok(Ticked(decoded.keys, rest, false, size)),
        term.Timeout(rest) => Ok(Ticked([], rest, false, size)),
        term.Eof(rest) => Ok(Ticked([], rest, true, size)),
      }
    }
    Turn(ask, turn_dir) => {
      match turn_worker(ask, turn_dir) {
        Ok(outcome) => Ok(Turned(outcome)),
        Err(cause) => Ok(TurnFailed(clip_text(runtime.turn_failure_text(cause), 160))),
      }
    }
    Compact(job) => {
      match compact.summarize({...cfg, model: job.model}, job.session, job.workspace, job.instructions, control / "cancel", control / "signal") {
        Ok(outcome) => Ok(Compacted(outcome)),
        Err(cause) => Ok(CompactFailed(clip_text(cause.message, 160))),
      }
    }
    Title(job) => {
      match tui_title.generate({...cfg, model: job.model}, job.session, job.workspace, job.prompt, control / "cancel", control / "signal") {
        Ok(outcome) => Ok(Titled(job.session, outcome)),
        Err(_) => Ok(TitleSkipped),
      }
    }
  }
}

proc answer_permission(turn_dir: Path, id: Str, allow: Bool) {
  let row: Map[Any] = {id: id, decision: if allow { "allow_once" } else { "reject_once" }}
  (turn_dir / "reply.json").write_atomic(json.encode(row)?)
  let _ = (turn_dir / "request.json").remove()
  Ok(())
}

# Cancel the running turn through every marker the turn runtime watches: the app-level cancel
# (hooks.cancelled and the permission wait) and the turn directory's cancel/signal markers (the
# provider stream watch).
proc request_cancel(control: Path, active_dir: Path?, session_id: Str) {
  let _ = (control / "cancel").write_atomic("")
  if let dir = active_dir {
    let _ = (dir / f"cancel-{session_id}").write_atomic("")
    let _ = (dir / "signal").write_atomic("")
  }
  Ok(())
}

proc index_of_digit(value: Str) -> Int? {
  for index in range(9) {
    return index when value == f"{index + 1}"
  }
  null
}

# The workspace file's content at approval time, "" when it does not exist yet.
proc file_at(workspace: Str, path: Str) -> Str {
  guard !workspace.is_empty() and !path.is_empty() else { return "" }
  let target = fp"{workspace}/{path}"
  if let Ok(text) = target.read_text() { return text }
  ""
}

# The content an edit_file call would produce from the current file (first unique match of
# old_string replaced by new_string, as tools/edit.xsh applies it); current content otherwise.
proc file_after(tool_name: Str, old: Str, fields: Map[Any]) -> Str {
  if tool_name == "write_file" { return field_text(fields, "content") }
  let old_string = field_text(fields, "old_string")
  let new_string = field_text(fields, "new_string")
  if old_string.is_empty() { return old }
  if let first = old.find(old_string) {
    let after = first + old_string.byte_len()
    if old.find(old_string, start: after) == null {
      let prefix = old.byte_slice(0, first)
      let suffix = old.byte_slice(after, old.byte_len() - after)
      return prefix + new_string + suffix
    }
  }
  old
}

proc approval_of(fields: Map[Any], workspace: Str) -> screen.Permission {
  var raw: Map[Any] = {}
  if let Ok(found) = (fields.get("raw_input") ?? null).require(Map[Any]) { raw = found }
  let raw_command = field_text(raw, "command")
  let direct = field_text(fields, "command")
  let command = if !raw_command.is_empty() { raw_command } else { direct }
  let shell = if (p"/bin/zsh".exists() ?? true) { "/bin/zsh" } else { "/bin/bash" }
  let key = field_text(fields, "key")
  let path = field_text(fields, "path")
  let tool_name = field_text(fields, "tool_name")
  # A write_file/edit_file request carries its file review: the action name, the file's content
  # before the change and the content the change would produce.
  var action = ""
  var old_text = ""
  var new_text = ""
  if key == "edit" and (tool_name == "write_file" or tool_name == "edit_file") and !path.is_empty() {
    action = if tool_name == "write_file" { "Write" } else { "Edit" }
    old_text = file_at(workspace, path)
    new_text = file_after(tool_name, old_text, raw)
  }
  screen.Permission(
    id: field_text(fields, "id"),
    key: key,
    path: path,
    command:,
    tool_name: tool_name,
    shell:,
    selected: 0,
    action: action,
    old_text: old_text,
    new_text: new_text,
  )
}

# One question batch from `question.json`: each question's options gain FX's synthetic freeform
# `Other` slot as the last option.
proc question_of(fields: Map[Any]) -> screen.QuestionState {
  var pages: List[screen.QuestionPage] = []
  if let Ok(items) = (fields.get("questions") ?? null).require(List[Any]) {
    for item in items {
      if let Ok(entry) = item.require(Map[Any]) {
        var options: List[screen.QuestionOption] = []
        if let Ok(raw_options) = (entry.get("options") ?? null).require(List[Any]) {
          for raw_option in raw_options {
            if let Ok(option) = raw_option.require(Map[Any]) {
              options += [screen.QuestionOption(label: field_text(option, "label"), description: field_text(option, "description"))]
            }
          }
        }
        options += [screen.QuestionOption(label: "Other", description: "")]
        pages += [screen.QuestionPage(title: field_text(entry, "title"), options: options, selected: 0, draft: "", cursor: 0, answer: null)]
      }
    }
  }
  screen.QuestionState(id: field_text(fields, "id"), pages: pages, current: 0, call_id: field_text(fields, "call_id"))
}

proc answer_question(turn_dir: Path, id: Str, answers: List[Str]) {
  let row: Map[Any] = {id: id, answers: answers}
  (turn_dir / "answer.json").write_atomic(json.encode(row)?)
  let _ = (turn_dir / "question.json").remove()
  Ok(())
}

# Edit the freeform draft with one composer key; null for keys that are not text edits.
proc question_edit(page: screen.QuestionPage, key: input.Key) -> screen.QuestionPage? {
  let composer = input.Composer(text: page.draft, cursor: page.cursor, history: [], position: -1, draft: "")
  match key {
    input.Insert(value) => {
      let updated = input.insert(composer, value)
      return {...page, draft: updated.text, cursor: updated.cursor}
    }
    input.Paste(value) => {
      let updated = input.insert(composer, value)
      return {...page, draft: updated.text, cursor: updated.cursor}
    }
    input.Backspace => { let updated = input.backspace(composer); return {...page, draft: updated.text, cursor: updated.cursor} }
    input.Delete => { let updated = input.delete(composer); return {...page, draft: updated.text, cursor: updated.cursor} }
    input.Left => { return {...page, draft: composer.text, cursor: input.left(composer).cursor} }
    input.Right => { return {...page, draft: composer.text, cursor: input.right(composer).cursor} }
    input.Home => { return {...page, draft: composer.text, cursor: input.home(composer).cursor} }
    input.End => { return {...page, draft: composer.text, cursor: input.end(composer).cursor} }
    input.ClearLine => { let updated = input.clear_line(composer); return {...page, draft: updated.text, cursor: updated.cursor} }
    input.KillLine => { let updated = input.kill_line(composer); return {...page, draft: updated.text, cursor: updated.cursor} }
    input.BackWord => { let updated = input.back_word(composer); return {...page, draft: updated.text, cursor: updated.cursor} }
    else => {}
  }
  null
}

# Confirm one page's answer: advance to the next unanswered page, or close the batch, push the
# resolution rows and write `answer.json` with every answer when the last page is answered.
proc answer_question_now(state: screen.Screen, turn_dir: Path?, answer: Str) -> Result[screen.Screen, Error] {
  guard let asked = state.question else { return Ok(state) }
  var pages: List[screen.QuestionPage] = []
  for index in range(asked.pages.len()) {
    let page = asked.pages[index]
    pages += [if index == asked.current { {...page, answer: answer} } else { page }]
  }
  var complete = true
  var answers: List[Str] = []
  for page in pages {
    if page.answer == null { complete = false }
    answers += [page.answer ?? ""]
  }
  let next = screen.apply(state, .QuestionAnswered(answer))
  if complete {
    if let dir = turn_dir { answer_question(dir, asked.id, answers)? }
  }
  Ok(next)
}

# Choose one option of the visible page: the freeform slot only selects it (for typing); any
# other option records its label as the answer immediately (FX `selectOrdinal`).
proc choose_question_option(state: screen.Screen, turn_dir: Path?, index: Int) -> Result[screen.Screen, Error] {
  guard let asked = state.question else { return Ok(state) }
  if asked.current < 0 or asked.current >= asked.pages.len() { return Ok(state) }
  let page = asked.pages[asked.current]
  if index < 0 or index >= page.options.len() { return Ok(state) }
  let selected = screen.apply(state, .QuestionSelected(index))
  if index == page.options.len() - 1 { return Ok(selected) }
  answer_question_now(selected, turn_dir, page.options[index].label)
}


# The prompts of the visible transcript for the /fork menu.
proc screen_prompts(entries: List[screen.Entry]) -> List[Str] {
  collect {
    for entry in entries {
      match entry {
        screen.Prompt(text) => { yield text }
        else => {}
      }
    }
  }
}

# The session's display title: a stored title, else the first prompt's first line.
proc session_title_of(home: Path, id: Str, history: List[Any]) -> Str {
  if let stored = store.title_of(home, id) { return stored }
  for value in history {
    if let Ok(fields) = value.require(Map[Any]) {
      if field_text(fields, "role") == "user" {
        let text = field_text(fields, "content")
        continue when text.starts_with(store.SUMMARY_PREFIX)
        if !text.trim().is_empty() { return sessions.derived_title(text) }
      }
    }
  }
  "Untitled session"
}

# The committed turn count of one stored session.
proc committed_turns(home: Path, id: Str) -> Int {
  match store.inspect(home, id) {
    Ok(summary) => summary.turns
    Err(_) => 0
  }
}

# Restored transcript entries for a stored session: each turn's new messages plus a
# summary row measured like FX's restored screens (↑ estimated prompt tokens,
# ↓ the turn's provider output tokens), or a cancelled/failed row for an interrupted turn.
proc restored_entries(home: Path, id: Str, history: List[Any]) -> List[screen.Entry] {
  match store.turns_of(home, id) {
    Err(_) => story.history_entries(history)
    Ok(turns) => {
      if turns.is_empty() { return story.history_entries(history) }
      var out: List[screen.Entry] = []
      # A compaction summary that starts the effective history replaces the turns it
      # summarized: show the summary message, then only the turns after it.
      var usable = turns
      if !history.is_empty() {
        if let Ok(first) = history[0].require(Map[Any]) {
          if field_text(first, "content").starts_with(store.SUMMARY_PREFIX) {
            out += story.history_entries([history[0]])
            let remaining = history.len() - 1
            var total = 0
            var index = turns.len()
            while index > 0 and total < remaining {
              index -= 1
              total += turns[index].messages.len()
            }
            usable = turns[index..turns.len()]
          }
        }
      }
      for turn in usable {
        out += story.history_entries(turn.messages)
        var prompt = ""
        for value in turn.messages {
          if let Ok(fields) = value.require(Map[Any]) {
            if field_text(fields, "role") == "user" { prompt = field_text(fields, "content") }
          }
        }
        if turn.status == "completed" {
          out += [screen.Summary(0, screen.prompt_tokens(prompt), turn.outputs, story.recap(story.history_calls(turn.messages)))]
        } else if turn.status == "cancelled" {
          out += [screen.CancelLine("What can fx do differently?")]
        } else {
          out += [screen.FailedLine("Failed")]
        }
      }
      out
    }
  }
}

# The restored screen of a resumed session: the `» session resumed:` notice above
# the restored transcript, with no welcome header.
proc resumed_screen(entries: List[screen.Entry], inputs: Int, outputs: Int, title: Str) -> screen.Screen {
  var rows: List[screen.Entry] = [screen.SystemLine("session resumed", title)]
  rows += entries
  screen.restore(rows, screen.Usage(inputs:, outputs:, context: 0))
}

# Resolve one resume target to its restored screen: an FX v1 fixture is imported
# into a fresh XFX v2 session and shown with FX's converted transcript; an XFX
# session is opened, refused like /resume or restored with its committed history.
proc resume_target(cfg: identity.AcpConfig, workspace: Str, target: Str) -> Result[Resumed, Str] {
  match tui_fixtures.read(cfg.home, target) {
    Ok(session) => {
      match tui_fixtures.import(cfg.home, session) {
        Ok(fresh) => {
          return Ok(Resumed(session: fresh, entries: tui_fixtures.entries(session), inputs: 0, outputs: 0, title: tui_fixtures.title_of(session), turns: committed_turns(cfg.home, fresh), rules: session.rules))
        }
        Err(cause) => { return Err(cause.message) }
      }
    }
    Err(_) => {}
  }
  if !rx"^[0-9a-f]{1,32}$".matches(target) {
    return Err("usage: /resume <number|id> (id is 1-32 lowercase hex)")
  }
  let short = sessions.short_id(target)
  if rx"^[0-9a-f]{32}$".matches(target) and !((cfg.home / "sessions/v2" / target).is_dir() ?? { |_| false }) {
    return Err(f"session {target} not found")
  }
  match store.inspect(cfg.home, target) {
    Err(cause) => { return Err(f"session {short} is unusable: {cause.message}") }
    Ok(summary) => {
      if summary.workspace != workspace { return Err(f"session {short} belongs to another workspace") }
      if summary.life is store.Awaiting { return Err(f"session {short} is pending an unfinished turn") }
      if summary.life is store.Empty { return Err(f"session {short} has no committed turns") }
      if summary.provider != cfg.provider or summary.model != cfg.model {
        return Err(f"session {short} uses {summary.provider}/{summary.model}, not {cfg.provider}/{cfg.model}")
      }
      match store.begin(cfg.home, workspace, target, cfg.provider, cfg.model, true) {
        Err(cause) => { return Err(f"session {short} is unusable: {cause.message}") }
        Ok(opened) => {
          match store.committed(opened) {
            Err(cause) => { return Err(f"session {short} is unusable: {cause.message}") }
            Ok(found) => {
              let shown = store.totals(opened) ?? { |_| store.Totals(inputs: found.inputs, outputs: found.outputs) }
              return Ok(Resumed(session: target, entries: restored_entries(cfg.home, target, found.history), inputs: shown.inputs, outputs: shown.outputs, title: session_title_of(cfg.home, target, found.history), turns: summary.turns, rules: []))
            }
          }
        }
      }
    }
  }
}

# Whether a file-change review owns the terminal (FX's alternate screen full-screen approval).
proc review_active(state: screen.Screen) -> Bool {
  guard let permission = state.permission else { return false }
  !permission.action.is_empty()
}

## Run the interactive terminal session until exit, EOF or a captured signal.
export proc serve(cfg: identity.AcpConfig) -> Result[Str?, Error] {
  let workspace = f"{fs.cwd()?.resolve()?}"
  var session_id = ""
  var mode = cfg.permission_mode
  var state = screen.empty()
  var review_screen = false
  var session_ready = false
  var settings = settings_file.load(cfg.settings_home)
  let route = identity.route_name(cfg.route)
  var cat = catalog.load(route, cfg.provider_endpoint, cfg.fetch_models, declared_models(cfg))
  var model = cfg.model
  var wish = cfg.effort_setting ?? ""
  var fast_mode = settings.fast_mode
  var ultrafast_mode = settings.ultrafast_mode
  var context_window = window_for(cat, model, cfg.context_window)
  var theme = "fx"
  var palette = tui_commands.default_palette()
  var theme_choices = tui_themes.catalog(cfg.settings_home)
  var models = catalog.model_ids(cat)
  let workspace_branch = workspace_id.identity(workspace).branch
  var effort_label = effort_label_of(cat, model, wish)
  var picker_untouched = false
  var picker_untouched_level = ""
  # The saved `theme` setting applies at launch when it loads, as FX's does; a theme that
  # does not load leaves fx's own colours.
  if let saved_theme = settings.theme {
    match tui_themes.resolve(cfg.settings_home, saved_theme) {
      tui_themes.Palette(found) => { theme = saved_theme; palette = found }
      else => {}
    }
  }
  var ov = overlay.State()
  var panel_ctx = overlay.Context(model: model, mode_label: pmode.mode_label(mode), auth: auth_label(cfg), workspace:, steps: f"{cfg.steps}", build: identity.VERSION, theme:, themes: theme_choices)
  panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
  var session_title = ""
  var title_attempted = false
  var compact_started = 0
  var resume_ids: List[Str] = []
  var first_prompt = ""
  var wanted: Str? = null
  if let requested = cfg.resume { wanted = requested } else if cfg.continue_session {
    match tui_fixtures.remembered(cfg.home, workspace) {
      Ok(found) => { wanted = found }
      Err(_) => {}
    }
    if wanted == null {
      let page = sessions.picker_page(cfg.home, workspace, 0, time.now(), session_id)
      if !page.ids.is_empty() { wanted = page.ids[0] }
    }
  }
  if let target = wanted {
    match resume_target({...cfg, model: model}, workspace, target) {
      Ok(resumed) => {
        session_id = resumed.session
        session_ready = true
        session_title = resumed.title
        title_attempted = true
        panel_ctx = {...panel_ctx, session_id: session_id, session_saved: true, turns: resumed.turns, rules: resumed.rules}
        state = resumed_screen(resumed.entries, resumed.inputs, resumed.outputs, resumed.title)
      }
      Err(reason) => {
        if cfg.resume != null { return Err(runtime.TurnError.Session(error.failure(reason))) }
        session_id = random.secure_bytes(16)?.hex()
        panel_ctx = {...panel_ctx, session_id: session_id}
      }
    }
  } else {
    session_id = random.secure_bytes(16)?.hex()
    panel_ctx = {...panel_ctx, session_id: session_id}
  }
  let probe = fs.tempdir()?
  let base = probe.host_path()?.parent()?
  let _ = probe.close()
  let name = f".xfx-tui-{process.current_pid()?}-{random.secure_bytes(8)?.hex()}"
  let base_root = fs.open_root(base)?
  let rel = fp"{name}".require(RelPath)?
  base_root.mkdir(rel, mode: 0o700)
  let control = base / name
  defer { let _ = control.remove() }

  let saved = term.enter_raw(0)?
  defer { let _ = term.restore_raw(0, saved) }
  term.enter_screen(1) ?? { |cause| return Err(cause) }
  defer { let _ = term.leave_screen(1) }

  var size = term.window(1)
  var composer = input.empty()
  var pending = input.empty_pending()
  var running = true
  var active = false
  var stop_signal = null
  var pending_prompt = null
  var pending_compact = null
  var event_file = control / "unused.jsonl"
  var event_seen = 0
  var turn_seq = 0
  var active_dir: Path? = null
  var editor_signals = []
  var polling = true
  var exit_armed = false
  var turn_started = 0
  var blink_anchor: Int? = null
  var wait_started: Int? = null
  var wait_total = 0
  var interrupt_at: Int? = null
  var view_scroll = 0
  var paint_rows = 0
  var pager = Pager(active: false, offset: 0, follow: true, max_offset: 0)
  var turn_calls: List[view.CallInfo] = restored_calls(state.entries)
  let user_home = fp"{e"HOME"?}"
  let first_paint = paint(size, state, composer, chrome_now(cfg, mode, theme, palette, workspace, ModelState(catalog: cat, route:, model:, wish:, fast_mode:, ultrafast_mode:, context_window:), settings, session_title, workspace_branch, ov, panel_ctx), exit_armed, ov, panel_ctx, view_scroll, paint_rows, pager, turn_calls)
  view_scroll = first_paint.scroll_top
  paint_rows = first_paint.rows
  pager = {...pager, offset: first_paint.offset, max_offset: first_paint.max_offset}

  var context_text = ""
  var skill_listing = skills.Listing(skills: [], diagnostics: [])
  match context.compose(fp"{workspace}", user_home) {
    Ok(found) => {
      context_text = found.text
      skill_listing = found.listing
    }
    Err(cause) => {
      state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
      let painted = paint(size, state, composer, chrome_now(cfg, mode, theme, palette, workspace, ModelState(catalog: cat, route:, model:, wish:, fast_mode:, ultrafast_mode:, context_window:), settings, session_title, workspace_branch, ov, panel_ctx), exit_armed, ov, panel_ctx, view_scroll, paint_rows, pager, turn_calls)
      view_scroll = painted.scroll_top
      paint_rows = painted.rows
      pager = {...pager, offset: painted.offset, max_offset: painted.max_offset}
    }
  }

  if children.awaits_trust(cfg.home, workspace) {
    state = screen.apply(state, .ShowNotice("project .mcp.json is ignored until this folder is trusted; run xfx trust"))
    let painted = paint(size, state, composer, chrome_now(cfg, mode, theme, palette, workspace, ModelState(catalog: cat, route:, model:, wish:, fast_mode:, ultrafast_mode:, context_window:), settings, session_title, workspace_branch, ov, panel_ctx), exit_armed, ov, panel_ctx, view_scroll, paint_rows, pager, turn_calls)
    view_scroll = painted.scroll_top
    paint_rows = painted.rows
    pager = {...pager, offset: painted.offset, max_offset: painted.max_offset}
  }

  let initial: List[Work] = [Poll(input.empty_pending())]
  let queue = initial.to_queue()
  for done in queue |> par-map(jobs: 3) { |work| perform(work, cfg, control)? } {
    var dirty = false
    var keys: List[input.Key] = []
    match done {
      Ticked(tapped, rest, eof, window) => {
        polling = false
        pending = rest
        keys = tapped
        if window != size {
          size = window
          dirty = true
        }
        if eof {
          running = false
          if active { request_cancel(control, active_dir, session_id) }
        }
      }
      Turned(outcome) => {
        let batch = new_events(event_file, event_seen)
        event_seen = batch.seen
        for event in batch.events { state = fold_record(state, event) }
        let now = time.monotonic() ?? turn_started
        let active_time = now - turn_started - wait_total
        let seconds = if active_time > 0 { active_time / 1000000000 } else { 0 }
        let recap_text = story.recap(state.turn_calls)
        let stop = stop_of(outcome.stop)
        state = screen.apply(state, .Settled(stop, seconds, outcome.inputs, outcome.outputs, recap_text))
        if stop is screen.EndTurn {
          turn_calls += [view.CallInfo(model:, seconds:, inputs: outcome.inputs, outputs: outcome.outputs)]
          if settings.sound_level != "off" { let _ = term.write(1, "\u{7}") }
        }
        panel_ctx = {...panel_ctx, turns: panel_ctx.turns + 1, session_saved: true}
        active = false
        active_dir = null
        interrupt_at = null
        let _ = (control / "cancel").remove()
        dirty = true
      }
      TurnFailed(message) => {
        let batch = new_events(event_file, event_seen)
        event_seen = batch.seen
        for event in batch.events { state = fold_record(state, event) }
        state = screen.apply(state, .Errored(message))
        active = false
        active_dir = null
        interrupt_at = null
        let _ = (control / "cancel").remove()
        dirty = true
      }
      Compacted(outcome) => {
        let now = time.monotonic() ?? compact_started
        let seconds = if now > compact_started { (now - compact_started) / 1000000000 } else { 0 }
        state = screen.apply(state, .ContextCompacted(seconds))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
        dirty = true
      }
      CompactFailed(message) => {
        state = screen.apply(state, .Errored(message))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
        dirty = true
      }
      Titled(session, outcome) => {
        if session == session_id and session_title.is_empty() {
          let name = if outcome.title.is_empty() { sessions.derived_title(first_prompt) } else { outcome.title }
          session_title = name
          let record = tui_title.TitleRecord(title: name, prompt_tokens: outcome.inputs, output_tokens: outcome.outputs)
          let _ = tui_title.save(cfg.home, session_id, record)
          state = screen.apply(state, .UsageAdded(outcome.inputs, outcome.outputs))
          dirty = true
        }
      }
      TitleSkipped => {}
    }

    # Fold streamed progress and turn events while a turn runs, so partial assistant text,
    # tool rows and retry waits paint as they arrive.
    if active {
      let batch = new_events(event_file, event_seen)
      event_seen = batch.seen
      for event in batch.events {
        # The activity marker's blink clock starts at the first streamed text, so the first
        # animation edge comes after the partial reply paints.
        if blink_anchor == null and field_text(event, "op") == "delta" {
          blink_anchor = time.monotonic() ?? turn_started
        }
        state = fold_record(state, event)
        dirty = true
      }
    }

    let waited = if editor_signals.is_empty() { pending_signals() } else {
      let queued = editor_signals
      editor_signals = []
      [@queued, @pending_signals()]
    }
    for signal in waited {
      if signal == "WINCH" {
        size = term.window(1)
        # A resize restarts the activity blink clock with the repaint at the new size.
        if active { blink_anchor = time.monotonic() ?? turn_started }
        dirty = true
        continue
      }
      if stop_signal == null {
        stop_signal = signal
        let _ = (control / "signal").write_atomic(signal)
        request_cancel(control, active_dir, session_id)
        running = false
        if active { state = screen.apply(state, .ShowNotice("interrupted")) }
        dirty = true
      }
    }

    for key in keys {
      if state.question != null {
        let asked = state.question ?? screen.QuestionState(id: "", pages: [], current: 0)
        if asked.pages.is_empty() or asked.current < 0 or asked.current >= asked.pages.len() {
          state = screen.apply(state, .QuestionDismissed)
          dirty = true
          continue
        }
        let page = asked.pages[asked.current]
        let freeform = screen.question_freeform(asked)
        match key {
          input.Insert(value) => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            } else if let index = index_of_digit(value) {
              state = choose_question_option(state, active_dir, index) ?? { |cause| return Err(cause) }
              dirty = true
            }
          }
          input.Paste(value) => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.Backspace => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.Delete => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.Left => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            } else if asked.current > 0 {
              state = screen.apply(state, .QuestionPaged(asked.current - 1))
              dirty = true
            }
          }
          input.Right => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.Home => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.End => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.ClearLine => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.KillLine => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            }
          }
          input.BackWord => {
            if freeform {
              if let updated = question_edit(page, key) {
                state = screen.apply(state, .QuestionDraft(updated.draft, updated.cursor))
                dirty = true
              }
            } else if asked.current > 0 {
              state = screen.apply(state, .QuestionPaged(asked.current - 1))
              dirty = true
            }
          }
          input.Up => {
            if freeform and !page.draft.is_empty() {
              if let index = panels.draft_cursor_vertical(page.draft, page.cursor, if size.cols > 7 { size.cols - 7 } else { 1 }, down: false) {
                state = screen.apply(state, .QuestionDraft(page.draft, index))
                dirty = true
                continue
              }
            }
            state = screen.apply(state, .QuestionMoved(-1))
            dirty = true
          }
          input.Down => {
            if freeform and !page.draft.is_empty() {
              if let index = panels.draft_cursor_vertical(page.draft, page.cursor, if size.cols > 7 { size.cols - 7 } else { 1 }, down: true) {
                state = screen.apply(state, .QuestionDraft(page.draft, index))
                dirty = true
                continue
              }
            }
            state = screen.apply(state, .QuestionMoved(1))
            dirty = true
          }
          input.Tab => {
            if asked.pages.len() > 1 {
              state = screen.apply(state, .QuestionPaged((asked.current + 1) % asked.pages.len()))
              dirty = true
            }
          }
          input.BackTab => {
            if asked.current > 0 {
              state = screen.apply(state, .QuestionPaged(asked.current - 1))
              dirty = true
            }
          }
          input.Enter => {
            if freeform {
              if !page.draft.trim().is_empty() {
                state = answer_question_now(state, active_dir, page.draft) ?? { |cause| return Err(cause) }
                dirty = true
              }
            } else {
              let answer = if page.selected >= 0 and page.selected < page.options.len() { page.options[page.selected].label } else { "" }
              state = answer_question_now(state, active_dir, answer) ?? { |cause| return Err(cause) }
              dirty = true
            }
          }
          input.Escape => {
            request_cancel(control, active_dir, session_id)
            state = screen.apply(state, .QuestionDismissed)
            dirty = true
          }
          input.Interrupt => {
            request_cancel(control, active_dir, session_id)
            exit_armed = true
            state = screen.apply(state, .QuestionDismissed)
            dirty = true
          }
          else => {}
        }
        continue
      }
      if state.permission != null {
        let request = state.permission ?? screen.Permission(id: "", key: "", path: "")
        var picked: Int? = null
        if key is input.Insert(_) {
          match key {
            input.Insert(value) => {
              if value == "1" { picked = 0 }
              if value == "2" { picked = 1 }
              if value == "3" { picked = 2 }
              if value == "y" or value == "Y" { picked = 0 }
              if value == "n" or value == "N" { picked = 2 }
            }
            else => {}
          }
        }
        if let chosen = picked {
          let allow = chosen == 0 or chosen == 1
          if let dir = active_dir { answer_permission(dir, request.id, allow) ?? { |cause| return Err(cause) } }
          state = screen.apply(state, .Resolved)
          dirty = true
          continue
        }
        match key {
          input.PageUp => {
            let step = if size.rows > 1 { size.rows - 1 } else { 1 }
            state = screen.apply(state, .ReviewScrolled(step))
            dirty = true
          }
          input.PageDown => {
            let step = if size.rows > 1 { size.rows - 1 } else { 1 }
            state = screen.apply(state, .ReviewScrolled(0 - step))
            dirty = true
          }
          input.Up => {
            state = screen.apply(state, .ApprovalMoved(-1))
            dirty = true
          }
          input.Down => {
            state = screen.apply(state, .ApprovalMoved(1))
            dirty = true
          }
          input.Left => {
            state = screen.apply(state, .ApprovalMoved(-1))
            dirty = true
          }
          input.Right => {
            state = screen.apply(state, .ApprovalMoved(1))
            dirty = true
          }
          input.Enter => {
            let allow = request.selected == 0 or request.selected == 1
            if let dir = active_dir { answer_permission(dir, request.id, allow) ?? { |cause| return Err(cause) } }
            state = screen.apply(state, .Resolved)
            dirty = true
          }
          input.Escape => {
            if let dir = active_dir { answer_permission(dir, request.id, false) ?? { |cause| return Err(cause) } }
            state = screen.apply(state, .Resolved)
            dirty = true
          }
          input.Interrupt => {
            request_cancel(control, active_dir, session_id)
            exit_armed = true
            state = screen.apply(state, .Resolved)
            dirty = true
          }
          else => {}
        }
        continue
      }
      # The Ctrl+O full transcript pager owns the keys while open: Esc, Ctrl+C and Ctrl+O
      # close it; PageUp/PageDown scroll a page and Up/Down three rows (FX's wheel step),
      # clamped at the ends and following the tail at the bottom.
      if pager.active {
        if state.question != null or state.permission != null {
          let _ = term.write(1, "\u{1b}[?1049l")
          pager = {...pager, active: false}
          dirty = true
        } else {
          let step = if size.rows > 2 { size.rows - 2 } else { 1 }
          match key {
            input.Escape | input.Interrupt | input.FullTranscript => {
              let _ = term.write(1, "\u{1b}[?1049l")
              pager = {...pager, active: false}
              dirty = true
            }
            input.PageUp => {
              let next = pager.offset - step
              pager = {...pager, offset: if next < 0 { 0 } else { next }, follow: false}
              dirty = true
            }
            input.PageDown => {
              var next = pager.offset + step
              if next > pager.max_offset { next = pager.max_offset }
              pager = {...pager, offset: next, follow: next >= pager.max_offset}
              dirty = true
            }
            input.Up => {
              let next = pager.offset - 3
              pager = {...pager, offset: if next < 0 { 0 } else { next }, follow: false}
              dirty = true
            }
            input.Down => {
              var next = pager.offset + 3
              if next > pager.max_offset { next = pager.max_offset }
              pager = {...pager, offset: next, follow: next >= pager.max_offset}
              dirty = true
            }
            else => {}
          }
          continue
        }
      }
      if key is input.FullTranscript {
        if state.question == null and state.permission == null {
          let _ = term.write(1, "\u{1b}[?1049h")
          pager = Pager(active: true, offset: 0, follow: true, max_offset: 0)
          dirty = true
        }
        continue
      }
      # The /settings rows change their value on Left/Right, as FX's `←→ change` hint
      # says: the statusline items, slash menu categories, collapse tool calls, message
      # background, session titles, sound level, prompt history, Rex session names and
      # the permission mode apply and save; the Model row opens the /model picker.
      # Reasoning effort, Fast mode and Ultrafast mode are inert until their controls
      # picker lands.
      if ov.surface is overlay.Settings and (key is input.Left or key is input.Right) {
        let delta = if key is input.Left { -1 } else { 1 }
        let rows = panel_ctx.settings
        if !rows.is_empty() {
          let row = ov.selected % rows.len()
          if row <= 2 {
            let field = if row == 0 { "context" } else if row == 1 { "session" } else { "workspace" }
            let current = if row == 0 { settings.statusline_context } else if row == 1 { settings.statusline_session } else { settings.statusline_workspace }
            let next = !current
            let word = if next { "on" } else { "off" }
            match settings_file.set_bool(cfg.settings_home, ["status_line", field], next) {
              Ok(_) => {
                if row == 0 { settings = {...settings, statusline_context: next} }
                if row == 1 { settings = {...settings, statusline_session: next} }
                if row == 2 { settings = {...settings, statusline_workspace: next} }
                state = screen.apply(state, .ShowSystem("statusline", "saved to global settings (scope=global)"))
                state = screen.apply(state, .ShowNote(f"statusline: {field}: {word}"))
              }
              Err(cause) => { state = screen.apply(state, .ShowSystem("statusline", f"failed to save settings: {clip_text(cause.message, 120)}")) }
            }
          } else if row == 3 or row == 4 or row == 11 {
            let label = if row == 3 { "slash menu categories" } else if row == 4 { "collapse tool calls" } else { "session titles" }
            let current = if row == 3 { settings.slash_menu_categories } else if row == 4 { settings.collapse_tool_calls } else { settings.session_titles }
            let next = !current
            var path: List[Any] = ["slash_menu_categories"]
            if row == 4 { path = ["collapse_tool_calls"] }
            if row == 11 { path = ["session_titles"] }
            match settings_file.set_bool(cfg.settings_home, path, next) {
              Ok(_) => {
                if row == 3 { settings = {...settings, slash_menu_categories: next} }
                if row == 4 { settings = {...settings, collapse_tool_calls: next} }
                if row == 11 { settings = {...settings, session_titles: next} }
                state = screen.apply(state, .ShowSystem(label, "saved to global settings (scope=global)"))
              }
              Err(cause) => { state = screen.apply(state, .ShowSystem(label, f"failed to save settings: {clip_text(cause.message, 120)}")) }
            }
          } else if row == 5 or row == 13 or row == 14 {
            let label = if row == 5 { "message background" } else if row == 13 { "history" } else { "Rex session names" }
            let current = if row == 5 { settings.message_background } else if row == 13 { settings.prompt_history } else { settings.rex_session_rename }
            let next = !current
            var path: List[Any] = ["message_background"]
            if row == 13 { path = ["prompt_history", "enabled"] }
            if row == 14 { path = ["rex_session_rename"] }
            match settings_file.set_bool(cfg.settings_home, path, next) {
              Ok(_) => {
                if row == 5 { settings = {...settings, message_background: next} }
                if row == 13 { settings = {...settings, prompt_history: next} }
                if row == 14 { settings = {...settings, rex_session_rename: next} }
                state = screen.apply(state, .ShowSystem(label, "saved to global settings (scope=global)"))
              }
              Err(cause) => { state = screen.apply(state, .ShowSystem(label, f"failed to save settings: {clip_text(cause.message, 120)}")) }
            }
          } else if row == 12 {
            let next = settings_file.cycle_sound(settings.sound_level, delta)
            match settings_file.set_sound_level(cfg.settings_home, next) {
              Ok(_) => {
                settings = {...settings, sound_level: next}
                state = screen.apply(state, .ShowNote(f"sound: {next}"))
              }
              Err(cause) => { state = screen.apply(state, .ShowSystem("sound", f"failed to save settings: {clip_text(cause.message, 120)}")) }
            }
          } else if row == 6 {
            if delta > 0 {
              models = catalog.model_ids(cat)
              panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
              ov = overlay.State(surface: overlay.Model, selected: model_row(models, model))
            }
          } else if row == 7 {
            # Reasoning effort: ←→ steps through `default` and the levels the model lists,
            # saves the level and shows FX's saved line (`selectEffortFromSettings`).
            let levels = panel_ctx.effort_levels
            let options = catalog.effort_rows(levels)
            let offered = levels.len() > 0 or effort_label != "default"
            if offered {
              let count = options.len()
              let current = catalog.effort_row(levels, wish)
              var next = current + delta
              while next < 0 { next += count }
              while next >= count { next -= count }
              let chosen = options[next]
              let saved = if chosen == "default" { "auto" } else { chosen }
              wish = catalog.effort_choice(levels, chosen)
              effort_label = effort_label_of(cat, model, wish)
              match settings_file.set_effort(cfg.settings_home, saved) {
                Ok(_) => { settings = {...settings, effort: saved} }
                Err(cause) => { state = screen.apply(state, .ShowSystem("effort", f"failed to save settings: {clip_text(cause.message, 120)}")) }
              }
              state = screen.apply(state, .ShowSystem("effort", "saved to global settings (scope=global)"))
            }
          } else if row == 8 {
            # Fast mode: ←→ toggles off/on when the model offers it; turning it on also
            # turns Ultrafast off (`setFastMode`).
            let info = catalog.model_for(cat, model)
            if info.fast or fast_mode {
              let next = !fast_mode
              if !next or catalog.fast_available(info) {
                fast_mode = next
                if next { ultrafast_mode = false }
                if !cfg.model_override {
                  match settings_file.set_model_pick(cfg.settings_home, cfg.provider, model, null, fast_mode, ultrafast_mode) {
                    Ok(_) => {}
                    Err(cause) => { state = screen.apply(state, .ShowSystem("fast", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                  }
                }
                settings = {...settings, fast_mode: fast_mode, ultrafast_mode: ultrafast_mode}
                let word = if fast_mode { "on" } else { "off" }
                state = screen.apply(state, .ShowNote(f"fast: {word}"))
              } else {
                state = screen.apply(state, .ShowNote("fast: This model does not come with a fast mode."))
              }
            }
          } else if row == 9 {
            # Ultrafast mode: ←→ toggles off/on when the model and route offer it; turning
            # it on also turns Fast mode off (`setUltrafastMode`).
            let info = catalog.model_for(cat, model)
            let supported = catalog.ultra_supported(route, info)
            if supported or ultrafast_mode {
              let next = !ultrafast_mode
              if !next or supported {
                ultrafast_mode = next
                if next { fast_mode = false }
                if !cfg.model_override {
                  match settings_file.set_model_pick(cfg.settings_home, cfg.provider, model, null, fast_mode, ultrafast_mode) {
                    Ok(_) => {}
                    Err(cause) => { state = screen.apply(state, .ShowSystem("ultrafast", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                  }
                }
                settings = {...settings, fast_mode: fast_mode, ultrafast_mode: ultrafast_mode}
                let word = if ultrafast_mode { "on" } else { "off" }
                state = screen.apply(state, .ShowNote(f"ultrafast: requested {word}"))
              } else {
                state = screen.apply(state, .ShowSystem("ultrafast", "This model does not come with an Ultrafast mode."))
              }
            }
          } else if row == 10 {
            let next = if delta > 0 { pmode.mode_cycle(mode) } else { pmode.mode_cycle(pmode.mode_cycle(mode)) }
            mode = next
            match settings_file.set_permission_mode(cfg.settings_home, pmode.mode_name(next)) {
              Ok(_) => { settings = {...settings, permission_mode: pmode.mode_name(next)} }
              Err(cause) => { state = screen.apply(state, .ShowSystem("permissions", f"failed to save settings: {clip_text(cause.message, 120)}")) }
            }
            state = screen.apply(state, .ShowNote(f"permissions: mode set to {pmode.mode_label(next)}"))
          }
        }
        panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
        dirty = true
        continue
      }
      # The /model picker's inline columns (the effort column and the speed column) own
      # Up/Down, Enter, Esc and edit the composer text they hang off, as FX's inline
      # `model_stage` picker does: Enter on an effort row opens the speed column when the
      # model has a speed to pick, else commits the pick.
      if ov.surface is overlay.ModelEffort or ov.surface is overlay.ModelSpeed {
        let stage_words = if ov.surface is overlay.ModelSpeed { 3 } else { 2 }
        let editing = key is input.Insert(_) or key is input.Backspace or key is input.Delete or key is input.Left or key is input.Right or key is input.Home or key is input.End
        var handled = true
        if key is input.Up or key is input.Down {
          let move = if key is input.Up { -1 } else { 1 }
          ov = overlay_step(ov, move, panel_ctx)
          picker_untouched = false
        } else if key is input.PageUp or key is input.PageDown {
          # FX pages an open picker (T14); the inline column pages its rows like a list.
          let step = page_rows(size.rows)
          let move = if key is input.PageUp { 0 - step } else { step }
          ov = overlay_step(ov, move, panel_ctx)
          picker_untouched = false
        } else if key is input.Escape {
          ov = overlay.State()
          composer = input.replace(composer, "")
        } else if key is input.Enter {
          var commit = false
          var picked_model = ""
          var picked_wish = wish
          var picked_fast = fast_mode
          var picked_ultra = ultrafast_mode
          let levels = panel_ctx.picker_levels
          if ov.surface is overlay.ModelEffort {
            let rows = overlay.filter_rows(catalog.effort_rows(levels), ov.query)
            if !rows.is_empty() {
              let row = rows[ov.selected % rows.len()]
              let untouched = picker_untouched and row == picker_untouched_level
              let saved_wish = if untouched { catalog.effective_effort(levels, wish) } else { catalog.effort_choice(levels, row) }
              let info = catalog.model_for(cat, panel_ctx.picker_model)
              if catalog.fast_available(info) or catalog.ultra_supported(route, info) {
                # the speed column opens: `/model <model> <effort> ` (`submitModelPicker` .effort)
                picker_untouched = untouched
                picker_untouched_level = row
                let text = f"/model {panel_ctx.picker_model} {row} "
                composer = input.replace(composer, text)
                let speeds = catalog.speed_rows(route, info)
                let in_use = catalog.speed_label(route, info, fast_mode, ultrafast_mode)
                var speed_index = 0
                for index in range(speeds.len()) {
                  if speeds[index] == in_use { speed_index = index }
                }
                panel_ctx = {...panel_ctx, picker_model: panel_ctx.picker_model, picker_levels: levels, picker_speeds: speeds, picker_column: 2 + tui.cell_width(text), picker_effort: saved_wish}
                ov = overlay.State(surface: overlay.ModelSpeed, selected: speed_index, query: "")
              } else {
                commit = true
                picked_model = panel_ctx.picker_model
                picked_wish = saved_wish
                picked_fast = info.fast and fast_mode
                picked_ultra = false
              }
            }
          } else {
            let rows = overlay.filter_rows(panel_ctx.picker_speeds, ov.query)
            if !rows.is_empty() {
              let row = rows[ov.selected % rows.len()]
              let untouched = picker_untouched and picker_untouched_level == panel_ctx.picker_effort
              let info = catalog.model_for(cat, panel_ctx.picker_model)
              let saved_wish = if untouched { catalog.effective_effort(info.levels, wish) } else { panel_ctx.picker_effort }
              commit = true
              picked_model = panel_ctx.picker_model
              picked_wish = saved_wish
              picked_fast = row == "fast"
              picked_ultra = row == "ultrafast"
            }
          }
          if commit {
            let info = catalog.model_for(cat, picked_model)
            let previous = model
            let runs_at = catalog.effort_label(info.levels, picked_wish)
            let speed = catalog.speed_label(route, info, picked_fast, picked_ultra)
            model = picked_model
            context_window = window_for(cat, picked_model, null)
            if !info.levels.is_empty() { wish = picked_wish }
            fast_mode = picked_fast
            ultrafast_mode = picked_ultra
            effort_label = effort_label_of(cat, model, wish)
            ov = overlay.State()
            composer = input.replace(composer, "")
            let save_effort: Str? = if info.levels.is_empty() { null } else if picked_wish.is_empty() { "auto" } else { picked_wish }
            var write_error = ""
            match settings_file.set_model_pick(cfg.settings_home, cfg.provider, model, save_effort, fast_mode, ultrafast_mode) {
              Ok(_) => {}
              Err(cause) => { write_error = cause.message }
            }
            var updated_models = settings.models
            updated_models[cfg.provider] = model
            settings = {...settings, provider: cfg.provider, models: updated_models, fast_mode: fast_mode, ultrafast_mode: ultrafast_mode}
            if let chosen = save_effort { settings = {...settings, effort: chosen} }
            # XFX binds a session journal to its model, so a switch with committed turns
            # continues the conversation in a copy of the session under the new model.
            if session_ready and previous != model {
              let turns = committed_turns(cfg.home, session_id)
              if turns > 0 {
                match random.secure_bytes(16) {
                  Ok(fresh_bytes) => {
                    let fresh = fresh_bytes.hex()
                    let source_store = store.Store(home: cfg.home, id: session_id, workspace:, provider: cfg.provider, model: previous)
                    match store.fork(cfg.home, source_store, turns, fresh, session_title, model) {
                      Ok(_) => {
                        session_id = fresh
                        panel_ctx = {...panel_ctx, session_id: fresh, session_saved: true, turns: turns}
                      }
                      Err(cause) => {
                        state = screen.apply(state, .ShowSystem("model picker", f"could not continue the session under {model}: {clip_text(cause.message, 120)}"))
                      }
                    }
                  }
                  Err(_) => {}
                }
              }
            }
            state = screen.apply(state, .ShowSystem("", f"Switched to {model} (effort: {runs_at}, speed: {speed})"))
            if !write_error.is_empty() {
              state = screen.apply(state, .ShowSystem("model picker", f"failed to save settings: {clip_text(write_error, 120)}"))
            } else if cfg.model_override {
              state = screen.apply(state, .ShowSystem("model picker", "saved to global settings (scope=global); fresh sessions here use higher-precedence model=process_override"))
            }
            models = catalog.model_ids(cat)
            panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
          }
        } else if editing {
          if key is input.Insert(_) {
            match key {
              input.Insert(value) => { composer = input.insert(composer, value) }
              else => {}
            }
          } else {
            composer = input.apply(composer, key)
          }
          # the column's query is the composer's tail after the model (and effort) words
          let line = composer.text
          let words = line.split(" ")
          if !line.starts_with("/model ") or words.len() <= stage_words {
            ov = overlay.State()
          } else {
            let tail = words[stage_words..words.len()].join(" ")
            ov = {...ov, query: tail, selected: 0, window_start: 0}
            picker_untouched = false
          }
        } else {
          # keys the column does not use (Tab, Ctrl+O and other shortcuts) close the column
          # and keep their own meaning.
          ov = overlay.State()
          handled = false
        }
        if handled {
          dirty = true
          continue
        }
        dirty = true
      }
      # FX's fork question holds the keys until answered: Enter or `y` brings the source's
      # subagents into the fork, `n` or Esc forks without them, and other keys are dropped
      # (Ctrl+C still reaches the composer's interrupt).
      if ov.surface is overlay.Fork and ov.question > 0 and !(key is input.Interrupt) {
        var answer: Bool? = null
        match key {
          input.Enter => { answer = true }
          input.Escape => { answer = false }
          input.Insert(value) => {
            if value == "y" or value == "Y" { answer = true }
            if value == "n" or value == "N" { answer = false }
          }
          else => {}
        }
        if let bring = answer {
          let at = ov.selected
          let prompts = panel_ctx.fork_prompts
          let base_title = if session_title.is_empty() { "Untitled session" } else { session_title }
          match fork_session(cfg, workspace, model, session_id, base_title, at, prompts, composer, bring) {
            Ok(forked) => {
              session_id = forked.session
              session_ready = true
              title_attempted = true
              session_title = forked.title
              state = forked.screen
              view_scroll = 0
              turn_calls = restored_calls(forked.screen.entries)
              pager = {...pager, active: false, offset: 0, follow: true}
              composer = forked.composer
              panel_ctx = {...panel_ctx, session_id: forked.session, session_saved: true, turns: forked.turns, rules: []}
            }
            Err(cause) => { state = screen.apply(state, .ShowSystem("session", f"Unable to fork the session: {clip_text(cause.message, 120)}")) }
          }
        }
        ov = overlay.State()
        dirty = true
        continue
      }
      # An open overlay owns its keys: Esc closes it, Up/Down move its selection,
      # Tab changes its tab or scope, and a full picker keeps keys from the composer.
      if !(ov.surface is overlay.None) {
        let menu = ov.surface is overlay.Slash or ov.surface is overlay.ThemeList
        let picker = ov.surface is overlay.Help or ov.surface is overlay.Settings or ov.surface is overlay.Model or ov.surface is overlay.Agents or ov.surface is overlay.Skills or ov.surface is overlay.Mcp or ov.surface is overlay.Resume or ov.surface is overlay.Fork
        let info = ov.surface is overlay.Permissions or ov.surface is overlay.StatusInfo
        var consumed = true
        let step = page_rows(size.rows)
        match key {
          input.Escape => { ov = overlay.State() }
          input.Up => { ov = overlay_step(ov, -1, panel_ctx) }
          input.Down => { ov = overlay_step(ov, 1, panel_ctx) }
          input.PageUp => {
            if picker or menu { ov = overlay_step(ov, 0 - step, panel_ctx) }
          }
          input.PageDown => {
            if picker or menu { ov = overlay_step(ov, step, panel_ctx) }
          }
          input.Tab => {
            if ov.surface is overlay.Help {
              let total = tui_commands.help_categories().len() + 1
              ov = {...ov, category: (ov.category + 1) % total, selected: 0, window_start: 0}
            } else if ov.surface is overlay.Settings {
              let total = tui_commands.settings_categories().len()
              ov = {...ov, category: (ov.category + 1) % total, selected: 0}
            } else if ov.surface is overlay.Resume {
              let scope = if ov.category == 0 { 1 } else { 0 }
              let page = sessions.picker_page(cfg.home, workspace, scope, time.now(), session_id)
              resume_ids = page.ids
              panel_ctx = {...panel_ctx, sessions: page.items}
              ov = {...ov, category: scope, selected: 0}
            } else {
              consumed = false
            }
          }
          input.Insert(value) => {
            # Typing dismisses an info panel and goes to the composer.
            if info {
              ov = overlay.State()
              composer = input.insert(composer, value)
              dirty = true
            } else {
              consumed = picker
            }
          }
          input.Enter => {
            if ov.surface is overlay.Resume and !resume_ids.is_empty() {
              let target = resume_ids[ov.selected % resume_ids.len()]
              ov = overlay.State()
              if target == session_id {
                state = screen.apply(state, .ShowSystem("session", f"already in session {sessions.short_id(session_id)}"))
              } else {
                match resume_target({...cfg, model: model}, workspace, target) {
                  Ok(resumed) => {
                    session_id = resumed.session
                    session_ready = true
                    session_title = resumed.title
                    title_attempted = true
                    panel_ctx = {...panel_ctx, session_id: session_id, session_saved: true, turns: resumed.turns, rules: resumed.rules}
                    state = resumed_screen(resumed.entries, resumed.inputs, resumed.outputs, resumed.title)
                    view_scroll = 0
                    turn_calls = restored_calls(resumed.entries)
                    pager = {...pager, active: false, offset: 0, follow: true}
                  }
                  Err(reason) => {
                    state = screen.apply(state, .ShowNotice(reason))
                  }
                }
              }
            } else if ov.surface is overlay.Effort {
              let rows = overlay.filter_rows(catalog.effort_rows(panel_ctx.effort_levels), ov.query)
              if !rows.is_empty() {
                let row = rows[ov.selected % rows.len()]
                let levels = panel_ctx.effort_levels
                ov = overlay.State()
                wish = catalog.effort_choice(levels, row)
                effort_label = effort_label_of(cat, model, wish)
                let saved = if row == "default" { "auto" } else { row }
                match settings_file.set_effort(cfg.settings_home, saved) {
                  Ok(_) => { settings = {...settings, effort: saved} }
                  Err(cause) => { state = screen.apply(state, .ShowSystem("effort", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                }
                state = screen.apply(state, .ShowSystem("", f"Reasoning effort set to {row} for {model}"))
              }
            } else if ov.surface is overlay.Model {
              let list = panel_ctx.models
              if !list.is_empty() {
                let picked = list[ov.selected % list.len()]
                let info = catalog.model_for(cat, picked)
                let speed_offered = catalog.fast_available(info) or catalog.ultra_supported(route, info)
                if !info.levels.is_empty() {
                  # FX opens the inline effort column: the composer holds `/model <id> ` and
                  # the column lists `default` and the model's levels (`beginModelPickerOptions`).
                  ov = overlay.State()
                  let text = f"/model {picked} "
                  composer = input.replace(composer, text)
                  picker_untouched = true
                  picker_untouched_level = catalog.effort_label(info.levels, wish)
                  panel_ctx = {...panel_ctx, picker_model: picked, picker_levels: info.levels, picker_column: 2 + tui.cell_width(text)}
                  ov = overlay.State(surface: overlay.ModelEffort, selected: catalog.effort_row(info.levels, wish), query: "")
                } else if speed_offered {
                  # A model with no levels but a speed to pick opens the speed column at once.
                  ov = overlay.State()
                  let text = f"/model {picked} default "
                  composer = input.replace(composer, text)
                  picker_untouched = true
                  picker_untouched_level = "default"
                  let speeds = catalog.speed_rows(route, info)
                  let in_use = catalog.speed_label(route, info, fast_mode, ultrafast_mode)
                  var speed_index = 0
                  for index in range(speeds.len()) {
                    if speeds[index] == in_use { speed_index = index }
                  }
                  panel_ctx = {...panel_ctx, picker_model: picked, picker_levels: info.levels, picker_speeds: speeds, picker_column: 2 + tui.cell_width(text), picker_effort: ""}
                  ov = overlay.State(surface: overlay.ModelSpeed, selected: speed_index, query: "")
                } else {
                ov = overlay.State()
                let previous = model
                model = picked
                context_window = window_for(cat, picked, null)
                let next_fast = info.fast and fast_mode
                let next_ultra = false
                fast_mode = next_fast
                ultrafast_mode = next_ultra
                var write_error = ""
                match settings_file.set_model_pick(cfg.settings_home, cfg.provider, model, null, fast_mode, ultrafast_mode) {
                  Ok(_) => {}
                  Err(cause) => { write_error = cause.message }
                }
                var updated_models = settings.models
                updated_models[cfg.provider] = model
                settings = {...settings, provider: cfg.provider, models: updated_models, fast_mode: fast_mode, ultrafast_mode: ultrafast_mode}
                # XFX binds a session journal to its model, so a switch with committed turns
                # continues the conversation in a copy of the session under the new model.
                if session_ready and previous != model {
                  let turns = committed_turns(cfg.home, session_id)
                  if turns > 0 {
                    match random.secure_bytes(16) {
                      Ok(fresh_bytes) => {
                        let fresh = fresh_bytes.hex()
                        let source_id = session_id
                        let source_store = store.Store(home: cfg.home, id: source_id, workspace:, provider: cfg.provider, model: previous)
                        match store.fork(cfg.home, source_store, turns, fresh, session_title, model) {
                          Ok(forked) => {
                            # The continued session keeps its subagents: they are copied into the
                            # fork under the new model, as a `/fork` with the copies brings them.
                            match child.fork_children(cfg.home, source_id, fresh, forked.cut_ts) {
                              Ok(_) => {}
                              Err(cause) => { state = screen.apply(state, .ShowSystem("model picker", f"could not copy the session's subagents: {clip_text(cause.message, 120)}")) }
                            }
                            session_id = fresh
                            panel_ctx = {...panel_ctx, session_id: fresh, session_saved: true, turns: turns}
                          }
                          Err(cause) => {
                            state = screen.apply(state, .ShowSystem("model picker", f"could not continue the session under {model}: {clip_text(cause.message, 120)}"))
                          }
                        }
                      }
                      Err(_) => {}
                    }
                  }
                }
                effort_label = effort_label_of(cat, model, wish)
                let runs_at = catalog.effort_label(info.levels, wish)
                let speed = catalog.speed_label(route, info, fast_mode, ultrafast_mode)
                state = screen.apply(state, .ShowSystem("", f"Switched to {model} (effort: {runs_at}, speed: {speed})"))
                if !write_error.is_empty() {
                  state = screen.apply(state, .ShowSystem("model picker", f"failed to save settings: {clip_text(write_error, 120)}"))
                } else if cfg.model_override {
                  state = screen.apply(state, .ShowSystem("model picker", "saved to global settings (scope=global); fresh sessions here use higher-precedence model=process_override"))
                }
                models = catalog.model_ids(cat)
                panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                }
              }
            } else if ov.surface is overlay.ThemeList {
              let items = panel_ctx.themes
              if !items.is_empty() {
                # An argument typed after `/theme` is the theme named; an empty one takes
                # the highlighted row, as FX's argument completion does.
                let typed_line = composer.text.trim()
                let words = typed_line.split(" ")
                let typed_arg = if words.len() > 1 { words[1..words.len()].join(" ").trim() } else { "" }
                var picked = items[ov.selected % items.len()].name
                if !typed_arg.is_empty() {
                  picked = typed_arg
                  for item in items {
                    if item.name == typed_arg { picked = item.name }
                  }
                  if picked == typed_arg and !tui_themes.exists(cfg.settings_home, typed_arg) {
                    let matched = tui_commands.theme_match(items, typed_arg)
                    if matched >= 0 { picked = items[matched].name }
                  }
                }
                ov = overlay.State()
                composer = input.submit_with(composer, settings.prompt_history)
                let outcome = resolve_theme(cfg, picked, theme, palette)
                if !outcome.failure.is_empty() {
                  state = screen.apply(state, .ShowFailed(outcome.failure))
                } else {
                  theme = outcome.theme
                  palette = outcome.palette
                  state = screen.apply(state, .ShowNote(outcome.notice))
                  match settings_file.set_str(cfg.settings_home, ["theme"], theme) {
                    Ok(_) => { settings = {...settings, theme: theme} }
                    Err(cause) => { state = screen.apply(state, .ShowSystem("theme", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                  }
                }
                panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
              }
            } else if ov.surface is overlay.Fork {
              let prompts = panel_ctx.fork_prompts
              let at = ov.selected
              if active {
                ov = overlay.State()
                state = screen.apply(state, .ShowNote("/fork is available once the current turn finishes"))
              } else if session_ready and at <= prompts.len() {
                # A source with subagents the fork point includes asks FX's question first;
                # without any the fork happens on the row.
                var copyable = 0
                let source_store = store.Store(home: cfg.home, id: session_id, workspace:, provider: cfg.provider, model: model)
                match store.fork_point(cfg.home, source_store, at) {
                  Ok(point) => {
                    match child.children_at(cfg.home, session_id, point.cut_ts) {
                      Ok(found) => { copyable = found.len() }
                      Err(_) => {}
                    }
                  }
                  Err(_) => {}
                }
                if copyable > 0 {
                  ov = {...ov, question: copyable}
                } else {
                  ov = overlay.State()
                  let base_title = if session_title.is_empty() { "Untitled session" } else { session_title }
                  match fork_session(cfg, workspace, model, session_id, base_title, at, prompts, composer, false) {
                    Ok(forked) => {
                      session_id = forked.session
                      session_ready = true
                      title_attempted = true
                      session_title = forked.title
                      state = forked.screen
                      view_scroll = 0
                      turn_calls = restored_calls(forked.screen.entries)
                      pager = {...pager, active: false, offset: 0, follow: true}
                      composer = forked.composer
                      panel_ctx = {...panel_ctx, session_id: forked.session, session_saved: true, turns: forked.turns, rules: []}
                    }
                    Err(cause) => { state = screen.apply(state, .ShowSystem("session", f"Unable to fork the session: {clip_text(cause.message, 120)}")) }
                  }
                }
              }
            } else if menu {
              consumed = false
            }
          }
          else => { consumed = picker or info }
        }
        if consumed {
          dirty = true
          continue
        }
      }
      match key {
        input.Insert(value) => {
          composer = input.insert(composer, value)
          exit_armed = false
          dirty = true
        }
        input.Paste(value) => {
          composer = input.insert(composer, value)
          exit_armed = false
          dirty = true
        }
        input.Newline => {
          composer = input.newline(composer)
          exit_armed = false
          dirty = true
        }
        input.Enter => {
          exit_armed = false
          let typed = composer.text.trim()
          let was_slash = ov.surface is overlay.Slash
          let slash_selected = ov.selected
          composer = input.submit_with(composer, settings.prompt_history)
          ov = overlay.State()
          state = screen.clear_info(state)
          if !typed.is_empty() {
            if typed.starts_with("/") {
              var submitted = typed
              if was_slash {
                let matched = tui_commands.completions(typed)
                if !matched.is_empty() {
                  let picked = matched[slash_selected % matched.len()].name
                  if picked != typed { submitted = picked }
                }
              }
              if let perm = permissions_command(submitted) {
                match perm {
                  Show => {
                    ov = overlay.State(surface: overlay.Permissions)
                  }
                  Set(next) => {
                    mode = next
                    match settings_file.set_permission_mode(cfg.settings_home, pmode.mode_name(next)) {
                      Ok(_) => { settings = {...settings, permission_mode: pmode.mode_name(next)} }
                      Err(cause) => { state = screen.apply(state, .ShowSystem("permissions", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                    }
                    panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    state = screen.apply(state, .ShowNote(f"permissions: mode set to {pmode.mode_label(next)}"))
                  }
                  Reset => {
                    mode = pmode.Ask
                    match settings_file.set_permission_mode(cfg.settings_home, pmode.mode_name(pmode.Ask)) {
                      Ok(_) => { settings = {...settings, permission_mode: pmode.mode_name(pmode.Ask)} }
                      Err(cause) => { state = screen.apply(state, .ShowSystem("permissions", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                    }
                    panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    state = screen.apply(state, .ShowNote("permissions: permissions reset to ask, session grants cleared"))
                  }
                  Usage => {
                    state = screen.apply(state, .ShowSystem("permissions", "usage: /permissions [ask|auto|full-access|reset]"))
                  }
                }
              } else {
                let busy = active or pending_prompt != null
                match tui_commands.action(submitted) {
                  tui_commands.SessionList => {
                    match sessions.list(cfg.home, workspace) {
                      Ok(listing) => { state = screen.apply(state, .ShowNotice(sessions.render(listing, session_id).join("\n"))) }
                      Err(cause) => { state = screen.apply(state, .Errored(f"session listing failed: {clip_text(cause.message, 160)}")) }
                    }
                  }
                  tui_commands.ResumeSession(argument) => {
                    if argument.is_empty() {
                      if busy {
                        state = screen.apply(state, .ShowNotice("cannot switch sessions while a turn is running; cancel it first"))
                      } else {
                        let page = sessions.picker_page(cfg.home, workspace, 0, time.now(), session_id)
                        resume_ids = page.ids
                        panel_ctx = {...panel_ctx, sessions: page.items}
                        ov = overlay.State(surface: overlay.Resume)
                      }
                    } else if busy {
                      state = screen.apply(state, .ShowNotice("cannot switch sessions while a turn is running; cancel it first"))
                    } else {
                      var chosen = argument
                      if rx"^[0-9]{1,2}$".matches(argument) {
                        let page = sessions.picker_page(cfg.home, workspace, 0, time.now(), session_id)
                        let wanted = argument.parse_int() ?? 0
                        if wanted < 1 or wanted > page.ids.len() {
                          chosen = ""
                          state = screen.apply(state, .ShowNotice(f"no session {argument} in the listing; run /sessions"))
                        } else {
                          chosen = page.ids[wanted - 1]
                        }
                      }
                      if chosen == session_id {
                        state = screen.apply(state, .ShowSystem("session", f"already in session {sessions.short_id(session_id)}"))
                      } else if chosen == "" {
                      } else {
                      match resume_target({...cfg, model: model}, workspace, chosen) {
                        Ok(resumed) => {
                          session_id = resumed.session
                          session_ready = true
                          session_title = resumed.title
                          title_attempted = true
                          panel_ctx = {...panel_ctx, session_id: session_id, session_saved: true, turns: resumed.turns, rules: resumed.rules}
                          state = resumed_screen(resumed.entries, resumed.inputs, resumed.outputs, resumed.title)
                          view_scroll = 0
                          turn_calls = restored_calls(resumed.entries)
                          pager = {...pager, active: false, offset: 0, follow: true}
                        }
                        Err(reason) => {
                          state = screen.apply(state, .ShowNotice(reason))
                        }
                      }
                      }
                    }
                  }
                  tui_commands.NewSession => {
                    if busy {
                      state = screen.apply(state, .ShowNotice("cannot start a new session while a turn is running; cancel it first"))
                    } else {
                      match random.secure_bytes(16) {
                        Ok(fresh_bytes) => {
                          let fresh = fresh_bytes.hex()
                          session_id = fresh
                          session_ready = false
                          session_title = ""
                          title_attempted = false
                          first_prompt = ""
                          state = screen.empty()
                          view_scroll = 0
                          turn_calls = []
                          pager = {...pager, active: false, offset: 0, follow: true}
                          panel_ctx = {...panel_ctx, session_id: fresh, session_saved: false, turns: 0, grants: 0, rules: []}
                        }
                        Err(cause) => {
                          state = screen.apply(state, .Errored(f"new session failed: {clip_text(cause.message, 160)}"))
                        }
                      }
                    }
                  }
                  tui_commands.HelpMenu => { ov = overlay.State(surface: overlay.Help) }
                  tui_commands.SettingsMenu => {
                    settings = settings_file.load(cfg.settings_home)
                    theme_choices = tui_themes.catalog(cfg.settings_home)
                    panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    ov = overlay.State(surface: overlay.Settings)
                  }
                  tui_commands.ModelPicker => {
                    models = catalog.model_ids(cat)
                    panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    ov = overlay.State(surface: overlay.Model, selected: model_row(models, model))
                  }
                  tui_commands.EffortCommand(rest) => {
                    let info = catalog.model_for(cat, model)
                    let levels = info.levels
                    let argument = rest.trim()
                    if levels.is_empty() {
                      # FX's writeNoEffortLevelsNotice
                      state = screen.apply(state, .ShowNote(f"effort: {model} has no levels to choose from"))
                    } else if argument.is_empty() {
                      ov = overlay.State(surface: overlay.Effort, selected: catalog.effort_row(levels, wish))
                    } else {
                      # FX's ReasoningEffort.parse: auto/adaptive/default are the model's
                      # default, any valid level name is a level, any other word is not.
                      let named = catalog.valid_level(argument)
                      let is_default = catalog.is_default(argument)
                      let row = if is_default { "default" } else { argument }
                      let chosen = catalog.effort_choice(levels, row)
                      if is_default or (named and !chosen.is_empty()) {
                        wish = chosen
                        effort_label = effort_label_of(cat, model, wish)
                        let saved = if is_default { "auto" } else { argument }
                        match settings_file.set_effort(cfg.settings_home, saved) {
                          Ok(_) => { settings = {...settings, effort: saved} }
                          Err(cause) => { state = screen.apply(state, .ShowSystem("effort", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                        }
                        state = screen.apply(state, .ShowSystem("", f"Reasoning effort set to {row} for {model}"))
                      } else {
                        let offered = catalog.effort_rows(levels).join(", ")
                        let message = if named { f"{argument} is not available for {model}; levels: {offered}" } else { f"levels for {model}: {offered}" }
                        state = screen.apply(state, .ShowNote("effort: " + message))
                      }
                    }
                  }
                  tui_commands.FastCommand(rest) => {
                    let word = rest.trim().lower()
                    if word == "" or word == "on" or word == "off" {
                      let next = if word == "on" { true } else if word == "off" { false } else { !fast_mode }
                      let info = catalog.model_for(cat, model)
                      let available = catalog.fast_available(info)
                      if next == fast_mode or !next or available {
                        fast_mode = next
                        if fast_mode { ultrafast_mode = false }
                        if !cfg.model_override {
                          match settings_file.set_model_pick(cfg.settings_home, cfg.provider, model, null, fast_mode, ultrafast_mode) {
                            Ok(_) => {
                              var updated_models = settings.models
                              updated_models[cfg.provider] = model
                              settings = {...settings, fast_mode: fast_mode, ultrafast_mode: ultrafast_mode, models: updated_models}
                            }
                            Err(cause) => { state = screen.apply(state, .ShowSystem("fast", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                          }
                        }
                        let label = if fast_mode { "on" } else { "off" }
                        state = screen.apply(state, .ShowNote(f"fast: {label}"))
                      } else {
                        state = screen.apply(state, .ShowNote("fast: This model does not come with a fast mode."))
                      }
                    } else {
                      state = screen.apply(state, .ShowFailed("usage: /fast [on|off]"))
                    }
                  }
                  tui_commands.ThemeArgList => {
                    theme_choices = tui_themes.catalog(cfg.settings_home)
                    panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    composer = input.replace(composer, "/theme ")
                    ov = overlay.State(surface: overlay.ThemeList, selected: tui_commands.theme_row(theme_choices, theme), query: "/theme")
                  }
                  tui_commands.PickTheme(name) => {
                    let outcome = resolve_theme(cfg, name, theme, palette)
                    if !outcome.failure.is_empty() {
                      state = screen.apply(state, .ShowFailed(outcome.failure))
                    } else {
                      theme = outcome.theme
                      palette = outcome.palette
                      state = screen.apply(state, .ShowNote(outcome.notice))
                      match settings_file.set_str(cfg.settings_home, ["theme"], theme) {
                        Ok(_) => { settings = {...settings, theme: theme} }
                        Err(cause) => { state = screen.apply(state, .ShowSystem("theme", f"failed to save settings: {clip_text(cause.message, 120)}")) }
                      }
                      panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
                    }
                  }
                  tui_commands.AgentsMenu => { ov = overlay.State(surface: overlay.Agents) }
                  tui_commands.SkillsMenu => { ov = overlay.State(surface: overlay.Skills) }
                  tui_commands.McpPanel => { ov = overlay.State(surface: overlay.Mcp) }
                  tui_commands.StatusPanel => { ov = overlay.State(surface: overlay.StatusInfo) }
                  tui_commands.PermissionsAction => { ov = overlay.State(surface: overlay.Permissions) }
                  tui_commands.ForkMenu => {
                    var prompts: List[Str] = []
                    if session_ready {
                      match store.fork_prompts(cfg.home, session_id) {
                        Ok(found) => { prompts = found }
                        Err(_) => {}
                      }
                    }
                    if prompts.is_empty() {
                      state = screen.apply(state, .ShowNote("nothing to fork yet"))
                    } else {
                      panel_ctx = {...panel_ctx, fork_prompts: prompts}
                      ov = overlay.State(surface: overlay.Fork, selected: prompts.len())
                    }
                  }
                  tui_commands.CompactRun(instructions) => {
                    if active {
                      state = screen.apply(state, .ShowNotice("cannot compact while a turn is running"))
                    } else if !session_ready {
                      state = screen.apply(state, .ShowInfo("No context to compact."))
                    } else {
                      pending_compact = instructions
                    }
                  }
                  tui_commands.RenameSession(argument) => {
                    if session_title.is_empty() or panel_ctx.turns == 0 {
                      state = screen.apply(state, .ShowSystem("session", "nothing to name yet: send a message first"))
                    } else if !argument.is_empty() {
                      session_title = argument
                      state = screen.apply(state, .ShowSystem("session", f"named {argument}"))
                    } else {
                      state = screen.apply(state, .ShowSystem("session", f"session is named {session_title}"))
                    }
                  }
                  tui_commands.QuitApp => { running = false; request_cancel(control, active_dir, session_id) }
                  tui_commands.VersionInfo => { state = screen.apply(state, .ShowSystem("version", identity.VERSION)) }
                  tui_commands.ClearScreen => {
                    state = screen.restore([], state.usage, true)
                    view_scroll = 0
                    turn_calls = []
                    pager = {...pager, active: false, offset: 0, follow: true}
                  }
                  tui_commands.ResetContext => { state = screen.apply(state, .ShowInfo("No context to compact.")) }
                  tui_commands.UnsupportedCommand(name) => { state = screen.apply(state, .ShowSystem("command", f"{name} is not available in xfx")) }
                  tui_commands.UnknownCommand => { state = screen.apply(state, .ShowSystem("command", "Unknown command. Try /help.")) }
                  tui_commands.PlainPrompt => {}
                }
              }
            } else {
              if active {
                # Steering: the typed text becomes a prompt row and supersedes the in-flight request.
                if let dir = active_dir {
                  let _ = (dir / "steer").write_atomic(typed)
                }
                state = screen.apply(state, .Steer(typed))
              } else {
                let text = explicit_prompt(skill_listing, typed) ?? typed
                pending_prompt = text
                state = screen.apply(state, .Submitted(typed))
              }
            }
          }
          dirty = true
        }
        input.Interrupt => {
          if exit_armed {
            running = false
            request_cancel(control, active_dir, session_id)
          } else if active {
            request_cancel(control, active_dir, session_id)
            exit_armed = true
            dirty = true
          } else {
            composer = input.clear(composer)
            exit_armed = true
            dirty = true
          }
        }
        input.Eof => {
          if !active and composer.text.is_empty() {
            running = false
            request_cancel(control, active_dir, session_id)
          }
        }
        input.Editor => {
          exit_armed = false
          if composer.position >= 0 {
            state = screen.apply(state, .ShowNotice("external editing requires a plain draft; leave history browsing first"))
          } else {
            term.restore_raw(0, saved) ?? { |cause| return Err(cause) }
            term.leave_screen(1) ?? { |cause| return Err(cause) }
            let outcome = editor.edit(composer.text)
            let _ = term.enter_raw(0) ?? { |cause| return Err(cause) }
            term.enter_screen(1) ?? { |cause| return Err(cause) }
            for signal in unix.take_signals() ?? { |_| [] } {
              if signal != "INT" and signal != "QUIT" { editor_signals += [signal] }
            }
            size = term.window(1)
            match outcome {
              editor.Edited(text) => {
                composer = input.replace(composer, text)
              }
              editor.Canceled => {}
              editor.Failed(failure) => {
                state = screen.apply(state, .ShowNotice(editor.message(failure)))
              }
            }
          }
          dirty = true
        }
        input.PageUp => {
          composer = input.page_vertical(composer, view.input_width(size.cols), page_rows(size.rows), true)
          exit_armed = false
          dirty = true
        }
        input.PageDown => {
          composer = input.page_vertical(composer, view.input_width(size.cols), page_rows(size.rows), false)
          exit_armed = false
          dirty = true
        }
        input.Escape => {
          if active {
            let now = time.monotonic() ?? 0
            let armed = state.interrupt_armed and interrupt_at != null and now < interrupt_at + INTERRUPT_WINDOW_NS
            if armed {
              # The second Esc inside the window interrupts the turn.
              request_cancel(control, active_dir, session_id)
              interrupt_at = null
            } else {
              # The first Esc arms the interrupt hint for one second; the animation edge paints it.
              interrupt_at = now
              state = screen.apply(state, .InterruptArmed)
            }
          } else if exit_armed {
            exit_armed = false
            dirty = true
          }
        }
        input.BackTab => {
          mode = pmode.mode_cycle(mode)
          match settings_file.set_permission_mode(cfg.settings_home, pmode.mode_name(mode)) {
            Ok(_) => { settings = {...settings, permission_mode: pmode.mode_name(mode)} }
            Err(_) => {}
          }
          panel_ctx = refresh_panel(panel_ctx, settings, cat, route, model, wish, fast_mode, ultrafast_mode, context_window, mode, theme, theme_choices)
          state = screen.apply(state, .ShowNote(""))
          exit_armed = false
          dirty = true
        }
        input.Up => {
          composer = input.move_vertical(composer, view.input_width(size.cols), true)
          exit_armed = false
          dirty = true
        }
        input.Down => {
          composer = input.move_vertical(composer, view.input_width(size.cols), false)
          exit_armed = false
          dirty = true
        }
        else => {
          composer = input.apply(composer, key)
          exit_armed = false
          dirty = true
        }
      }
      if !(key is input.Enter) and !(key is input.Up) and !(key is input.Down) {
        let next = completion_state(composer.text, theme, panel_ctx.themes)
        if !(next.surface is overlay.None) or ov.surface is overlay.Slash or ov.surface is overlay.ThemeList {
          ov = next
        }
      }
    }

    # The turn clock freezes while an approval or question panel waits on the person.
    if wait_started != null and state.permission == null and state.question == null {
      let now = time.monotonic() ?? 0
      let started = wait_started ?? now
      if now > started { wait_total += now - started }
      wait_started = null
      blink_anchor = now
    }

    # The activity row's elapsed second and marker blink follow the stream's clock (FX's
    # activity blink: the marker relights when the seconds digit advances). The edge cadence
    # (650 ms first, then 500 ms) keeps every checkpoint's quiet window (400 ms or 350 ms) clear
    # of an edge, so the captured FX phases reproduce deterministically. An armed interrupt hint
    # shows at the next animation edge.
    if active and state.permission == null and state.question == null {
      let now = time.monotonic() ?? turn_started
      let anchor = blink_anchor ?? turn_started
      let blinking = if now > anchor { now - anchor } else { 0 }
      # FX's marker is lit at the start and relights when the seconds digit advances; each 500 ms
      # edge alternates the marker and every second edge advances the second. The first edge is
      # held to 650 ms so a checkpoint's 400 ms quiet window always ends before it.
      var slot = 0
      var seconds = 0
      if blinking >= 650000000 {
        let edge = (blinking - 650000000) / 500000000
        slot = 1 + edge
        seconds = (edge + 1) / 2
      }
      let blink = (slot % 2) == 0
      if let current = state.activity {
        if current.seconds != seconds or current.blink != blink {
          state = screen.apply(state, .Heartbeat(seconds, blink))
          dirty = true
        }
      }
      if state.interrupt_armed and interrupt_at != null {
        if now >= interrupt_at + INTERRUPT_WINDOW_NS {
          interrupt_at = null
          state = screen.apply(state, .InterruptDisarmed)
          dirty = true
        }
      }
    }

    if !active and running and pending_compact != null {
      let instructions = pending_compact
      pending_compact = null
      let s = store.Store(home: cfg.home, id: session_id, workspace:, provider: cfg.provider, model: model)
      match store.history(s) {
        Ok(history) => {
          if history.is_empty() {
            state = screen.apply(state, .ShowInfo("No context to compact."))
          } else {
            active = true
            active_dir = null
            compact_started = time.monotonic() ?? 0
            state = screen.apply(state, .ShowSystem("context", f"Compaction can drop the saved thinking of {cfg.model}, so the next reply may miss some context. Press Esc to cancel."))
            queue.push(Compact(CompactionWork(session: session_id, workspace:, instructions:, model: model)))
          }
        }
        Err(cause) => {
          state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
        }
      }
      dirty = true
    }

    if !active and running and pending_prompt != null {
      let text = pending_prompt
      pending_prompt = null
      if first_prompt.is_empty() { first_prompt = text }
      if settings.session_titles and !title_attempted and panel_ctx.turns == 0 and session_title.is_empty() and tui_title.eligible(text) {
        title_attempted = true
        queue.push(Title(TitleWork(session: session_id, workspace:, prompt: text, model: model)))
      }
      if !session_ready {
        if let Err(cause) = store.begin(cfg.home, workspace, session_id, cfg.provider, model, false) {
          state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
          dirty = true
        } else {
          session_ready = true
        }
      }
      if session_ready {
        let ask_effort = turn_effort(route, cat, model, wish)
        let ask_fast = catalog.fast_mark(catalog.model_for(cat, model), fast_mode)
        let ask_ultrafast = catalog.ultrafast_mark(route, catalog.model_for(cat, model), ultrafast_mode)
        match make_ask({...cfg, model: model, effort: ask_effort}, workspace, session_id, text, context_text, mode, ask_effort, ask_fast, ask_ultrafast) {
          Ok(ask) => {
            turn_seq += 1
            turn_started = time.monotonic() ?? 0
            blink_anchor = null
            wait_started = null
            wait_total = 0
            interrupt_at = null
            let dir = control / f"turn-{turn_seq}"
            let _ = dir.mkdir()
            let events = dir / "events.jsonl"
            let _ = events.write_atomic("")
            event_file = events
            event_seen = 0
            active = true
            active_dir = dir
            queue.push(Turn(ask, dir))
          }
          Err(cause) => {
            state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
            dirty = true
          }
        }
      }
    }

    if state.permission == null {
      if let dir = active_dir {
        let request_path = dir / "request.json"
        if request_path.exists() ?? false {
          let raw = request_path.read_text() ?? ""
          if let Ok(decoded) = json.decode(raw) {
            if let Ok(fields) = decoded.require(Map[Any]) {
              let id = field_text(fields, "id")
              if !id.is_empty() {
                if wait_started == null { wait_started = time.monotonic() ?? 0 }
                state = screen.apply(state, .ApprovalAsked(approval_of(fields, workspace)))
                dirty = true
              }
            }
          }
        }
      }
    }

    if state.question == null {
      if let dir = active_dir {
        let question_path = dir / "question.json"
        if question_path.exists() ?? false {
          let raw = question_path.read_text() ?? ""
          if let Ok(decoded) = json.decode(raw) {
            if let Ok(fields) = decoded.require(Map[Any]) {
              let id = field_text(fields, "id")
              if !id.is_empty() {
                if wait_started == null { wait_started = time.monotonic() ?? 0 }
                state = screen.apply(state, .QuestionAsked(question_of(fields)))
                dirty = true
              }
            }
          }
        }
      }
    }

    # FX opens the alternate screen with mouse tracking for the full-screen file review and
    # leaves it before the next normal frame (app_lifecycle.zig enterAlternateScreen).
    let review_now = review_active(state)
    if review_now and !review_screen {
      term.write(1, "\u{1b}[?1049h") ?? { |cause| return Err(cause) }
      term.write(1, "\u{1b}[?1000h\u{1b}[?1006h") ?? { |cause| return Err(cause) }
      review_screen = true
      dirty = true
    } else if !review_now and review_screen {
      term.write(1, "\u{1b}[?1000l\u{1b}[?1006l\u{1b}[?1049l") ?? { |cause| return Err(cause) }
      review_screen = false
      dirty = true
    }
    if dirty {
      let painted = paint(size, state, composer, chrome_now(cfg, mode, theme, palette, workspace, ModelState(catalog: cat, route:, model:, wish:, fast_mode:, ultrafast_mode:, context_window:), settings, session_title, workspace_branch, ov, panel_ctx), exit_armed, ov, panel_ctx, view_scroll, paint_rows, pager, turn_calls)
      view_scroll = painted.scroll_top
      paint_rows = painted.rows
      pager = {...pager, offset: painted.offset, max_offset: painted.max_offset}
    }

    # Exiting stops the loop even while an abandoned title request or turn worker is pending.
    if !running { break }

    if running or active {
      if !polling {
        polling = true
        queue.push(Poll(pending))
      }
    }
  }
  if pager.active { let _ = term.write(1, "\u{1b}[?1049l") }
  Ok(stop_signal)
}
