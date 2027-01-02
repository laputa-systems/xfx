##! FX's inline menus, pickers and info panels for the terminal UI.
##!
##! Every surface lays out the rows FX's footer draws between its two dividers
##! for the same state: the slash completion menu (`menu_frame.zig`,
##! `slashCompletionCommandColumnWidth`), the /theme argument list
##! (`composeSlashCompletionOptionRow`), the /help and /settings menus
##! (`help_menu_presentation.zig`, `settings_menu_presentation.zig`), the
##! /model, /agents, /skills and /mcp pickers (their presentations), the
##! /resume and /fork menus (`resume_menu_presentation.zig`,
##! `fork_menu_presentation.zig`) and the /permissions and /status info
##! panels (`info_panel_presentation.zig`).
use tui
use tui.catalog
use tui.commands
use tui.style

## Which surface owns the footer's panel area.
export enum Surface { None, Slash, ThemeList, Help, Settings, Model, Agents, Skills, Mcp, Permissions, StatusInfo, Resume, Fork, Effort, ModelEffort, ModelSpeed }

## One listed session row of the /resume picker: title and right-hand cluster.
export type SessionItem = {title: Str, detail: Str}

## The runtime values the panels and pickers draw.
export type Context = {
  model: Str = "",
  mode_label: Str = "auto",
  session_id: Str = "",
  session_saved: Bool = false,
  auth: Str = "none",
  workspace: Str = "",
  turns: Int = 0,
  grants: Int = 0,
  steps: Str = "unlimited",
  build: Str = "",
  rules: List[Str] = [],
  sessions: List[SessionItem] = [],
  fork_prompts: List[Str] = [],
  theme: Str = "fx",
  themes: List[commands.Theme] = [],
  settings: List[commands.Setting] = [],
  models: List[Str] = [],
  catalog_note: Str = catalog.PROFILE_NOTE,
  slash_categories: Bool = true,
  # The current model's reasoning effort levels and the effort wish in use (empty for the
  # model's own default), as the /effort menu and the settings row show them.
  effort_levels: List[Str] = [],
  effort_wish: Str = "",
  # The current model's Fast and Ultrafast support (the settings rows' off/on options).
  fast_supported: Bool = false,
  ultrafast_supported: Bool = false,
  # The /model picker's inline columns: the model picked, the cell column the column
  # starts at, the picked model's levels and the speed labels it offers.
  picker_model: Str = "",
  picker_column: Int = 0,
  picker_levels: List[Str] = [],
  picker_speeds: List[Str] = [],
  # The effort wish the speed column's statusline preview shows.
  picker_effort: Str = "",
}

## What the open surface shows and which row it selects; `question` is FX's fork question:
## how many of the source's subagents the fork may bring, 0 when it is not asking.
export type State = {
  surface: Surface = None,
  selected: Int = 0,
  category: Int = 0,
  window_start: Int = 0,
  query: Str = "",
  question: Int = 0,
}

## One composed panel: its rows between the dividers, its hint text (empty
## means the statusline shows on the hint row) and whether the composer stays.
export type Panel = {rows: List[List[style.Span]], hint: Str, composer: Bool}

## The open surface and the runtime values it draws.
export type Activation = {state: State, ctx: Context}

const LIST_CAP = 8
const COLUMN_GAP = 4
const MENU_GAP = 6
const NARROW_GAP = 2
const MIN_FLEX = 16
const VALUE_GAP = 4
const MIN_VALUE_WIDTH = 24
const MAX_MODEL_PICKER_ROWS = 6
const MAX_MODEL_VISIBLE = 20

## The cells FX's appendSingleLineEllipsized draws: the text, or a prefix ending in `…`.
export pure ellipsize(text: Str, width: Int) -> Str {
  return text when width <= 0 or style.cells(text) <= width
  return "…" when width == 1
  tui.cell_clip(text, width - 1) + "…"
}

# Spaces to pad a row up to a cell column.
pure pad_to(row: style.Row, col: Int) -> style.Row {
  let used = style.row_width(row)
  if used >= col { return row }
  style.extend(row, style.spaces(col - used))
}

## The picker row budget FX gives an inline surface at this terminal height.
export pure row_budget(height: Int, cap: Int) -> Int {
  var available = height - 10
  if available < 1 { available = 1 }
  return cap when cap < available
  available
}

## Where an edge-scrolled window starts so the selection stays visible.
export pure window_start(current: Int, count: Int, selected: Int, rows: Int) -> Int {
  if count <= 0 or rows <= 0 { return 0 }
  if count <= rows { return 0 }
  var start = current
  if start > count - rows { start = count - rows }
  if start < 0 { start = 0 }
  if selected < start { start = selected }
  if selected >= start + rows { start = selected + 1 - rows }
  start
}

## Rows a list shows when it spends one on `↓ N more` if items follow.
export pure visible_with_more(count: Int, rows: Int) -> Int {
  return rows - 1 when count > rows and rows > 1
  return count when count < rows
  rows
}

