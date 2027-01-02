##! FX's tool-group projection (`tool_group_projection.zig`): group headers, `├`/`└` child rows, edit/diff counts, command short forms and the turn summary recap.

use json
use tui.commands
use tui.screen
use tui.style

const REASON_LIMIT = 120

const SETUP_PROGRAMS = "cd pushd popd export set unset source . true : exit wait trap shopt alias ulimit umask [ [[ test break continue return"
const LEADING_KEYWORDS = "if then else elif do while until !"
const STEP_KEYWORDS = "for select case esac done fi in function"
const WRAPPER_PROGRAMS = "sudo time nohup exec command env builtin nice timeout"
const FILTER_PROGRAMS = "head tail grep rg egrep fgrep jq sed awk sort uniq wc cut tr tee less more cat column fold nl"
const PLAIN_PROGRAMS = "echo printf cat ls grep rg find fd sed awk head tail sleep rm cp mv mkdir rmdir touch chmod chown ln wc sort uniq cut tr tee xargs which test pwd date curl wget jq diff stat du df ps kill pkill pgrep open tar unzip zip ssh scp rsync file basename dirname realpath readlink seq watch uname whoami"
const INTERPRETER_PROGRAMS = "sh bash zsh dash ksh fish python python3 node bun deno ruby perl php tsx"
const SUBCOMMAND_PROGRAMS = "git npm bun cargo go make gh fx-cloud docker"

type Segment = {text: Str, piped: Bool}

pure trimmed_chars(text: Str, count: Int) -> Str {
  let total = text.count_chars()
  if count >= total { return text }
  text[0..count]
}

pure word_in(word: Str, words: Str) -> Bool {
  for item in words.split(" ") {
    return true when item == word
  }
  false
}

pure basename(path: Str) -> Str {
  var start = 0
  for index in range(path.count_chars()) {
    if path[index..index + 1] == "/" { start = index + 1 }
  }
  path[start..path.count_chars()]
}

pure flat_command(command: Str) -> Str {
  command.replace("\n", with: " ").replace("\t", with: " ").trim()
}

# Split a shell command on its top-level operators, remembering `|` segments.
pure segments_of(command: Str) -> List[Segment] {
  var out: List[Segment] = []
  var current = ""
  var quote = ""
  var depth = 0
  var piped = false
  var next_piped = false
  let text = command
  let total = text.count_chars()
  var index = 0
  while index < total {
    let ch = text[index..index + 1]
    if quote != "" {
      current += ch
      if ch == "\\" and quote == "\"" and index + 1 < total {
        current += text[index + 1..index + 2]
        index += 2
        continue
      }
      if ch == quote { quote = "" }
      index += 1
      continue
    }
    if ch == "\"" or ch == "'" {
      quote = ch
      current += ch
      index += 1
      continue
    }
    if ch == "\\" and index + 1 < total {
      current += ch + text[index + 1..index + 2]
      index += 2
      continue
    }
    if ch == "$" and index + 1 < total and text[index + 1..index + 2] == "(" {
      depth += 1
      current += "$("
      index += 2
      continue
    }
    if depth > 0 {
      if ch == "(" { depth += 1 }
      if ch == ")" { depth -= 1 }
      current += ch
      index += 1
      continue
    }
    if ch == "&" and index + 1 < total and text[index + 1..index + 2] == "&" {
      out += [Segment(text: current, piped:)]
      current = ""
      piped = false
      index += 2
      continue
    }
    if ch == "|" and index + 1 < total and text[index + 1..index + 2] == "|" {
      out += [Segment(text: current, piped:)]
      current = ""
      piped = false
      index += 2
      continue
    }
    if ch == "|" {
      out += [Segment(text: current, piped:)]
      current = ""
      piped = true
      next_piped = true
      index += 1
      continue
    }
    if ch == "&" and index > 0 and (text[index - 1..index] == ">" or text[index - 1..index] == "<") {
      # `>&2` / `<&0`: a redirection, not a background operator.
      current += ch
      index += 1
      continue
    }
    if ch == ";" or ch == "\n" or ch == "&" {
      out += [Segment(text: current, piped:)]
      current = ""
      piped = false
      next_piped = false
      index += 1
      continue
    }
    current += ch
    index += 1
  }
  if !current.trim().is_empty() { out += [Segment(text: current, piped:)] }
  out
}

