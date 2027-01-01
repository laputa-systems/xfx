##! Interactive terminal session over the shared turn runtime.

use bytes
use composition.context
use config.identity
use json
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use session.compact
use session.store
use skills.load as skills
use time
use tui.editor
use tui.input
use tui.screen
use tui.sessions
use tui.term
use tui.view
use turn.runtime
use unix

const POLL_MS = 25

type EventBatch = {events: List[Map[Any]], seen: Int}
type CompactionWork = {session: Str, workspace: Str, instructions: Str}

enum ComposerCommand {
  CompactRequest(Str),
  PromptInput,
}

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
}

enum Done {
  Ticked(List[input.Key], input.Incomplete, Bool, term.Size),
  Turned(runtime.Outcome),
  TurnFailed(Str),
  Compacted(compact.Outcome),
  CompactFailed(Str),
}

proc field_text(fields: Map[Any], key: Str) -> Str {
  let value = fields.get(key) ?? null
  if let Ok(text) = value.require(Str) { text } else { "" }
}

proc clip_text(text: Str, limit: Int) -> Str {
  let safe = tui.safe_single_line(text)
  return safe when safe.count_chars() <= limit
  safe[0..limit] + "..."
}

proc tool_summary(value: Any) -> Str {
  if let Ok(fields) = value.require(Map[Any]) {
    let path = fields.get("path") ?? null
    if let Ok(text) = path.require(Str) { return clip_text(text, 80) }
  }
  clip_text(json.encode(value) ?? "", 80)
}

proc history_entries(messages: List[Any]) -> List[screen.Entry] {
  var tool_names: Map[Any] = {}
  var entries: List[screen.Entry] = []
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      let role = field_text(fields, "role")
      let content = field_text(fields, "content")
      if role == "user" {
        entries += [screen.Prompt(content)]
      } else if role == "assistant" {
        if !content.is_empty() {
          entries += [screen.Reply(content)]
        }
        let calls = fields.get("tool_calls") ?? null
        if let Ok(items) = calls.require(List[Any]) {
          for item in items {
            if let Ok(call) = item.require(Map[Any]) {
              let id = field_text(call, "id")
              var name = ""
              var arguments: Any = {}
              let function_value = call.get("function") ?? null
              if let Ok(function) = function_value.require(Map[Any]) {
                name = field_text(function, "name")
                let raw = field_text(function, "arguments")
                if let Ok(decoded) = json.decode(raw) { arguments = decoded }
              }
              if !id.is_empty() { tool_names[id] = name }
              entries += [screen.ToolStart(name, tool_summary(arguments))]
            }
          }
        }
      } else if role == "tool" {
        let id = field_text(fields, "tool_call_id")
        var name = "tool"
        if id in tool_names {
          if let Ok(found) = (tool_names.get(id) ?? null).require(Str) { name = found }
        }
        let first = content.split("\n")[0]
        entries += [screen.ToolEnd(name, "completed", clip_text(first, 120))]
      }
    }
  }
  entries
}

