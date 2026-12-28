##! Read-only session navigation for the interactive terminal UI.
##!
##! `/sessions` lists committed sessions from `sessions/v2/*` for the current
##! workspace, newest first and bounded to 20, skipping pending, empty and
##! unusable logs with a note and counting other-workspace sessions as hidden.
##! `/resume <number|id>` switches to a listed session or a unique hex id
##! prefix, restoring committed history and usage exactly like `--resume`, and
##! refuses other-workspace, pending, empty, unusable or mismatched sessions
##! without writing. `/new` is parsed here; the app mints the fresh session id.

use fs
use session.store
use time
use tui

const LIST_LIMIT = 20
const EXCERPT_LIMIT = 32
const SHORT_ID_CHARS = 8

## Composer commands intercepted before skill resolution.
export enum NavCommand { List, Resume(Str), New }

## One listed committed session in the current workspace.
export type Row = {id: Str, short: Str, updated: Int, messages: Int, prompt: Str}

## One workspace-scoped session listing with skipped and hidden counts.
export type Listing = {rows: List[Row], total: Int, hidden: Int, pending: Int, empty: Int, unusable: Int}

## Outcome of resolving one `/resume` argument.
export enum Choice {
  Switched(Str, List[Any], Int, Int),
  Same(Str),
  Refused(Str),
}

## Parse a trimmed composer line into one session-navigation command.
export pure command(text: Str) -> NavCommand? {
  let trimmed = text.trim()
  return List when trimmed == "/sessions"
  return New when trimmed == "/new"
  return Resume("") when trimmed == "/resume"
  return Resume(trimmed[8..].trim()) when trimmed.starts_with("/resume ")
  null
}

## The 8-character display form of a session id.
export pure short_id(id: Str) -> Str {
  let count = id.count_chars()
  if count <= SHORT_ID_CHARS { id } else { id[0..SHORT_ID_CHARS] }
}

pure excerpt(text: Str) -> Str {
  let first = text.split(separator: "\n")[0]
  let safe = tui.safe_single_line(first).trim()
  let count = safe.count_chars()
  if count <= EXCERPT_LIMIT { safe } else { safe[0..EXCERPT_LIMIT] + "..." }
}

proc stamp(ms: Int) -> Str {
  time.format_ms(ms, "%Y-%m-%d %H:%M") ?? { |_| f"{ms}" }
}

pure count_label(messages: Int) -> Str {
  if messages == 1 { "1 msg" } else { f"{messages} msgs" }
}

## Scan `sessions/v2/*` for one workspace's committed sessions, newest first.
export proc list(home: Path, workspace: Str) -> Result[Listing, Error] {
  let empty = Listing(rows: [], total: 0, hidden: 0, pending: 0, empty: 0, unusable: 0)
  let directory = home / "sessions/v2"
  return Ok(empty) unless directory.is_dir() ?? { |_| false }
  var hidden = 0
  var pending = 0
  var empty_count = 0
  var unusable = 0
  let rows: List[Row] = collect {
    for entry in fs.children(directory, ordered: true)? {
      continue unless entry.kind == "dir"
      if !rx"^[0-9a-f]{32}$".matches(entry.name) {
        unusable += 1
        continue
      }
      match store.inspect(home, entry.name) {
        Err(_) => unusable += 1
        Ok(summary) => {
          if summary.workspace != workspace {
            hidden += 1
          } else if summary.life is .Awaiting {
            pending += 1
          } else if summary.life is .Empty {
            empty_count += 1
          } else {
            yield Row(id: summary.id, short: short_id(summary.id), updated: summary.updated, messages: summary.messages, prompt: excerpt(summary.prompt))
          }
        }
      }
    }
  }
  let ordered = rows |> sort-by .id |> sort-by(desc: true) .updated
  let total = ordered.len()
  let bounded = if total > LIST_LIMIT { ordered[0..LIST_LIMIT] } else { ordered }
  Ok(Listing(rows: bounded, total:, hidden:, pending:, empty: empty_count, unusable:))
}

proc label(count: Int, noun: Str) -> Str {
  if count == 1 { f"1 {noun}" } else { f"{count} {noun}s" }
}