# Words of one simple command, unquoted, stopping at a redirection.
pure words_of(text: Str) -> List[Str] {
  var out: List[Str] = []
  var word = ""
  var has_word = false
  var quote = ""
  var total = text.count_chars()
  var index = 0
  while index < total {
    let ch = text[index..index + 1]
    if quote != "" {
      if ch == quote {
        quote = ""
      } else if ch == "\\" and quote == "\"" and index + 1 < total {
        word += text[index + 1..index + 2]
        index += 2
        continue
      } else {
        word += ch
      }
      index += 1
      continue
    }
    if ch == "\"" or ch == "'" {
      quote = ch
      has_word = true
      index += 1
      continue
    }
    if ch == "\\" and index + 1 < total {
      word += text[index + 1..index + 2]
      has_word = true
      index += 2
      continue
    }
    if ch == ">" or ch == "<" {
      break
    }
    if ch == " " or ch == "\t" or ch == "\n" {
      if has_word or !word.is_empty() { out += [word] }
      word = ""
      has_word = false
      index += 1
      continue
    }
    word += ch
    has_word = true
    index += 1
  }
  if has_word or !word.is_empty() { out += [word] }
  out
}

pure is_flag(word: Str) -> Bool {
  word.starts_with("-")
}

pure is_number(word: Str) -> Bool {
  if word.is_empty() { return false }
  for index in range(word.count_chars()) {
    let ch = word[index..index + 1]
    return false unless ch >= "0" and ch <= "9"
  }
  true
}

pure is_assignment(word: Str) -> Bool {
  let eq = word.find("=")
  guard let at = eq else { return false }
  if at == 0 { return false }
  for index in range(at) {
    let ch = word[index..index + 1]
    let ok = (ch >= "a" and ch <= "z") or (ch >= "A" and ch <= "Z") or (ch >= "0" and ch <= "9") or ch == "_"
    return false unless ok
  }
  true
}

# One step's display name from its raw words, or "" when the step runs no named work.
pure step_name(words: List[Str], piped: Bool) -> Str {
  var index = 0
  var program = ""
  var args: List[Str] = []
  while index < words.len() {
    let word = words[index]
    if word.is_empty() { index += 1; continue }
    if word_in(word, LEADING_KEYWORDS) or is_assignment(word) { index += 1; continue }
    if program.is_empty() {
      if word_in(word, WRAPPER_PROGRAMS) { index += 1; continue }
      program = word
      index += 1
      continue
    }
    if word_in(program, WRAPPER_PROGRAMS) or is_flag(word) {
      index += 1
      continue
    }
    args += [word]
    index += 1
  }
  return "" when program.is_empty()
  return "" when word_in(program, SETUP_PROGRAMS) or word_in(program, STEP_KEYWORDS)
  let base = basename(program)
  if piped and word_in(base, FILTER_PROGRAMS) { return "" }
  return base when word_in(base, PLAIN_PROGRAMS)
  if word_in(base, INTERPRETER_PROGRAMS) {
    return base unless !args.is_empty()
    let first = args[0]
    return base when is_flag(first)
    return f"{base} {first}" unless base == "sh" or base == "bash" or base == "zsh" or base == "dash" or base == "ksh"
    return f"{base} {basename(first)}"
  }
  if base.ends_with(".sh") { return base }
  if word_in(base, SUBCOMMAND_PROGRAMS) {
    return base unless !args.is_empty()
    let first = args[0]
    if base == "npm" and first == "run" and args.len() > 1 { return f"{base} run {args[1]}" }
    return f"{base} {first}"
  }
  if base == "make" and !args.is_empty() { return f"make {args[0]}" }
  base
}

## The short form of a shell command: its distinct consecutive steps, the whole command when it
## is one short step, and `+N more` beyond three steps.
export pure short_command(command: Str) -> Str {
  let flat = flat_command(command)
  var steps: List[Str] = []
  for segment in segments_of(command) {
    let name = step_name(words_of(segment.text), segment.piped)
    if name.is_empty() { continue }
    let count = steps.len()
    if count > 0 and steps[count - 1] == name { continue }
    steps += [name]
  }
  if steps.is_empty() { return "command" }
  if steps.len() == 1 {
    if style.cells(flat) <= 60 and "\n" not in flat {
      # A single short step reads as the whole command when the command is one segment.
      if segments_of(command).len() == 1 { return flat }
    }
    return steps[0]
  }
  if steps.len() > 3 { return f"{steps[0]}, {steps[1]}, {steps[2]} +{steps.len() - 3} more" }
  steps.join(", ")
}