pure max_len(values: List[Str]) -> Int {
  var widest = 0
  for value in values {
    let width = style.cells(value)
    if width > widest { widest = width }
  }
  widest
}

# Column widths of a three-column menu frame after FX's fitColumns: the gap
# shrinks first, then the last column drops for the flex column, then the flex
# column clips.
type Columns = {widths: List[Int], gap: Int, drawn: Int}

pure needed_width(widths: List[Int], gap: Int, columns: Int) -> Int {
  var total = 0
  var drawn = 0
  for index in range(columns) {
    if widths[index] == 0 { continue }
    total += widths[index]
    drawn += 1
  }
  return total when drawn == 0
  total + gap * (drawn - 1)
}

pure fit_columns(widths_in: List[Int], available: Int) -> Columns {
  var widths = widths_in
  var gap = MENU_GAP
  var columns = widths.len()
  while gap > NARROW_GAP and needed_width(widths, gap, columns) > available { gap -= 1 }
  if needed_width(widths, gap, columns) > available {
    let excess = needed_width(widths, gap, columns) - available
    if columns > 1 and widths[1] > 0 and widths[1] - excess < MIN_FLEX {
      columns -= 1
    }
    if needed_width(widths, gap, columns) > available {
      let cut = needed_width(widths, gap, columns) - available
      widths[1] = if widths[1] > cut { widths[1] - cut } else { 0 }
    }
  }
  Columns(widths:, gap:, drawn: columns)
}

# One menu_frame item row: indent, then each non-empty column clipped to its
# width, with the gaps and trailing spaces drawn in the row's style.
pure menu_item_row(cells_of: List[Str], fit: Columns, selected: Bool, palette: commands.Palette, width: Int) -> style.Row {
  let budget = if width > 0 { width - 1 } else { 0 }
  let indent = if budget > 2 { 2 } else { 0 }
  let st = if selected { palette.selected } else { palette.dim }
  var row = style.empty_row()
  row = style.append(row, " ".repeat(indent) ?? "", st)
  var last = -1
  for index in range(fit.drawn) {
    if fit.widths[index] > 0 { last = index }
  }
  var start = indent
  for index in range(fit.drawn) {
    if fit.widths[index] == 0 { continue }
    if start >= budget { break }
    let cell = cells_of[index]
    if !cell.is_empty() {
      let current = style.row_width(row)
      if current < start { row = style.append(row, " ".repeat(start - current) ?? "", st) }
      let room = budget - start
      let cell_budget = if index == last { room } else if fit.widths[index] < room { fit.widths[index] } else { room }
      row = style.append(row, ellipsize(cell, cell_budget), st)
    }
    start += fit.widths[index] + fit.gap
  }
  row
}

# The slash menu: title, blank, up to five rows and `↓ N more`, from picker_presentation.zig.
pure slash_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel? {
  let items = commands.completions(state.query)
  return null when items.is_empty()
  let budget = row_budget(height, LIST_CAP)
  let header = if budget > 2 { 2 } else { 0 }
  let list_cap = if budget > 2 { budget - 2 } else { budget }
  let list_rows = if list_cap < 1 { 1 } else { list_cap }
  let count = items.len()
  let selected = state.selected % count
  let visible = visible_with_more(count, list_rows)
  let start = window_start(state.window_start, count, selected, visible)
  var hidden = count - (start + visible)
  if hidden < 0 { hidden = 0 }
  let names = [item.name for item in items]
  let descriptions = [item.description for item in items]
  let categories = [item.category for item in items]
  # Slash menu categories off hides the category column, as FX's `include_metadata`.
  let widths = if ctx.slash_categories { [max_len(names), max_len(descriptions), max_len(categories)] } else { [max_len(names), max_len(descriptions)] }
  let budget_cols = if width > 0 { width - 1 } else { 0 }
  let indent = if budget_cols > 2 { 2 } else { 0 }
  let fit = fit_columns(widths, budget_cols - indent)
  var rows: List[List[style.Span]] = []
  if header > 0 {
    rows += [style.span("commands", palette.dim)]
    rows += [style.empty_row()]
  }
  var list_index = 0
  while list_index < list_rows {
    if list_index < visible {
      let item = items[start + list_index]
      let cells_of = if ctx.slash_categories { [item.name, item.description, item.category] } else { [item.name, item.description] }
      rows += [menu_item_row(cells_of, fit, start + list_index == selected, palette, width)]
    } else if list_index + 1 == list_rows and hidden > 0 {
      var row = style.empty_row()
      row = style.append(row, " ".repeat(indent) ?? "", palette.dim)
      row = style.append(row, f"↓ {hidden} more", palette.dim)
      rows += [row]
    } else {
      rows += [style.empty_row()]
    }
    list_index += 1
  }
  Panel(rows:, hint: "↑↓ navigate     enter use     esc close", composer: true)
}