## Render one listing as transcript notice lines for the current session id.
export proc render(listing: Listing, current: Str) -> List[Str] {
  var lines = []
  let shown = listing.rows.len()
  if listing.total > shown {
    lines += [f"sessions in this workspace: {listing.total} committed, showing newest {shown} (* = current)"]
  } else {
    lines += [f"sessions in this workspace: {listing.total} committed (* = current)"]
  }
  var marked = false
  if listing.rows.is_empty() {
    lines += ["no committed sessions in this workspace"]
  }
  for index in range(listing.rows.len()) {
    let row = listing.rows[index]
    let is_current = row.id == current
    if is_current { marked = true }
    let marker = if is_current { "* " } else { "  " }
    lines += [f"{marker}{index + 1}. {row.short} {stamp(row.updated)} {count_label(row.messages)} \"{row.prompt}\""]
  }
  if !marked {
    lines += [f"current session {short_id(current)} is not listed"]
  }
  if listing.hidden > 0 {
    let hidden = label(listing.hidden, "other-workspace session")
    lines += [f"{hidden} hidden"]
  }
  let skipped: List[Str] = collect {
    yield f"{listing.pending} pending" when listing.pending > 0
    yield f"{listing.empty} empty" when listing.empty > 0
    yield f"{listing.unusable} unusable" when listing.unusable > 0
  }
  if !skipped.is_empty() {
    let joined = skipped.join(", ")
    lines += [f"skipped: {joined}"]
  }
  if listing.rows.is_empty() {
    lines += ["/new starts a fresh session"]
  } else {
    lines += ["/resume <number|id> switches sessions; /new starts a fresh session"]
  }
  lines
}

proc matching_ids(home: Path, prefix: Str) -> Result[List[Str], Error] {
  let directory = home / "sessions/v2"
  return Ok([]) unless directory.is_dir() ?? { |_| false }
  Ok([entry.name for entry in fs.children(directory, ordered: true)? if entry.kind == "dir" and rx"^[0-9a-f]{32}$".matches(entry.name) and entry.name.starts_with(prefix)])
}

proc refusal(short: Str, cause: Error) -> Choice {
  Refused(f"session {short} is unusable: {cause.message}")
}

## Resolve one `/resume` argument to a committed session and its history.
export proc resume(home: Path, workspace: Str, provider: Str, model: Str, current: Str, argument: Str) -> Result[Choice, Error] {
  let arg = argument.trim()
  if arg.is_empty() {
    return Ok(Refused("usage: /resume <number|id> (run /sessions to list)"))
  }
  var target = ""
  if rx"^[0-9]{1,2}$".matches(arg) {
    let listing = list(home, workspace)?
    let wanted = arg.parse_int() ?? 0
    if wanted < 1 or wanted > listing.rows.len() {
      return Ok(Refused(f"no session {arg} in the listing; run /sessions"))
    }
    target = listing.rows[wanted - 1].id
  } else if rx"^[0-9a-f]{1,32}$".matches(arg) {
    let found = matching_ids(home, arg)?
    if arg in found {
      target = arg
    } else if found.len() == 1 {
      target = found[0]
    } else if found.len() > 1 {
      return Ok(Refused(f"session id {arg} is ambiguous ({found.len()} matches)"))
    } else {
      return Ok(Refused(f"session {arg} not found"))
    }
  } else {
    return Ok(Refused("usage: /resume <number|id> (id is 1-32 lowercase hex)"))
  }
  let short = short_id(target)
  match store.inspect(home, target) {
    Err(cause) => Ok(refusal(short, cause))
    Ok(summary) => {
      return Ok(Refused(f"session {short} belongs to another workspace")) when summary.workspace != workspace
      return Ok(Refused(f"session {short} is pending an unfinished turn")) when summary.life is .Awaiting
      return Ok(Refused(f"session {short} has no committed turns")) when summary.life is .Empty
      return Ok(Refused(f"session {short} uses {summary.provider}/{summary.model}, not {provider}/{model}")) when summary.provider != provider or summary.model != model
      return Ok(Same(target)) when target == current
      let opened = store.begin(home, workspace, target, provider, model, true) ?? { |cause| return Ok(refusal(short, cause)) }
      let found = store.committed(opened) ?? { |cause| return Ok(refusal(short, cause)) }
      Ok(Switched(target, found.history, found.inputs, found.outputs))
    }
  }
}
