##! FX 0.0.14/v1 session fixtures for the terminal UI: read-only listing, the
##! converted transcript FX shows on resume, and import into XFX's own journal.
##!
##! FX v1 sessions live under `<home>/sessions/<id>/` with `session.json`
##! (`schema_version` 4), `events.jsonl` (`schema_version` 3) and
##! `permissions.json` (saved rules); an unfinished session also carries
##! `recovery.json`. FX 0.0.21 converts them on open; XFX reads them for the
##! /resume picker, `-c`, `-r <id>` and imports the committed history into its
##! own `sessions/v2` journal so later turns continue from a real XFX session.
use bytes
use fs
use hash
use json
use session.store
use time
use tui
use tui.overlay
use tui.screen

const MAX_FILE = 4 * 1024 * 1024

## One FX v1 session as read from disk.
export type V1 = {
  id: Str,
  title: Str,
  workspace: Str,
  provider: Str,
  model: Str,
  created: Int,
  updated: Int,
  events: List[Any],
  rules: List[Str],
  recovery: Map[Any]?,
}

## One FX v1 session in the /resume picker: id, title, workspace, last activity and turn count.
export type Listed = {id: Str, title: Str, workspace: Str, updated: Int, turns: Int}

proc field_text(fields: Map[Any], key: Str) -> Str {
  let value = fields.get(key) ?? null
  if let Ok(text) = value.require(Str) { text } else { "" }
}

proc field_int(fields: Map[Any], key: Str) -> Int {
  let value = fields.get(key) ?? null
  if let Ok(number) = value.require(Int) { number } else { 0 }
}

proc read_text(root: FsRoot, rel: RelPath) -> Result[Str, Error] {
  let snapshot = root.read_regular(rel, max_bytes: MAX_FILE)?
  snapshot.data.utf8() ?? { |_| fail "session file is not UTF-8" }
}

proc read_optional(root: FsRoot, rel: RelPath) -> Str? {
  let snapshot = root.read_regular(rel, max_bytes: MAX_FILE) ?? { |_| return null }
  snapshot.data.utf8() ?? { |_| return null }
}

proc json_object(text: Str) -> Result[Map[Any], Error] {
  let decoded = json.decode(text) ?? { |_| fail "malformed session metadata" }
  decoded.require(Map[Any])?
}

# The events of one events.jsonl file, each line's `event` object in order.
proc parse_events(text: Str) -> List[Any] {
  collect {
    for line in text.split("\n") {
      continue when line.trim().is_empty()
      if let Ok(decoded) = json.decode(line) {
        if let Ok(record) = decoded.require(Map[Any]) {
          if let Ok(event) = (record.get("event") ?? null).require(Map[Any]) {
            yield event
          }
        }
      }
    }
  }
}

# The saved permission rules of one permissions.json file, as the /permissions panel lists them.
proc parse_rules(text: Str) -> List[Str] {
  collect {
    if let Ok(decoded) = json.decode(text) {
      if let Ok(record) = decoded.require(Map[Any]) {
        if let Ok(rules) = (record.get("rules") ?? null).require(List[Any]) {
          for item in rules {
            if let Ok(rule) = item.require(Map[Any]) {
              let number = field_int(rule, "id")
              let decision = field_text(rule, "decision")
              let identity = field_text(rule, "display_identity")
              if !identity.is_empty() { yield f"{number} {decision} {identity}" }
            }
          }
        }
      }
    }
  }
}

## Read one FX v1 session by id; an FX v2 session directory is not a v1 session.
export proc read(home: Path, id: Str) -> Result[V1, Error] {
  fail "invalid session id" unless rx"^[A-Za-z0-9_-]{6,64}$".matches(id) and id != "v2"
  let root = fs.open_root(home)?
  let metadata_rel = fp"sessions/{id}/session.json".require(RelPath)?
  fail "missing session metadata" unless root.exists(metadata_rel)
  let metadata = json_object(read_text(root, metadata_rel)?)?
  fail "not a v1 session" unless field_int(metadata, "schema_version") == 4
  let events_rel = fp"sessions/{id}/events.jsonl".require(RelPath)?
  let events = parse_events(read_optional(root, events_rel) ?? "")
  var rules: List[Str] = []
  if let permissions = read_optional(root, fp"sessions/{id}/permissions.json".require(RelPath)?) {
    rules = parse_rules(permissions)
  }
  var recovery: Map[Any]? = null
  if let raw = read_optional(root, fp"sessions/{id}/recovery.json".require(RelPath)?) {
    if let Ok(decoded) = json.decode(raw) {
      if let Ok(fields) = decoded.require(Map[Any]) { recovery = fields }
    }
  }
  let workspace = if field_text(metadata, "workspace_root") != "" { field_text(metadata, "workspace_root") } else { field_text(metadata, "origin_workspace_root") }
  let created = field_int(metadata, "created_at_ms")
  var updated = field_int(metadata, "updated_at_ms")
  if updated == 0 { updated = created }
  Ok(V1(
    id:,
    title: field_text(metadata, "title"),
    workspace:,
    provider: field_text(metadata, "provider"),
    model: field_text(metadata, "model"),
    created:,
    updated:,
    events:,
    rules:,
    recovery:,
  ))
}