# The /theme argument list: a plain list under the argument column, scrolled to the
# selected row with a `↓ N more` row when the list overflows (FX's argument completion list,
# capped at the six rows `max_model_picker_rows` keeps).
pure theme_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel {
  let items = ctx.themes
  let count = items.len()
  return Panel(rows: [], hint: "", composer: true) when count == 0
  let budget = active_list_budget(height)
  let visible = visible_with_more(count, budget)
  let selected = state.selected % count
  let start = window_start(state.window_start, count, selected, visible)
  var hidden = count - (start + visible)
  if hidden < 0 { hidden = 0 }
  let label_col = 9
  let labels = [item.name for item in items]
  let command_width = max_len(labels) + 2
  let description_col = label_col + command_width
  var rows: List[List[style.Span]] = []
  for offset in range(visible) {
    let item = items[start + offset]
    let is_selected = start + offset == selected
    var row = style.empty_row()
    row = pad_to(row, label_col)
    row = style.append(row, ellipsize(item.name, width - label_col), if is_selected { palette.selected } else { palette.dim })
    row = pad_to(row, description_col)
    let description = if item.name == ctx.theme { item.description + " · current" } else { item.description }
    let room = if width > description_col { width - description_col } else { 1 }
    row = style.append(row, ellipsize(description, room), palette.dim)
    rows += [row]
  }
  if hidden > 0 {
    var row = style.empty_row()
    row = pad_to(row, label_col)
    row = style.append(row, ellipsize(f"↓ {hidden} more", width - label_col), palette.dim)
    rows += [row]
  }
  Panel(rows:, hint: "", composer: true)
}

# The rows an argument list under the composer shows: the terminal's height less the
# composer, divider, statusline and banner rows, capped at FX's six-row list picker.
pure active_list_budget(height: Int) -> Int {
  let available = height - 5
  return 1 when available < 1
  return MAX_MODEL_PICKER_ROWS when MAX_MODEL_PICKER_ROWS < available
  available
}

# A category tab: the active tab is `[name]` in the selected style, the others dim.
pure append_tab(row: style.Row, label: Str, active: Bool, palette: commands.Palette) -> style.Row {
  let text = if active { "[" + label + "]" } else { label }
  style.append(row, text, if active { palette.selected } else { palette.dim })
}

# The /help header row, packed with an ellipsis when the tabs do not fit (help_menu_presentation.zig).
pure help_header(count: Int, active_index: Int, categories: List[Str], width: Int, palette: commands.Palette) -> style.Row {
  let title = f"Commands {count}"
  var wide = style.append(style.empty_row(), title, palette.selected)
  wide = style.append(wide, "  ", style.plain())
  wide = append_tab(wide, "All", active_index == 0, palette)
  for index in range(categories.len()) {
    wide = style.append(wide, "  ", style.plain())
    wide = append_tab(wide, categories[index], active_index == index + 1, palette)
  }
  if style.cells(style.row_text(wide)) <= width { return wide }
  let category_count = categories.len() + 1
  var prefix_count = category_count - 1
  while prefix_count > 0 {
    var packed_row = style.append(style.empty_row(), title, palette.selected)
    for index in range(prefix_count) {
      packed_row = style.append(packed_row, "  ", style.plain())
      let label = if index == 0 { "All" } else { categories[index - 1] }
      packed_row = append_tab(packed_row, label, active_index == index, palette)
    }
    packed_row = style.append(packed_row, "  ", style.plain())
    packed_row = style.append(packed_row, "…", palette.dim)
    if active_index >= prefix_count {
      packed_row = style.append(packed_row, "  ", style.plain())
      let active_label = if active_index == 0 { "All" } else { categories[active_index - 1] }
      packed_row = append_tab(packed_row, active_label, true, palette)
    }
    if style.cells(style.row_text(packed_row)) <= width { return packed_row }
    prefix_count -= 1
  }
  let active_label = if active_index == 0 { "All" } else { categories[active_index - 1] }
  var compact = style.append(style.empty_row(), title, palette.selected)
  compact = style.append(compact, "  ", style.plain())
  compact = append_tab(compact, active_label, true, palette)
  if style.cells(style.row_text(compact)) <= width { return compact }
  append_tab(style.empty_row(), active_label, true, palette)
}

