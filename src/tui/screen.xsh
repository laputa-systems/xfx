##! Pure screen state for the interactive terminal session: transcript entries, usage and notices.

## Terminal state of the displayed turn.
export enum Stop { EndTurn, Cancelled, Refused, MaxTurnRequests, MaxTokens, StoppedOn }

## One transcript entry; the view renders it at the terminal width.
export enum Entry {
  Prompt(Str),
  Reply(Str),
  ToolStart(Str, Str),
  ToolEnd(Str, Str, Str),
  Summary(Int, Int, Int),
  Notice(Str),
  Failure(Str),
  SystemLine(Str, Str),
  InfoLine(Str),
  CancelLine(Str),
  FailedLine(Str),
  SuccessLine(Str),
  ToolLine(Str),
}

## One input event folded into the screen.
export enum Event {
  Submitted(Str),
  Replied(Str),
  ToolStarted(Str, Str),
  ToolFinished(Str, Str, Str),
  Settled(Stop, Int, Int, Int),
  UsageAdded(Int, Int),
  ContextCompacted(Int),
  Errored(Str),
  ShowNotice(Str),
  ShowInfo(Str),
  ShowSystem(Str, Str),
  ShowCancel(Str),
  ShowFailed(Str),
  ShowSuccess(Str),
  ShowToolLine(Str),
  ShowNote(Str),
  PermissionAsked(Str, Str, Str),
  Resolved,
  Scrolled(Int),
}

## One pending tool permission request.
export type Permission = {id: Str, key: Str, path: Str}

## Session token totals and the provider input tokens this run has used as context.
export type Usage = {inputs: Int, outputs: Int, context: Int}

## Everything the renderer needs for one terminal frame; `welcome` is false
## when a resumed session's history replaces the welcome header.
export type Screen = {entries: List[Entry], usage: Usage, scroll: Int, busy: Bool, permission: Permission?, note: Str, pending: Int, welcome: Bool = true}

const MAX_ENTRIES = 2000

## A fresh screen with no transcript entries.
export pure empty() -> Screen {
  Screen(entries: [], usage: Usage(inputs: 0, outputs: 0, context: 0), scroll: 0, busy: false, permission: null, note: "", pending: 0, welcome: true)
}

pure push(entries: List[Entry], entry: Entry) -> List[Entry] {
  let combined = [@entries, entry]
  return combined when combined.len() <= MAX_ENTRIES
  combined[combined.len() - MAX_ENTRIES..combined.len()]
}

## FX's prompt token estimate: each whitespace-delimited span costs ceil(bytes / 4).
export pure prompt_tokens(text: Str) -> Int {
  var total = 0
  var span = 0
  for index in range(text.count_chars()) {
    let ch = text[index..index + 1]
    if ch == " " or ch == "\n" or ch == "\t" or ch == "\r" {
      total += (span + 3) / 4
      span = 0
    } else {
      span += ch.byte_len()
    }
  }
  total + (span + 3) / 4
}

## Render one stop label for a notice row.
export pure stop_label(stop: Stop) -> Str {
  match stop {
    EndTurn => "end_turn"
    Cancelled => "cancelled"
    Refused => "refused"
    MaxTurnRequests => "max_turn_requests"
    MaxTokens => "max_tokens"
    StoppedOn => "stopped_on"
  }
}

pure state(entries: List[Entry], usage: Usage, scroll: Int, busy: Bool, permission: Permission?, note: Str, pending: Int, welcome: Bool = true) -> Screen {
  Screen(entries:, usage:, scroll:, busy:, permission:, note:, pending:, welcome:)
}

## Restore a screen from committed transcript entries and session usage totals;
## a restored screen shows no welcome header unless asked.
export pure restore(entries: List[Entry], usage: Usage, welcome: Bool = false) -> Screen {
  state(entries, usage, 0, false, null, "", 0, welcome)
}

## Drop the transient info lines (an idle command's feedback) before a new line.
export pure clear_info(screen: Screen) -> Screen {
  var kept: List[Entry] = []
  var changed = false
  for entry in screen.entries {
    match entry {
      InfoLine(_) => { changed = true }
      else => { kept += [entry] }
    }
  }
  return screen when !changed
  Screen(entries: kept, usage: screen.usage, scroll: screen.scroll, busy: screen.busy, permission: screen.permission, note: screen.note, pending: screen.pending, welcome: screen.welcome)
}

## Fold one event into the screen; scroll changes do not disturb other state.
export pure apply(screen: Screen, event: Event) -> Screen {
  match event {
    Submitted(text) => {
      state(push(screen.entries, Prompt(text)), screen.usage, 0, true, screen.permission, "", prompt_tokens(text), screen.welcome)
    }
    Replied(text) => {
      state(push(screen.entries, Reply(text)), screen.usage, screen.scroll, true, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ToolStarted(name, summary) => {
      state(push(screen.entries, ToolStart(name, summary)), screen.usage, screen.scroll, true, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ToolFinished(name, status, text) => {
      state(push(screen.entries, ToolEnd(name, status, text)), screen.usage, screen.scroll, true, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    Settled(stop, seconds, inputs, outputs) => {
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs, context: screen.usage.context + inputs)
      var entries = push(screen.entries, Summary(seconds, screen.pending, outputs))
      entries = push(entries, Notice(stop_label(stop))) unless stop is EndTurn
      state(entries, usage, screen.scroll, false, null, screen.note, 0, screen.welcome)
    }
    UsageAdded(inputs, outputs) => {
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs, context: screen.usage.context)
      state(screen.entries, usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ContextCompacted(seconds) => {
      let usage = Usage(inputs: screen.usage.inputs, outputs: screen.usage.outputs, context: 0)
      state(push(screen.entries, SuccessLine(f"Context compacted ({seconds}s)")), usage, screen.scroll, false, null, screen.note, screen.pending, screen.welcome)
    }
    Errored(text) => {
      state(push(screen.entries, Failure(text)), screen.usage, screen.scroll, false, null, screen.note, screen.pending, screen.welcome)
    }
    ShowNotice(text) => {
      state(push(screen.entries, Notice(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowInfo(text) => {
      state(push(screen.entries, InfoLine(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowSystem(label, text) => {
      state(push(screen.entries, SystemLine(label, text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowCancel(text) => {
      state(push(screen.entries, CancelLine(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowFailed(text) => {
      state(push(screen.entries, FailedLine(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowSuccess(text) => {
      state(push(screen.entries, SuccessLine(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowToolLine(text) => {
      state(push(screen.entries, ToolLine(text)), screen.usage, screen.scroll, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
    ShowNote(text) => {
      state(screen.entries, screen.usage, screen.scroll, screen.busy, screen.permission, text, screen.pending, screen.welcome)
    }
    PermissionAsked(id, key, path) => {
      state(screen.entries, screen.usage, screen.scroll, screen.busy, Permission(id:, key:, path:), screen.note, screen.pending, screen.welcome)
    }
    Resolved => {
      state(screen.entries, screen.usage, screen.scroll, screen.busy, null, screen.note, screen.pending, screen.welcome)
    }
    Scrolled(delta) => {
      let next = screen.scroll + delta
      let limit = screen.entries.len()
      let clamped = if next < 0 { 0 } else if next > limit { limit } else { next }
      state(screen.entries, screen.usage, clamped, screen.busy, screen.permission, screen.note, screen.pending, screen.welcome)
    }
  }
}