## Every FX v1 session under `<home>/sessions/<id>/`, ordered by id.
export proc list(home: Path) -> List[V1] {
  let directory = home / "sessions"
  if !(directory.is_dir() ?? { |_| false }) { return [] }
  var out: List[V1] = []
  match fs.children(directory, ordered: true) {
    Err(_) => {}
    Ok(children) => {
      for entry in children {
        continue unless entry.kind == "dir"
        continue unless rx"^[A-Za-z0-9_-]{6,64}$".matches(entry.name) and entry.name != "v2"
        match read(home, entry.name) {
          Ok(session) => { out += [session] }
          Err(_) => {}
        }
      }
    }
  }
  out
}

# The first user prompt of a v1 session, for a title the metadata lacks.
proc first_prompt(session: V1) -> Str {
  for event in session.events {
    if let Ok(fields) = event.require(Map[Any]) {
      if let Ok(user) = (fields.get("user") ?? null).require(Map[Any]) {
        let text = field_text(user, "text")
        if !text.trim().is_empty() { return text }
      }
    }
  }
  ""
}

# How many turns a v1 session's events hold, for the picker's turn count.
proc turn_count(session: V1) -> Int {
  var completed = 0
  for event in session.events {
    if let Ok(fields) = event.require(Map[Any]) {
      if "turn_completed" in fields { completed += 1 }
    }
  }
  completed
}

## The FX v1 sessions in one /resume scope (0 current workspace, 1 all), newest first.
export proc picker_rows(home: Path, workspace: Str, scope: Int) -> List[Listed] {
  collect {
    for session in list(home) {
      continue when scope == 0 and session.workspace != workspace
      let title = if session.title.trim().is_empty() { first_prompt(session) } else { session.title }
      yield Listed(id: session.id, title: title, workspace: session.workspace, updated: session.updated, turns: turn_count(session))
    }
  }
}

# The checkpoint map of an unfinished session's recovery.json, when present.
proc recovery_checkpoint(session: V1) -> Map[Any]? {
  var found: Map[Any]? = null
  if let recovery = session.recovery {
    let checkpoint = recovery.get("checkpoint") ?? null
    if let Ok(fields) = checkpoint.require(Map[Any]) { found = fields }
  }
  found
}

## The resume notice title FX shows for a v1 session.
export proc title_of(session: V1) -> Str {
  return session.title unless session.title.trim().is_empty()
  let prompt = first_prompt(session)
  for line in prompt.split("\n") {
    let trimmed = tui.safe_single_line(line).trim()
    if !trimmed.is_empty() { return trimmed }
  }
  "Untitled session"
}

## The transcript entries FX 0.0.21 shows after converting a v1 session:
## each completed turn with its summary row, a context checkpoint hiding what it
## summarized, a cancelled turn as `▪ Cancelled · What can fx do differently?`,
## a recovered unfinished turn as `✗ Failed`, and a failed image tool call row.
export proc entries(session: V1) -> List[screen.Entry] {
  var out: List[screen.Entry] = []
  var events = session.events
  # A context checkpoint summarizes everything before it; the summary is not shown.
  var start = 0
  for index in range(events.len()) {
    if let Ok(fields) = events[index].require(Map[Any]) {
      if "context_checkpoint" in fields { start = index + 1 }
    }
  }
  var latest_user = ""
  var pending_reply = ""
  var vision_pending = false
  let checkpoint = recovery_checkpoint(session)
  var recovered = false
  for index in range(start, events.len()) {
    let event = events[index]
    if let Ok(fields) = event.require(Map[Any]) {
      if let Ok(user) = (fields.get("user") ?? null).require(Map[Any]) {
        let text = field_text(user, "text")
        latest_user = text
        pending_reply = ""
        vision_pending = false
        recovered = checkpoint != null
        out += [screen.Prompt(text)]
        continue
      }
      if recovered { continue }
      if let Ok(assistant) = (fields.get("assistant") ?? null).require(Map[Any]) {
        pending_reply = field_text(assistant, "text")
        out += [screen.Reply(pending_reply)]
        continue
      }
      if let Ok(call) = (fields.get("tool_call") ?? null).require(Map[Any]) {
        if field_text(call, "tool_name") == "vision" { vision_pending = true }
        continue
      }
      if "tool_result" in fields {
        if vision_pending {
          vision_pending = false
          out += [screen.ToolLine("Couldn't inspect images ✗")]
        }
        continue
      }
      if let Ok(done) = (fields.get("turn_completed") ?? null).require(Map[Any]) {
        var seconds = 0
        var outputs = 0
        if let Ok(summary) = (done.get("turn_summary") ?? null).require(Map[Any]) {
          seconds = field_int(summary, "turn_duration_ms") / 1000
          if let Ok(progress) = (summary.get("token_progress") ?? null).require(Map[Any]) {
            outputs = field_int(progress, "output_tokens")
          }
        }
        out += [screen.Summary(seconds, screen.prompt_tokens(latest_user), outputs, "")]
        continue
      }
      if let Ok(interrupted) = (fields.get("interrupted") ?? null).require(Map[Any]) {
        let partial = field_text(interrupted, "partial_text")
        if !partial.is_empty() { out += [screen.Reply(partial)] }
        let reason = field_text(interrupted, "reason")
        if reason == "cancelled" { out += [screen.CancelLine("What can fx do differently?")] } else { out += [screen.FailedLine("Failed")] }
        continue
      }
    }
  }
  if let checkpoint_fields = checkpoint {
    if let Ok(user) = (checkpoint_fields.get("user") ?? null).require(Map[Any]) {
      let text = field_text(user, "text")
      let assistant = field_text(checkpoint_fields, "assistant_source")
      let cause = field_text(checkpoint_fields, "cause")
      out += [screen.Prompt(text)]
      if !assistant.is_empty() { out += [screen.Reply(assistant)] }
      if cause == "cancelled" { out += [screen.CancelLine("What can fx do differently?")] } else { out += [screen.FailedLine("Failed")] }
    }
  }
  out
}