## The row spans of a command label followed by its short steps: the label dim, each step name in the accent colour, the separators dim.
export pure command_spans(label: Str, command: Str, palette: commands.Palette) -> style.Row {
  var row = style.span(label, palette.tool_detail)
  let short = short_command(command)
  var position = 0
  for step in short.split(", ") {
    # `printf +2 more` style tails stay in the dim label colour.
    var head = step
    var tail = ""
    if let plus = step.find(" +") {
      head = trimmed_chars(step, plus)
      tail = step[plus..step.count_chars()]
    }
    if position > 0 { row = style.append(row, ", ", palette.tool_detail) }
    row = style.append(row, head, palette.accent)
    row = style.append(row, tail, palette.tool_detail)
    position += 1
  }
  row
}

## The number of lines in a text: a trailing newline does not add an empty line.
export pure line_count(text: Str) -> Int {
  if text.is_empty() { return 0 }
  let lines = text.split("\n")
  let trimmed = text.trim()
  return 0 when trimmed.is_empty()
  if text.ends_with("\n") { lines.len() - 1 } else { lines.len() }
}

pure arg_str(args: Map[Any], key: Str) -> Str {
  if let Ok(value) = (args.get(key) ?? null).require(Str) { return value }
  ""
}

pure arg_int(args: Map[Any], key: Str) -> Int? {
  if let Ok(value) = (args.get(key) ?? null).require(Int) { return value }
  null
}

type StoryRow = {kind: Str, name: Str, path: Str, command: Str, additions: Int, removals: Int, changes: Int, writes: Int, status: Str, text: Str, line: Int}

pure new_row(kind: Str, name: Str) -> StoryRow {
  StoryRow(kind:, name:, path: "", command: "", additions: 0, removals: 0, changes: 0, writes: 0, status: "completed", text: "", line: 0)
}

## Join one turn's tool calls into projected rows: consecutive writes and edits of one file
## share its row, and commands and reads keep their own.
export pure project(calls: List[screen.ToolCall]) -> List[StoryRow] {
  var rows: List[StoryRow] = []
  for call in calls {
    if call.name == "ask_user_question" { continue }
    if call.name == "write_file" or call.name == "edit_file" {
      let path = arg_str(call.arguments, "path")
      var additions = 0
      var removals = 0
      if call.status == "completed" {
        if call.name == "write_file" {
          additions = line_count(arg_str(call.arguments, "content"))
        } else {
          additions = line_count(arg_str(call.arguments, "new_string"))
          removals = line_count(arg_str(call.arguments, "old_string"))
        }
      }
      var merged = false
      if call.status == "completed" {
        var index = rows.len()
        while index > 0 {
          index -= 1
          let existing = rows[index]
          if existing.kind == "edit" and existing.path == path and existing.status == "completed" {
            var updated = existing
            updated.additions += additions
            updated.removals += removals
            updated.changes += 1
            if call.name == "write_file" { updated.writes += 1 }
            rows[index] = updated
            merged = true
            break
          }
        }
      }
      if !merged {
        var row = new_row("edit", call.name)
        row.path = path
        row.additions = additions
        row.removals = removals
        row.changes = 1
        row.writes = if call.name == "write_file" { 1 } else { 0 }
        row.status = call.status
        row.text = call.text
        rows += [row]
      }
      continue
    }
    if call.name == "shell" {
      var row = new_row("command", "shell")
      row.command = arg_str(call.arguments, "command")
      row.status = call.status
      row.text = call.text
      rows += [row]
      continue
    }
    if call.name == "read_file" {
      var row = new_row("read", "read_file")
      row.path = arg_str(call.arguments, "path")
      row.status = call.status
      row.text = call.text
      rows += [row]
      continue
    }
    var row = new_row("other", call.name)
    row.status = call.status
    row.text = call.text
    rows += [row]
  }
  rows
}

# One stored message field's text, "" when absent or not a string.
pure message_text(fields: Map[Any], key: Str) -> Str {
  if let Ok(found) = (fields.get(key) ?? null).require(Str) { return found }
  ""
}