# The /help overlay: Commands N with category tabs and rows without metadata.
pure help_panel(state: State, palette: commands.Palette, width: Int, height: Int) -> Panel {
  let categories = commands.help_categories()
  let active = state.category
  let category = if active <= 0 or active > categories.len() { "" } else { categories[active - 1] }
  let items = commands.help_items(category)
  let count = items.len()
  let budget = row_budget(height, 22)
  let show_header = budget > 2
  let header_rows = if show_header { 2 } else { 0 }
  let body_budget = if show_header { budget - 2 } else { budget }
  let selected = if count == 0 { 0 } else { state.selected % count }
  var first_item = state.window_start
  if count > 0 and first_item > count - 1 { first_item = count - 1 }
  if selected < first_item { first_item = selected }
  var visible = 0
  while visible < body_budget and first_item + visible < count and visible < 20 { visible += 1 }
  while count > 0 and selected >= first_item + visible and first_item < selected {
    first_item += 1
    visible = 0
    while visible < body_budget and first_item + visible < count and visible < 20 { visible += 1 }
  }
  var rows: List[List[style.Span]] = []
  if show_header {
    rows += [help_header(count, active, categories, width, palette)]
    rows += [style.empty_row()]
  }
  if count == 0 {
    rows += [style.span(ellipsize("No commands found.", width), palette.dim)]
    return Panel(rows:, hint: "↑↓ navigate     tab category     enter open     esc close", composer: true)
  }
  let indent = if width > 2 { 2 } else { 0 }
  let widest = max_len([item.name for item in items])
  let description_col = if indent + widest + 4 < width { indent + widest + 4 } else { width }
  let gutter = if description_col >= indent + 4 { 4 } else { 0 }
  for offset in range(visible) {
    let index = first_item + offset
    let item = items[index]
    let is_selected = index == selected
    let st = if is_selected { palette.selected } else { palette.dim }
    var row = style.append(style.empty_row(), " ".repeat(indent) ?? "", style.plain())
    row = style.append(row, ellipsize(item.name, description_col - indent - gutter), st)
    row = pad_to(row, description_col)
    let room = if width > description_col { width - description_col } else { 1 }
    row = style.append(row, ellipsize(item.description, room), st)
    rows += [row]
  }
  Panel(rows:, hint: "↑↓ navigate     tab category     enter open     esc close", composer: true)
}

# The /settings overlay: Settings 15, category tabs and label/value rows.
pure settings_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel {
  let categories = commands.settings_categories()
  var active = state.category
  if active < 0 or active >= categories.len() { active = 0 }
  let items = ctx.settings
  let budget = row_budget(height, 17)
  let show_header = budget > 2
  var rows: List[List[style.Span]] = []
  if show_header {
    var header = style.append(style.empty_row(), f"Settings {items.len()}", palette.selected)
    for index in range(categories.len()) {
      header = style.append(header, "  ", style.plain())
      header = append_tab(header, categories[index], index == active, palette)
    }
    rows += [header]
    rows += [style.empty_row()]
  }
  let labels = [item.label for item in items]
  let indent = if width > 2 { 2 } else { 0 }
  let roomy = indent + max_len(labels) + VALUE_GAP
  let value_col = if roomy < width { roomy } else { width }
  if items.is_empty() { return Panel(rows: rows, hint: "↑↓ navigate     tab category     ←→ change     esc close", composer: true) }
  let body_budget = if show_header { budget - 2 } else { budget }
  let selected = state.selected % items.len()
  var offset = 0
  while offset < items.len() and offset < body_budget {
    let item = items[offset]
    let is_selected = offset == selected
    let st = if is_selected { palette.selected } else { palette.dim }
    var row = style.append(style.empty_row(), " ".repeat(indent) ?? "", style.plain())
    row = style.append(row, ellipsize(item.label, value_col - indent), st)
    row = pad_to(row, value_col)
    if item.options.is_empty() {
      let room = if width > value_col { width - value_col } else { 1 }
      row = style.append(row, ellipsize(item.value, room), palette.selected)
    } else {
      for index in range(item.options.len()) {
        let before = style.row_width(row)
        if before >= width { break }
        if index > 0 {
          let gap = if width - before < 2 { width - before } else { 2 }
          row = style.extend(row, style.spaces(gap))
        }
        let option = item.options[index]
        let current = option.lower() == item.value.lower()
        let used = style.row_width(row)
        let room = if width > used { width - used } else { 1 }
        row = style.append(row, ellipsize(option, room), if current { palette.selected } else { palette.dim })
        if style.row_width(row) >= width { break }
      }
    }
    rows += [row]
    offset += 1
  }
  Panel(rows:, hint: "↑↓ navigate     tab category     ←→ change     esc close", composer: true)
}

# The /model picker: `models < All >`, the provider catalog's model rows with the selected
# one bold, and the catalog note (FX's `model_menu_presentation`).
pure model_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel {
  var rows: List[List[style.Span]] = []
  var title = style.append(style.empty_row(), "models", palette.dim)
  title = style.append(title, "   ", style.plain())
  title = style.append(title, "< All >", palette.selected)
  rows += [title]
  rows += [style.empty_row()]
  let count = ctx.models.len()
  if count > 0 {
    var visible = height - 6
    if visible < 1 { visible = 1 }
    if visible > MAX_MODEL_VISIBLE { visible = MAX_MODEL_VISIBLE }
    if visible > count { visible = count }
    let selected = state.selected % count
    let start = window_start(state.window_start, count, selected, visible)
    for offset in range(visible) {
      let index = start + offset
      var item = style.append(style.empty_row(), "  ", style.plain())
      item = style.append(item, ellipsize(ctx.models[index], width - 2), if index == selected { palette.selected } else { palette.dim })
      rows += [item]
    }
  }
  rows += [style.empty_row()]
  if !ctx.catalog_note.is_empty() {
    var note = style.append(style.empty_row(), "  ", palette.dim)
    note = style.append(note, ellipsize(ctx.catalog_note, width - 2), palette.dim)
    rows += [note]
  }
  Panel(rows:, hint: "↑↓ navigate     enter use     esc close", composer: true)
}