proc fold(current: screen.Screen, event: Map[Any]) -> screen.Screen {
  let kind = field_text(event, "kind")
  if kind == "message" {
    return screen.apply(current, .Replied(field_text(event, "text")))
  }
  if kind == "tool_start" {
    return screen.apply(current, .ToolStarted(field_text(event, "name"), tool_summary(event.get("arguments") ?? null)))
  }
  if kind == "tool_end" {
    return screen.apply(current, .ToolFinished(field_text(event, "name"), field_text(event, "status"), clip_text(field_text(event, "text"), 120)))
  }
  if kind == "compacted" {
    let raw = event.get("count") ?? null
    let count = if let Ok(found) = raw.require(Int) { found } else { 0 }
    let message = if count == 1 { "compacted 1 message into a summary; conversation continues" } else { f"compacted {count} messages into a summary; conversation continues" }
    return screen.apply(current, .ShowNotice(message))
  }
  current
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

proc new_events(path: Path, seen: Int) -> EventBatch {
  let raw = if let Ok(text) = path.read_text() { text } else { "" }
  var count = 0
  let events = collect {
    for line in raw.split("\n") {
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

proc make_ask(cfg: identity.AcpConfig, workspace: Str, id: Str, text: Str, system: Str, mode: pmode.Mode) -> Result[identity.Ask, Error] {
  let policy = cfg.permission
  var rules = permission.decode(policy.get("read") ?? "deny")
  var tools = cfg.tools
  if mode == .FullAccess {
    rules = permission.Scope(true, [])
    tools = identity.TOOLS
  }
  Ok(identity.Ask(
    home: cfg.home, provider: cfg.provider, route: cfg.route, url: cfg.url, model: cfg.model, effort: cfg.effort,
    prompt: text, mode: .Interactive, resume: id, save: true, steps: cfg.steps, timeout: cfg.deadline_ms * 1ms, timeout_ms: cfg.deadline_ms,
    rules:, policy:, permission_mode: mode, workspace:, mcp_limit: cfg.mcp_limit, system:, tools:, auth_path: cfg.auth_path,
    subagent: cfg.subagent, compaction: cfg.compaction,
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

proc parse_command(text: Str) -> ComposerCommand {
  return CompactRequest("") when text == "/compact"
  return CompactRequest(text[9..text.count_chars()].trim()) when text.starts_with("/compact ")
  PromptInput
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

proc chrome_of(cfg: identity.AcpConfig, mode: pmode.Mode) -> view.Chrome {
  var effort = null
  if cfg.effort_levels {
    let name = identity.effort_name(cfg.effort)
    if name != "low" { effort = name }
  }
  view.Chrome(mode:, model: cfg.model, context_window: cfg.context_window, effort:)
}

proc paint(size: term.Size, state: screen.Screen, composer: input.Composer, chrome: view.Chrome, exit_hint: Bool) {
  let frame = view.compose(state, composer.text, composer.cursor, size.cols, size.rows, chrome, exit_hint)
  term.write(1, term.frame(frame))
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
      match compact.summarize(cfg, job.session, job.workspace, job.instructions, control / "cancel", control / "signal") {
        Ok(outcome) => Ok(Compacted(outcome)),
        Err(cause) => Ok(CompactFailed(clip_text(cause.message, 160))),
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

## Run the interactive terminal session until exit, EOF or a captured signal.
export proc serve(cfg: identity.AcpConfig) -> Result[Str?, Error] {
  let workspace = f"{fs.cwd()?.resolve()?}"
  var session_id = ""
  var mode = cfg.permission_mode
  var state = screen.empty()
  var session_ready = false
  if let wanted = cfg.resume {
    let opened = store.begin(cfg.home, workspace, wanted, cfg.provider, cfg.model, true) ?? { |cause| return Err(runtime.TurnError.Session(cause)) }
    let found = store.committed(opened) ?? { |cause| return Err(runtime.TurnError.Session(cause)) }
    session_id = wanted
    session_ready = true
    state = screen.restore(history_entries(found.history), screen.Usage(inputs: found.inputs, outputs: found.outputs, context: 0))
  } else {
    session_id = random.secure_bytes(16)?.hex()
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
  var queued_prompt = null
  var pending_compact = null
  var event_file = control / "unused.jsonl"
  var event_seen = 0
  var turn_seq = 0
  var active_dir = null
  var editor_signals = []
  var polling = true
  var exit_armed = false
  var turn_started = 0
  let user_home = fp"{e"HOME"?}"
  paint(size, state, composer, chrome_of(cfg, mode), exit_armed) ?? { |cause| return Err(cause) }

  var context_text = ""
  var skill_listing = skills.Listing(skills: [], diagnostics: [])
  match context.compose(fp"{workspace}", user_home) {
    Ok(found) => {
      context_text = found.text
      skill_listing = found.listing
    }
    Err(cause) => {
      state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
      paint(size, state, composer, chrome_of(cfg, mode), exit_armed) ?? { |problem| return Err(problem) }
    }
  }

  if children.awaits_trust(cfg.home, workspace) {
    state = screen.apply(state, .ShowNotice("project .mcp.json is ignored until this folder is trusted; run xfx trust"))
    paint(size, state, composer, chrome_of(cfg, mode), exit_armed) ?? { |problem| return Err(problem) }
  }

  let initial: List[Work] = [Poll(input.empty_pending())]
  let queue = initial.to_queue()
  for done in queue |> par-map(jobs: 2) { |work| perform(work, cfg, control)? } {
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
          if active { let _ = (control / "cancel").write_atomic("") }
        }
      }
      Turned(outcome) => {
        let batch = new_events(event_file, event_seen)
        event_seen = batch.seen
        for event in batch.events { state = fold(state, event) }
        let now = time.monotonic() ?? turn_started
        let seconds = if now > turn_started { (now - turn_started) / 1000000000 } else { 0 }
        state = screen.apply(state, .Settled(stop_of(outcome.stop), seconds, outcome.inputs, outcome.outputs))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
        if queued_prompt != null {
          pending_prompt = queued_prompt
          queued_prompt = null
        }
        dirty = true
      }
      TurnFailed(message) => {
        let batch = new_events(event_file, event_seen)
        event_seen = batch.seen
        for event in batch.events { state = fold(state, event) }
        state = screen.apply(state, .Errored(message))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
        dirty = true
      }
      Compacted(outcome) => {
        state = screen.apply(state, .Compacted(outcome.summarized, outcome.inputs, outcome.outputs))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
        if queued_prompt != null {
          pending_prompt = queued_prompt
          queued_prompt = null
        }
        dirty = true
      }
      CompactFailed(message) => {
        state = screen.apply(state, .Errored(message))
        active = false
        active_dir = null
        let _ = (control / "cancel").remove()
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
        dirty = true
        continue
      }
      if stop_signal == null {
        stop_signal = signal
        let _ = (control / "signal").write_atomic(signal)
        let _ = (control / "cancel").write_atomic("")
        running = false
        if active { state = screen.apply(state, .ShowNotice("interrupted")) }
        dirty = true
      }
    }

    for key in keys {
      guard state.permission == null else {
        let request = state.permission
        match key {
          input.Insert(value) => {
            if value == "y" or value == "Y" {
              if let dir = active_dir { answer_permission(dir, request.id, true) ?? { |cause| return Err(cause) } }
              state = screen.apply(state, .Resolved)
              dirty = true
            } else if value == "n" or value == "N" {
              if let dir = active_dir { answer_permission(dir, request.id, false) ?? { |cause| return Err(cause) } }
              state = screen.apply(state, .Resolved)
              dirty = true
            }
          }
          input.Escape => {
            if let dir = active_dir { answer_permission(dir, request.id, false) ?? { |cause| return Err(cause) } }
            state = screen.apply(state, .Resolved)
            dirty = true
          }
          input.Interrupt => {
            let _ = (control / "cancel").write_atomic("")
            state = screen.apply(state, .Resolved)
            dirty = true
          }
          else => {}
        }
        continue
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
          composer = input.submit(composer)
          if !typed.is_empty() {
            if let perm = permissions_command(typed) {
              match perm {
                Show => {
                  state = screen.apply(state, .ShowNotice(permissions_summary(mode, cfg.permission)))
                }
                Set(next) => {
                  mode = next
                  state = screen.apply(state, .ShowNote(f"permissions: mode set to {pmode.mode_label(next)}"))
                }
                Reset => {
                  mode = pmode.Ask
                  state = screen.apply(state, .ShowNote("permissions: permissions reset to ask, session grants cleared"))
                }
                Usage => {
                  state = screen.apply(state, .ShowNotice("usage: /permissions [ask|auto|full-access|reset]"))
                }
              }
            } else if let command = sessions.command(typed) {
              let busy = active or pending_prompt != null or queued_prompt != null
              match command {
                sessions.List => {
                  match sessions.list(cfg.home, workspace) {
                    Ok(listing) => {
                      let lines = sessions.render(listing, session_id)
                      state = screen.apply(state, .ShowNotice(lines.join("\n")))
                    }
                    Err(cause) => {
                      state = screen.apply(state, .Errored(f"session listing failed: {clip_text(cause.message, 160)}"))
                    }
                  }
                }
                sessions.Resume(argument) => {
                  if busy {
                    state = screen.apply(state, .ShowNotice("cannot switch sessions while a turn is running; cancel it first"))
                  } else {
                    match sessions.resume(cfg.home, workspace, cfg.provider, cfg.model, session_id, argument) {
                      Ok(choice) => {
                        match choice {
                          sessions.Switched(id, history, inputs, outputs) => {
                            session_id = id
                            session_ready = true
                            state = screen.restore(history_entries(history), screen.Usage(inputs:, outputs:, context: 0))
                            state = screen.apply(state, .ShowNotice(f"resumed session {sessions.short_id(id)}"))
                          }
                          sessions.Same(id) => {
                            state = screen.apply(state, .ShowNotice(f"already in session {sessions.short_id(id)}"))
                          }
                          sessions.Refused(reason) => {
                            state = screen.apply(state, .ShowNotice(reason))
                          }
                        }
                      }
                      Err(cause) => {
                        state = screen.apply(state, .Errored(f"session navigation failed: {clip_text(cause.message, 160)}"))
                      }
                    }
                  }
                }
                sessions.New => {
                  if busy {
                    state = screen.apply(state, .ShowNotice("cannot start a new session while a turn is running; cancel it first"))
                  } else {
                    match random.secure_bytes(16) {
                      Ok(fresh_bytes) => {
                        let fresh = fresh_bytes.hex()
                        session_id = fresh
                        session_ready = false
                        state = screen.empty()
                        state = screen.apply(state, .ShowNotice(f"new session {sessions.short_id(fresh)}"))
                      }
                      Err(cause) => {
                        state = screen.apply(state, .Errored(f"new session failed: {clip_text(cause.message, 160)}"))
                      }
                    }
                  }
                }
              }
            } else {
              match parse_command(typed) {
                CompactRequest(instructions) => {
                  if active {
                    state = screen.apply(state, .ShowNotice("cannot compact while a turn is running"))
                  } else if !session_ready {
                    state = screen.apply(state, .ShowNotice("nothing to compact"))
                  } else {
                    pending_compact = instructions
                  }
                }
                PromptInput => {
                  let text = explicit_prompt(skill_listing, typed) ?? typed
                  if active {
                    queued_prompt = text
                    state = screen.apply(state, .ShowNotice(f"queued: {typed}"))
                  } else {
                    pending_prompt = text
                    state = screen.apply(state, .Submitted(typed))
                  }
                }
              }
            }
          }
          dirty = true
        }
        input.Interrupt => {
          if exit_armed {
            running = false
          } else if active {
            let _ = (control / "cancel").write_atomic("")
            exit_armed = true
            dirty = true
          } else {
            composer = input.clear(composer)
            exit_armed = true
            dirty = true
          }
        }
        input.Eof => {
          if !active and composer.text.is_empty() { running = false }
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
          state = screen.apply(state, .Scrolled(size.rows))
          dirty = true
        }
        input.PageDown => {
          state = screen.apply(state, .Scrolled(0 - size.rows))
          dirty = true
        }
        input.Escape => {
          if active {
            let _ = (control / "cancel").write_atomic("")
            state = screen.apply(state, .ShowNotice("cancelling"))
            dirty = true
          } else if exit_armed {
            exit_armed = false
            dirty = true
          }
        }
        input.BackTab => {
          mode = pmode.mode_cycle(mode)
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
    }

    if !active and running and pending_compact != null {
      let instructions = pending_compact
      pending_compact = null
      let s = store.Store(home: cfg.home, id: session_id, workspace:, provider: cfg.provider, model: cfg.model)
      match store.history(s) {
        Ok(history) => {
          if history.is_empty() {
            state = screen.apply(state, .ShowNotice("nothing to compact"))
          } else {
            active = true
            active_dir = null
            state = screen.apply(state, .ShowNotice("compacting conversation"))
            queue.push(Compact(CompactionWork(session: session_id, workspace:, instructions:)))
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
      if !session_ready {
        if let Err(cause) = store.begin(cfg.home, workspace, session_id, cfg.provider, cfg.model, false) {
          state = screen.apply(state, .Errored(clip_text(cause.message, 160)))
          dirty = true
        } else {
          session_ready = true
        }
      }
      if session_ready {
        match make_ask(cfg, workspace, session_id, text, context_text, mode) {
          Ok(ask) => {
            turn_seq += 1
            turn_started = time.monotonic() ?? 0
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
              let key = field_text(fields, "key")
              let path = field_text(fields, "path")
              if !id.is_empty() {
                state = screen.apply(state, .PermissionAsked(id, key, path))
                dirty = true
              }
            }
          }
        }
      }
    }

    if dirty {
      paint(size, state, composer, chrome_of(cfg, mode), exit_armed) ?? { |cause| return Err(cause) }
    }

    if running or active {
      if !polling {
        polling = true
        queue.push(Poll(pending))
      }
    }
  }
  Ok(stop_signal)
}