## The status of one stored tool call. The session journal keeps the tool's result text
## without a status field, so ok/error comes from that result: an `error` object, a shell
## exit code or signal other than 0, or a file tool result that is not its success form.
export pure stored_status(name: Str, text: Str) -> Str {
  if let Ok(value) = json.decode(text) {
    if let Ok(fields) = value.require(Map[Any]) {
      if "error" in fields { return "error" }
      if name == "shell" {
        let code = if let Ok(found) = (fields.get("exit_code") ?? null).require(Int) { found } else { null }
        let signal = if let Ok(found) = (fields.get("signal") ?? null).require(Int) { found } else { null }
        return "completed" when code == 0 and signal == null
        return "error"
      }
      return "completed"
    }
  }
  if name == "shell" { return "error" }
  if name == "read_file" {
    return "completed" when text.starts_with("<path>")
    return "error"
  }
  if name == "write_file" {
    return "completed" when text.starts_with("wrote ")
    return "error"
  }
  if name == "edit_file" {
    return "completed" when text.starts_with("edited ")
    return "error"
  }
  "completed"
}

# The stored tool result texts of one turn's messages, keyed by call id.
pure tool_results(messages: List[Any]) -> Map[Any] {
  var results: Map[Any] = {}
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      if message_text(fields, "role") == "tool" {
        let id = message_text(fields, "tool_call_id")
        if !id.is_empty() { results[id] = message_text(fields, "content") }
      }
    }
  }
  results
}

# One stored assistant `tool_calls` item with its result paired by id, or null for
# ask_user_question and for a call the turn never answered.
pure stored_call(item: Any, results: Map[Any]) -> screen.ToolCall? {
  if let Ok(call) = item.require(Map[Any]) {
    let id = message_text(call, "id")
    var name = ""
    var arguments: Map[Any] = {}
    if let Ok(function) = (call.get("function") ?? null).require(Map[Any]) {
      name = message_text(function, "name")
      if let Ok(decoded) = json.decode(message_text(function, "arguments")) {
        if let Ok(found) = decoded.require(Map[Any]) { arguments = found }
      }
    }
    if name == "ask_user_question" { return null }
    if !(id in results) { return null }
    let text = (results.get(id) ?? null).require(Str) ?? ""
    return screen.ToolCall(id:, name:, arguments:, status: stored_status(name, text), text:)
  }
  null
}

## The tool calls of one stored turn's messages in message order, for its summary recap.
export pure history_calls(messages: List[Any]) -> List[screen.ToolCall] {
  let results = tool_results(messages)
  var out: List[screen.ToolCall] = []
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      continue unless message_text(fields, "role") == "assistant"
      if let Ok(items) = (fields.get("tool_calls") ?? null).require(List[Any]) {
        for item in items {
          if let call = stored_call(item, results) { out += [call] }
        }
      }
    }
  }
  out
}

## The entries of one stored turn's messages: prompts, replies and tool groups, grouped
## the way live turns group consecutive calls with no reply between them.
export pure history_entries(messages: List[Any]) -> List[screen.Entry] {
  let results = tool_results(messages)
  var entries: List[screen.Entry] = []
  var group: List[screen.ToolCall] = []
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      let role = message_text(fields, "role")
      if role == "user" {
        if !group.is_empty() { entries += [screen.ToolGroup(group)]; group = [] }
        entries += [screen.Prompt(message_text(fields, "content"))]
      } else if role == "assistant" {
        let content = message_text(fields, "content")
        if !content.is_empty() {
          if !group.is_empty() { entries += [screen.ToolGroup(group)]; group = [] }
          entries += [screen.Reply(content)]
        }
        if let Ok(items) = (fields.get("tool_calls") ?? null).require(List[Any]) {
          for item in items {
            if let call = stored_call(item, results) { group += [call] }
          }
        }
      }
    }
  }
  if !group.is_empty() { entries += [screen.ToolGroup(group)] }
  entries
}

# The exit code and combined output of a shell result JSON, or a shell error.
type ShellResult = {code: Int?, output: Str, error: Str}

pure shell_result(text: Str) -> ShellResult {
  if let Ok(value) = json.decode(text) {
    if let Ok(fields) = value.require(Map[Any]) {
      if let Ok(error) = (fields.get("error") ?? null).require(Map[Any]) {
        let message = (error.get("message") ?? "").require(Str) ?? ""
        return ShellResult(code: null, output: "", error: message)
      }
      let code = if let Ok(found) = (fields.get("exit_code") ?? null).require(Int) { found } else { null }
      let stdout = (fields.get("stdout") ?? "").require(Str) ?? ""
      let stderr = (fields.get("stderr") ?? "").require(Str) ?? ""
      return ShellResult(code:, output: stdout + stderr, error: "")
    }
  }
  ShellResult(code: null, output: text, error: "")
}