## The rows a picker column lists for its query: a typed query keeps the rows whose label
## holds the query's characters in order, case-insensitively (FX's fuzzy matcher keeps the
## same order; its ranking and word tiers are not modelled).
export pure filter_rows(rows: List[Str], query: Str) -> List[Str] {
  let wanted = query.trim().lower()
  return rows when wanted.is_empty()
  var out: List[Str] = []
  for row in rows {
    if matches_in_order(row.lower(), wanted) { out += [row] }
  }
  out
}

pure matches_in_order(text: Str, query: Str) -> Bool {
  var at = 0
  let total = text.count_chars()
  for index in range(query.count_chars()) {
    let ch = query[index..index + 1]
    var found = false
    loop {
      break when at >= total
      let candidate = text[at..at + 1]
      at += 1
      if candidate == ch {
        found = true
        break
      }
    }
    return false unless found
  }
  true
}

# The /effort menu: `Effort N  <model>`, then `default` and the model's levels with the one
# in use marked `current` (FX's `effort_menu_presentation.zig`). The composer text filters it.
pure effort_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel {
  let all = catalog.effort_rows(ctx.effort_levels)
  let items = filter_rows(all, state.query)
  var rows: List[List[style.Span]] = []
  let title = f"Effort {all.len()}"
  var header = style.append(style.empty_row(), ellipsize(title, width), palette.selected)
  let title_width = style.cells(title)
  if !ctx.model.is_empty() and title_width + 2 < width {
    header = style.append(header, "  ", style.plain())
    header = style.append(header, ellipsize(ctx.model, width - title_width - 2), palette.dim)
  }
  rows += [header]
  rows += [style.empty_row()]
  if items.is_empty() {
    rows += [style.span(ellipsize("No levels found.", width), palette.dim)]
    return Panel(rows:, hint: "↑↓ navigate     enter use     esc close", composer: true)
  }
  let indent = if width > 2 { 2 } else { 0 }
  let widest = max_len(items)
  let marker_col = indent + widest + 2
  let current = catalog.effort_row(ctx.effort_levels, ctx.effort_wish)
  let selected = state.selected % items.len()
  # FX caps an inline list picker at six rows (`max_model_picker_rows`); a longer list
  # scrolls with the highlight.
  let visible = if items.len() < 6 { items.len() } else { 6 }
  let start = window_start(state.window_start, items.len(), selected, visible)
  for offset in range(visible) {
    let index = start + offset
    let label = items[index]
    let is_selected = index == selected
    var row = style.append(style.empty_row(), " ".repeat(indent) ?? "", style.plain())
    row = style.append(row, ellipsize(label, width - indent), if is_selected { palette.selected } else { palette.dim })
    if row_index(all, label) == current and marker_col + 7 <= width {
      row = pad_to(row, marker_col)
      row = style.append(row, "current", palette.dim)
    }
    rows += [row]
  }
  Panel(rows:, hint: "↑↓ navigate     enter use     esc close", composer: true)
}

pure row_index(rows: List[Str], label: Str) -> Int {
  for index in range(rows.len()) {
    if rows[index] == label { return index }
  }
  0
}