# One v1 event turn as chat messages for the imported XFX history.
proc message(role: Str, content: Str) -> Any {
  {role: role, content: content}
}

## Import a v1 session's committed turns into a fresh XFX v2 session; returns its id.
export proc import(home: Path, session: V1) -> Result[Str, Error] {
  let fresh = random.secure_bytes(16)?.hex()
  let s = store.begin(home, session.workspace, fresh, session.provider, session.model, false)?
  var messages: List[Any] = []
  var index = 0
  while index < session.events.len() {
    let event = session.events[index]
    index += 1
    if let Ok(fields) = event.require(Map[Any]) {
      if let Ok(user) = (fields.get("user") ?? null).require(Map[Any]) {
        messages += [message("user", field_text(user, "text"))]
        continue
      }
      if let Ok(assistant) = (fields.get("assistant") ?? null).require(Map[Any]) {
        let text = field_text(assistant, "text")
        # The unfinished turn's assistant text is replaced by the recovery checkpoint below.
        if recovery_checkpoint(session) == null and !text.is_empty() {
          messages += [message("assistant", text)]
        }
        continue
      }
      if "turn_completed" in fields {
        store.pending(s, messages)?
        store.finish(s, messages, [])?
        continue
      }
      if let Ok(interrupted) = (fields.get("interrupted") ?? null).require(Map[Any]) {
        let partial = field_text(interrupted, "partial_text")
        if !partial.is_empty() { messages += [message("assistant", partial)] }
        store.pending(s, messages)?
        let reason = field_text(interrupted, "reason")
        store.interrupt(s, messages, if reason == "cancelled" { "cancelled" } else { "failed" })?
      }
    }
  }
  if let checkpoint_fields = recovery_checkpoint(session) {
    if !checkpoint_fields.is_empty() {
      if let Ok(user) = (checkpoint_fields.get("user") ?? null).require(Map[Any]) {
        let text = field_text(user, "text")
        # The unfinished turn's user prompt may already be in the messages.
        var present = false
        if !messages.is_empty() {
          if let Ok(last) = messages[messages.len() - 1].require(Map[Any]) {
            if field_text(last, "role") == "user" and field_text(last, "content") == text { present = true }
          }
        }
        if !present { messages += [message("user", text)] }
      }
      let assistant = field_text(checkpoint_fields, "assistant_source")
      if !assistant.is_empty() { messages += [message("assistant", assistant)] }
      store.pending(s, messages)?
      store.interrupt(s, messages, "failed")?
    }
  }
  Ok(fresh)
}

## The session id remembered for one workspace under `<home>/continue/<sha256(workspace)>`.
export proc remembered(home: Path, workspace: Str) -> Result[Str?, Error] {
  let digest = hash.sha256(bytes.from_text(workspace)).hex()
  let path = home / "continue" / digest
  let raw = path.read_text() ?? { |_| return Ok(null) }
  let text = raw.trim()
  if text.is_empty() { return Ok(null) }
  Ok(text)
}

## The newest FX v1 session of one workspace, for `-c` when no pointer remembers a session.
export proc newest(home: Path, workspace: Str) -> V1? {
  var best: V1? = null
  for session in list(home) {
    continue unless session.workspace == workspace
    if let current = best {
      continue when session.updated <= current.updated
    }
    best = session
  }
  best
}