pure clip_reason(text: Str) -> Str {
  let line = text.replace("\n", with: " ").trim()
  let chars = line.count_chars()
  return text when chars <= REASON_LIMIT
  line[0..REASON_LIMIT - 1] + "…"
}

# The line of command output that says what went wrong: the first line that reports an error,
# else the last non-empty line.
pure verdict_line(output: Str) -> Str {
  var last = ""
  for raw in output.replace("\\x0a", with: "\n").split("\n") {
    let line = raw.trim()
    if line.is_empty() { continue }
    let lower = line.lower()
    return clip_reason(line) when lower.find("error") != null or lower.find("fail") != null or line.starts_with("fatal")
    last = line
  }
  clip_reason(last)
}

# Why a failed read is shown: FX's wording for the failure behind XFX's read_file error JSON.
pure read_failure_reason(text: Str, path: Str) -> Str {
  if let Ok(value) = json.decode(text) {
    if let Ok(fields) = value.require(Map[Any]) {
      if let Ok(error) = (fields.get("error") ?? null).require(Map[Any]) {
        let reason = (error.get("reason") ?? "").require(Str) ?? ""
        if reason == "file_not_found" { return f"Path not found: {path}" }
        if reason == "permission_denied" { return "Permission denied" }
        if reason == "invalid_utf8" { return "File is not valid UTF-8" }
        if reason == "invalid_path" { return "Invalid path" }
      }
    }
  }
  ""
}

type RowParts = {spans: style.Row, mark: Str, failed: Bool}

# The styled phrase of one projected row, without its lead or mark.
pure row_parts(row: StoryRow, workspace: Str, palette: commands.Palette) -> RowParts {
  if row.kind == "command" {
    let result = shell_result(row.text)
    if row.status == "running" {
      return RowParts(spans: command_spans("Running ", row.command, palette), mark: "", failed: false)
    }
    if row.status == "completed" {
      return RowParts(spans: command_spans("Ran ", row.command, palette), mark: " ✓", failed: false)
    }
    let short = short_command(row.command)
    if result.code != null {
      let label = f"Exited {result.code} "
      let reason = verdict_line(result.output)
      var spans = command_spans(label, row.command, palette)
      if !reason.is_empty() { spans = style.append(spans, " · " + reason, palette.tool_detail) }
      return RowParts(spans:, mark: " ✗", failed: true)
    }
    var spans = style.span("Couldn't run ", palette.warning)
    spans = style.append(spans, short, palette.warning)
    let reason = clip_reason(result.error)
    if !reason.is_empty() { spans = style.append(spans, " · " + reason, palette.tool_detail) }
    return RowParts(spans:, mark: " ✗", failed: true)
  }
  if row.kind == "edit" {
    let writes_only = row.writes == row.changes
    let label = if row.status == "running" { if writes_only { "Writing " } else { "Editing " } } else if writes_only { "Wrote " } else { "Edited " }
    let name_style = palette.tool_detail
    let url = if workspace.is_empty() { null } else { f"file://{workspace}/{row.path}" }
    let styled = if let link = url { style.linked(name_style, link) } else { name_style }
    var spans = style.span(label, palette.tool_detail)
    spans = style.append(spans, row.path, styled)
    var counts = ""
    if row.additions > 0 { counts += f" +{row.additions}" }
    if row.removals > 0 {
      if row.additions > 0 { counts += f"/-{row.removals}" } else { counts += f" -{row.removals}" }
    }
    spans = style.append(spans, counts, palette.tool_detail)
    var suffix = ""
    if row.changes >= 2 {
      let noun = if row.writes == row.changes { "writes" } else if row.writes == 0 { "edits" } else { "changes" }
      suffix = f" · {row.changes} {noun}"
    }
    spans = style.append(spans, suffix, palette.tool_detail)
    return RowParts(spans:, mark: "", failed: row.status == "error")
  }
  if row.kind == "read" {
    let name = basename(row.path)
    if row.status == "completed" {
      let name_style = palette.tool_detail
      let url = if workspace.is_empty() { null } else { f"file://{workspace}/{row.path}" }
      let styled = if let link = url { style.linked(name_style, link) } else { name_style }
      var spans = style.span("Read ", palette.tool_detail)
      spans = style.append(spans, name, styled)
      return RowParts(spans:, mark: "", failed: false)
    }
    var spans = style.span(f"Couldn't read {name}", palette.tool_detail)
    let reason = read_failure_reason(row.text, row.path)
    if !reason.is_empty() { spans = style.append(spans, " · " + reason, palette.tool_detail) }
    return RowParts(spans:, mark: "", failed: true)
  }
  RowParts(spans: style.span(row.name, palette.tool_detail), mark: "", failed: row.status == "error")
}