# The /model picker's inline columns: an effort column (`default` and the picked model's
# levels) or a speed column (`normal`, `fast`, `ultrafast`), drawn at the composer cell
# column right of the text with no header or hint row (FX's `composePickerOptionRow`).
pure model_stage_panel(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel {
  let choices = if state.surface is ModelSpeed { ctx.picker_speeds } else { catalog.effort_rows(ctx.picker_levels) }
  let what = if state.surface is ModelSpeed { "mode" } else { "effort" }
  let items = filter_rows(choices, state.query)
  let col = if ctx.picker_column < width { ctx.picker_column } else { 0 }
  if items.is_empty() {
    var empty_row = style.empty_row()
    empty_row = pad_to(empty_row, col)
    empty_row = style.append(empty_row, ellipsize(f"no matching {what}", width - col), palette.dim)
    return Panel(rows: [empty_row], hint: "", composer: true)
  }
  # FX reserves six rows for an inline model-stage column (`max_model_picker_rows`):
  # unused rows are blank between the column and the bottom divider.
  let room = if height > 12 { 6 } else if height > 7 { height - 7 } else { 1 }
  let visible_cap = if room > 6 { 6 } else { room }
  let visible = if items.len() < visible_cap { items.len() } else { visible_cap }
  let selected = state.selected % items.len()
  let start = window_start(state.window_start, items.len(), selected, visible)
  var rows: List[List[style.Span]] = []
  for offset in range(visible) {
    let index = start + offset
    var row = style.empty_row()
    row = pad_to(row, col)
    row = style.append(row, ellipsize(items[index], width - col), if index == selected { palette.selected } else { palette.dim })
    rows += [row]
  }
  while rows.len() < visible_cap {
    rows += [style.empty_row()]
  }
  Panel(rows:, hint: "", composer: true)
}

# The /agents menu: the local agent row and its state words.
pure agents_panel(palette: commands.Palette, width: Int) -> Panel {
  var rows: List[List[style.Span]] = []
  rows += [style.span("  Agents 1", palette.selected)]
  rows += [style.empty_row()]
  var item = style.append(style.empty_row(), "  ", style.plain())
  item = style.append(item, "main", palette.selected)
  item = style.append(item, "  ", style.plain())
  item = style.append(item, "new session", palette.selected)
  item = style.append(item, "  ", style.plain())
  item = style.append(item, "idle", palette.selected)
  item = style.append(item, "  ", style.plain())
  item = style.append(item, ellipsize("gpt-5", width - 27), palette.selected)
  rows += [item]
  Panel(rows:, hint: "↑↓ preview     enter switch     esc back", composer: true)
}

# The /skills picker: its header and empty-state message rows.
pure skills_panel(palette: commands.Palette) -> Panel {
  var rows: List[List[style.Span]] = []
  var title = style.append(style.empty_row(), "skills", palette.dim)
  title = style.append(title, "   ", style.plain())
  title = style.append(title, "< All >", palette.selected)
  rows += [title]
  rows += [style.empty_row()]
  rows += [style.span("  no skills.", palette.dim)]
  rows += [style.span("  add one to ~/.fx/skills.", palette.dim)]
  rows += [style.empty_row(), style.empty_row(), style.empty_row(), style.empty_row()]
  Panel(rows:, hint: "esc close", composer: true)
}

# The /mcp panel: its title and empty-state message rows.
pure mcp_panel(palette: commands.Palette) -> Panel {
  var rows: List[List[style.Span]] = []
  rows += [style.span("MCP servers", palette.dim)]
  rows += [style.empty_row()]
  rows += [style.span("  no MCP servers.", palette.dim)]
  rows += [style.span("  add one with /mcp add NAME URL or /mcp add NAME -- COMMAND.", palette.dim)]
  Panel(rows:, hint: "esc close", composer: true)
}

# The /resume picker: Sessions N with scope tabs and one row per session.
pure resume_panel(state: State, ctx: Context, palette: commands.Palette, width: Int) -> Panel {
  let items = ctx.sessions
  var scope = state.category
  if scope < 0 or scope > 1 { scope = 0 }
  var rows: List[List[style.Span]] = []
  var title = style.append(style.empty_row(), f"Sessions {items.len()}", palette.selected)
  title = style.append(title, "  ", style.plain())
  title = append_tab(title, "Current workspace", scope == 0, palette)
  title = style.append(title, "  ", style.plain())
  title = append_tab(title, "All workspaces", scope == 1, palette)
  rows += [title]
  rows += [style.empty_row()]
  if items.is_empty() {
    var empty_row = style.append(style.empty_row(), "  ", style.plain())
    empty_row = style.append(empty_row, "No sessions found.", palette.dim)
    rows += [empty_row]
    return Panel(rows:, hint: "↑↓ navigate     tab scope     enter resume     esc close", composer: true)
  }
  let titles = [item.title for item in items]
  var title_col = max_len(titles)
  if title_col > 60 { title_col = 60 }
  var cluster_width = 0
  for item in items {
    let width = style.cells(item.detail)
    if width > cluster_width { cluster_width = width }
  }
  let content_width = width - 1
  let show_metadata = content_width - 2 - COLUMN_GAP - cluster_width >= 12
  let selected = state.selected % items.len()
  for index in range(items.len()) {
    let item = items[index]
    let is_selected = index == selected
    let st = if is_selected { palette.selected } else { palette.dim }
    var row = style.append(style.empty_row(), "  ", style.plain())
    let title_budget = if show_metadata { if title_col < content_width - 2 - COLUMN_GAP - cluster_width { title_col } else { content_width - 2 - COLUMN_GAP - cluster_width } } else { width - 2 }
    row = style.append(row, ellipsize(item.title, title_budget), st)
    if show_metadata {
      row = pad_to(row, 2 + title_col + COLUMN_GAP)
      row = style.append(row, item.detail, st)
    }
    rows += [row]
  }
  Panel(rows:, hint: "↑↓ navigate     tab scope     enter resume     esc close", composer: true)
}

# The fork question FX draws in place of the prompt list after a row is chosen while the
# source had subagents at the fork point (`fork_menu_presentation.zig` `QuestionLayout`):
# `Fork`, the chosen prompt and `Bring N subagent(s) into the fork?`, with the yes/no hint.
pure fork_question_panel(state: State, ctx: Context, palette: commands.Palette, width: Int) -> Panel {
  let prompts = ctx.fork_prompts
  let selected = if state.selected < prompts.len() { state.selected } else { 0 }
  let prompt = if prompts.is_empty() { "" } else { prompts[selected] }
  let label = if prompt.trim().is_empty() { "(empty prompt)" } else { prompt }
  let text_width = if width > 3 { width - 3 } else { 1 }
  let count = state.question
  let question = if count == 1 { "Bring 1 subagent into the fork?" } else { f"Bring {count} subagents into the fork?" }
  var rows: List[List[style.Span]] = []
  rows += [style.append(style.empty_row(), "Fork", palette.selected)]
  rows += [style.empty_row()]
  var preview = style.append(style.empty_row(), "  ", style.plain())
  preview = style.append(preview, ellipsize(label, text_width), palette.dim)
  rows += [preview]
  rows += [style.empty_row()]
  var asking = style.append(style.empty_row(), "  ", style.plain())
  asking = style.append(asking, ellipsize(question, text_width), palette.selected)
  rows += [asking]
  Panel(rows:, hint: "enter yes     n or esc no", composer: true)
}

# The /fork menu: Fork N, the prompt rows and the exact-point row; `Fork`'s subagent question
# once a row is chosen.
pure fork_panel(state: State, ctx: Context, palette: commands.Palette, width: Int) -> Panel {
  return fork_question_panel(state, ctx, palette, width) when state.question > 0
  let prompts = ctx.fork_prompts
  var rows: List[List[style.Span]] = []
  var title = style.append(style.empty_row(), f"Fork {prompts.len()}", palette.selected)
  title = style.append(title, "  ", style.plain())
  title = style.append(title, "Select a prompt to fork before", palette.dim)
  rows += [title]
  rows += [style.empty_row()]
  let selected = state.selected
  let number_col = 3
  let text_width = if width > 2 + number_col + 1 { width - 5 } else { 1 }
  var index = 0
  while index < prompts.len() {
    let is_selected = selected == index
    let st = if is_selected { palette.selected } else { palette.dim }
    var row = style.append(style.empty_row(), "  ", style.plain())
    row = style.append(row, f"{index + 1}  ", st)
    row = style.append(row, ellipsize(prompts[index], text_width), st)
    rows += [row]
    rows += [style.empty_row()]
    index += 1
  }
  let is_exact = selected >= prompts.len()
  let st = if is_exact { palette.selected } else { palette.dim }
  var exact = style.append(style.empty_row(), "  ", style.plain())
  exact = style.append(exact, "   ", st)
  exact = style.append(exact, ellipsize("Fork at this exact point", width - 5), st)
  rows += [exact]
  Panel(rows:, hint: "↑↓ navigate     enter fork     esc close", composer: true)
}

# One info panel line: label, value and whether its wrapped lines keep a bullet.
type InfoLine = {label: Str, value: Str, item: Bool}

type Cut = {end: Int, next: Int}

pure skip_spaces(text: Str, from: Int) -> Int {
  var at = from
  let total = text.count_chars()
  while at < total and text[at..at + 1] == " " { at += 1 }
  at
}

pure space_run_start(text: Str, space: Int) -> Int {
  var start = space
  while start > 0 and text[start - 1..start] == " " { start -= 1 }
  start
}

# Where the first line of a value ends: at the last space that fits, after the
# last `/` so a path breaks between folders, or where the columns run out.
pure next_break(text: Str, width: Int) -> Cut {
  let total = text.count_chars()
  if style.cells(text) <= width { return Cut(end: total, next: total) }
  var col = 0
  var index = 0
  var last_space = -1
  var last_slash = -1
  while index < total {
    let ch = text[index..index + 1]
    let w = style.cells(ch)
    if col + w > width { break }
    if ch == " " { last_space = index }
    if ch == "/" { last_slash = index + 1 }
    col += w
    index += 1
  }
  if index == 0 { return Cut(end: 1, next: skip_spaces(text, 1)) }
  if last_space > 0 {
    let run_start = space_run_start(text, last_space)
    let end = if run_start > 0 { run_start } else { last_space }
    return Cut(end:, next: skip_spaces(text, last_space + 1))
  }
  if last_slash >= 0 { return Cut(end: last_slash, next: skip_spaces(text, last_slash)) }
  Cut(end: index, next: skip_spaces(text, index))
}

# The rows of an info panel at the terminal width, with values wrapped under their column.
pure info_rows(title: Str, lines: List[InfoLine], palette: commands.Palette, width: Int) -> List[List[style.Span]] {
  var rows: List[List[style.Span]] = []
  rows += [style.append(style.empty_row(), ellipsize(title, width), palette.selected)]
  rows += [style.empty_row()]
  if width <= 0 { return rows }
  var longest = 0
  for line in lines {
    let cells = style.cells(line.label)
    if cells > longest { longest = cells }
  }
  let roomy = 2 + longest + VALUE_GAP
  let value_col = if roomy + MIN_VALUE_WIDTH <= width { roomy } else if 2 + longest + 2 < width { 2 + longest + 2 } else { width }
  let value_width = if width > value_col { width - value_col } else { 1 }
  for line in lines {
    let text_width = if line.item and value_width > 2 { value_width - 2 } else { value_width }
    var rest = line.value
    var first = true
    loop {
      let cut = next_break(rest, if text_width < 1 { 1 } else { text_width })
      let label = if first { line.label } else { "" }
      let lead = if !line.item { "" } else if first { "• " } else { "  " }
      var row = style.append(style.empty_row(), "  ", palette.notice_label)
      row = style.append(row, ellipsize(label, value_col - 2 - 1), palette.notice_label)
      row = pad_to(row, value_col)
      let room = width - value_col
      row = style.append(row, ellipsize(lead, room), palette.dim)
      row = style.append(row, ellipsize(rest[0..cut.end], room - style.cells(lead)), palette.dim)
      rows += [row]
      first = false
      if cut.next >= rest.count_chars() { break }
      rest = rest[cut.next..]
    }
  }
  rows
}

# The /permissions info panel: mode, rule counts and the command hints.
pure permissions_panel(state: State, ctx: Context, palette: commands.Palette, width: Int) -> Panel {
  let saved = ctx.rules.len()
  var lines: List[InfoLine] = [
    InfoLine(label: "Mode", value: ctx.mode_label, item: false),
    InfoLine(label: "Configured rules", value: "none", item: false),
    InfoLine(label: "Session grants", value: if ctx.grants == 0 { "none" } else { f"{ctx.grants}" }, item: false),
    InfoLine(label: "Saved rules", value: if saved == 0 { "none" } else { f"{saved}" }, item: false),
  ]
  for rule in ctx.rules {
    lines += [InfoLine(label: "", value: rule, item: true)]
  }
  lines += [
    InfoLine(label: "Change mode", value: "/permissions ask, auto, full-access, or reset", item: false),
    InfoLine(label: "Remember", value: "/permissions remember allow|deny <tool-name> <arguments-json>", item: false),
    InfoLine(label: "Revoke", value: "/permissions revoke <rule-id>", item: false),
  ]
  Panel(rows: info_rows("Permissions", lines, palette, width), hint: "esc close", composer: false)
}

# The /status info panel: session, model, auth, permissions, workspace, usage limits and build.
pure status_panel(state: State, ctx: Context, palette: commands.Palette, width: Int) -> Panel {
  var lines: List[InfoLine] = [
    InfoLine(label: "Session", value: f"{ctx.session_id} · {if ctx.session_saved { "saved" } else { "not saved yet" }}", item: false),
    InfoLine(label: "Model", value: ctx.model, item: false),
    InfoLine(label: "Auth", value: ctx.auth, item: false),
    InfoLine(label: "Permissions", value: ctx.mode_label, item: false),
    InfoLine(label: "Workspace", value: ctx.workspace, item: false),
    InfoLine(label: "Turns", value: f"{ctx.turns}", item: false),
    InfoLine(label: "Session grants", value: f"{ctx.grants}", item: false),
    InfoLine(label: "Step limit", value: ctx.steps, item: false),
  ]
  if !ctx.build.is_empty() {
    lines += [InfoLine(label: "Build", value: ctx.build, item: false)]
  }
  Panel(rows: info_rows("Status", lines, palette, width), hint: "esc close", composer: false)
}

## How many selectable rows the open surface lists, for Up/Down and Tab navigation.
export pure item_count(state: State, ctx: Context) -> Int {
  match state.surface {
    None => 0
    Slash => commands.completions(state.query).len()
    ThemeList => ctx.themes.len()
    Help => commands.help_items(help_category(state.category)).len()
    Settings => ctx.settings.len()
    Model => ctx.models.len()
    Agents => 1
    Skills => 0
    Mcp => 0
    Resume => ctx.sessions.len()
    Fork => ctx.fork_prompts.len() + 1
    Permissions => 0
    StatusInfo => 0
    Effort => filter_rows(catalog.effort_rows(ctx.effort_levels), state.query).len()
    ModelEffort => filter_rows(catalog.effort_rows(ctx.picker_levels), state.query).len()
    ModelSpeed => filter_rows(ctx.picker_speeds, state.query).len()
  }
}

## The /help category name of a tab index (0 is All).
export pure help_category(index: Int) -> Str {
  let categories = commands.help_categories()
  return "" when index <= 0 or index > categories.len()
  categories[index - 1]
}

## Compose the open surface's panel for a terminal width and height; null when none is open.
export pure render(state: State, ctx: Context, palette: commands.Palette, width: Int, height: Int) -> Panel? {
  match state.surface {
    None => null
    Slash => slash_panel(state, ctx, palette, width, height)
    ThemeList => theme_panel(state, ctx, palette, width, height)
    Help => help_panel(state, palette, width, height)
    Settings => settings_panel(state, ctx, palette, width, height)
    Model => model_panel(state, ctx, palette, width, height)
    Agents => agents_panel(palette, width)
    Skills => skills_panel(palette)
    Mcp => mcp_panel(palette)
    Resume => resume_panel(state, ctx, palette, width)
    Fork => fork_panel(state, ctx, palette, width)
    Permissions => permissions_panel(state, ctx, palette, width)
    StatusInfo => status_panel(state, ctx, palette, width)
    Effort => effort_panel(state, ctx, palette, width, height)
    ModelEffort => model_stage_panel(state, ctx, palette, width, height)
    ModelSpeed => model_stage_panel(state, ctx, palette, width, height)
  }
}