pure marker_row(parts: RowParts, palette: commands.Palette) -> style.Row {
  var row = style.span("●", palette.marker)
  row = style.append(row, " ", style.plain())
  row = style.extend(row, parts.spans)
  style.append(row, parts.mark, palette.tool_detail)
}

pure phrase(kind: Str, one: Bool) -> Str {
  return "edited a file" when kind == "edit" and one
  return "edited files" when kind == "edit"
  return "ran a command" when kind == "command" and one
  return "ran commands" when kind == "command"
  return "read a file" when kind == "read" and one
  "read files"
}

pure capitalize(text: Str) -> Str {
  return text when text.is_empty()
  text[0..1].upper() + text[1..text.count_chars()]
}

pure plural(n: Int, one: Str, many: Str) -> Str {
  return one when n == 1
  many
}

## The rows of one tool group at the terminal width: a lone call is its own header row, and a
## group of calls gets a story header with `├`/`└` child rows.
export pure group_rows(calls: List[screen.ToolCall], width: Int, workspace: Str, palette: commands.Palette, collapsed: Bool = false) -> List[List[style.Span]] {
  let rows = project(calls)
  if rows.is_empty() { return [] }
  var out: List[List[style.Span]] = []
  if rows.len() == 1 {
    let parts = row_parts(rows[0], workspace, palette)
    out += [style.clipped(marker_row(parts, palette), width)]
    return out
  }
  var edits = 0
  var commands = 0
  var reads = 0
  var last_command_failed = false
  var commands_running = false
  for row in rows {
    if row.kind == "edit" { edits += 1 }
    if row.kind == "command" {
      commands += 1
      if row.status == "error" { last_command_failed = true }
      if row.status == "running" { commands_running = true }
    }
    if row.kind == "read" and row.status == "completed" { reads += 1 }
  }
  var kinds: List[Str] = []
  if edits > 0 { kinds += ["edit"] }
  if commands > 0 { kinds += ["command"] }
  if reads > 0 { kinds += ["read"] }
  var head = "● "
  if !kinds.is_empty() {
    let lead = capitalize(phrase(kinds[0], if kinds[0] == "edit" { edits == 1 } else if kinds[0] == "command" { commands == 1 } else { reads == 1 }))
    head += lead
    var position = 1
    while position < kinds.len() and position < 3 {
      let kind = kinds[position]
      head += ", " + phrase(kind, if kind == "edit" { edits == 1 } else if kind == "command" { commands == 1 } else { reads == 1 })
      position += 1
    }
    if kinds.len() > 3 { head += ", and more" }
  } else {
    head += plural(rows.len(), "1 call failed", f"{rows.len()} calls failed")
  }
  if commands > 0 {
    if last_command_failed {
      head += " ✗"
    } else if !commands_running {
      head += " ✓"
    }
  }
  var header = style.span("●", palette.marker)
  header = style.append(header, " ", style.plain())
  header = style.append(header, head[2..head.count_chars()], palette.tool_detail)
  out += [style.clipped(header, width)]
  return out when collapsed
  for index in range(rows.len()) {
    let parts = row_parts(rows[index], workspace, palette)
    let lead = if index + 1 == rows.len() { "└ " } else { "├ " }
    var child = style.span(lead, palette.tool_detail)
    child = style.extend(child, parts.spans)
    out += [style.clipped(child, width)]
  }
  out
}

## The recap a turn summary leads with: "1 file changed +2 -1 · ran 4 commands · ".
export pure recap(calls: List[screen.ToolCall]) -> Str {
  let rows = project(calls)
  var changed = 0
  var added = 0
  var removed = 0
  var commands = 0
  for row in rows {
    if row.kind == "edit" {
      changed += 1
      added += row.additions
      removed += row.removals
    }
    if row.kind == "command" { commands += 1 }
  }
  var out = ""
  if changed > 0 {
    let changed_noun = plural(changed, "file changed", "files changed")
    out += f"{changed} {changed_noun}"
    if added > 0 { out += f" +{added}" }
    if removed > 0 { out += f" -{removed}" }
    out += " · "
  }
  if commands > 0 {
    let command_noun = plural(commands, "command", "commands")
    out += f"ran {commands} {command_noun} · "
  }
  capitalize(out)
}
