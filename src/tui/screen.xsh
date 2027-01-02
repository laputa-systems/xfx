##! Pure screen state for the interactive terminal session: transcript entries, usage, activity and notices.

## Terminal state of the displayed turn.
export enum Stop { EndTurn, Cancelled, Refused, MaxTurnRequests, MaxTokens, StoppedOn }

## One tool call in a transcript tool group.
export type ToolCall = {id: Str, name: Str, arguments: Map[Any], status: Str, text: Str}

## One transcript entry; the view renders it at the terminal width.
export enum Entry {
  Prompt(Str),
  Reply(Str),
  Streaming(Str),
  ToolStart(Str, Str),
  ToolEnd(Str, Str, Str),
  ToolGroup(List[ToolCall]),
  Summary(Int, Int, Int, Str),
  Notice(Str),
  Failure(Str),
  SystemLine(Str, Str),
  RawLine(Str),
  InfoLine(Str),
  CancelLine(Str),
  FailedLine(Str),
  SuccessLine(Str),
  ToolLine(Str),
  Rejected(Str),
  RejectedHint,
  CancelledNotice,
  Question(Str, Str),
}

## One input event folded into the screen.
export enum Event {
  Submitted(Str),
  Replied(Str),
  ToolStarted(Str, Str),
  ToolFinished(Str, Str, Str),
  Settled(Stop, Int, Int, Int, Str),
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
  ApprovalAsked(Permission),
  Resolved,
  Scrolled(Int),
  Delta(Str),
  StreamStart,
  StepDone(Str, Int),
  ToolBegan(Str, Str, Map[Any]),
  ToolEnded(Str, Str, Str),
  Steer(Str),
  Heartbeat(Int, Bool),
  InterruptArmed,
  InterruptDisarmed,
  ApprovalMoved(Int),
  RejectedBody(Str),
  RetryRow(Str),
  QuestionAsked(QuestionState),
  QuestionMoved(Int),
  QuestionAnswered(Int),
  QuestionDismissed,
}

## One pending tool permission request, and the approval panel's selection.
export type Permission = {id: Str, key: Str, path: Str, command: Str = "", tool_name: Str = "", shell: Str = "", selected: Int = 0}

## One option of a pending question.
export type QuestionOption = {label: Str, description: Str}

## The question panel's state: one question, its options in order, the selected option.
export type QuestionState = {id: Str, title: Str, options: List[QuestionOption], selected: Int, call_id: Str = ""}

## Session token totals and the provider input tokens this run has used as context.
## `known` is true once the session has provider usage to report (a turn started or ran).
export type Usage = {inputs: Int, outputs: Int, context: Int, known: Bool = false}

## The streaming turn's token progress: prompt estimate, settled outputs and the partial estimate.
export type Tokens = {inputs: Int, outputs_settled: Int, estimate: Int}

## The activity row: phase (working or generating), elapsed seconds and whether the marker is lit.
export type Activity = {phase: Str, seconds: Int, blink: Bool}

const NO_TOKENS = Tokens(inputs: 0, outputs_settled: 0, estimate: 0)

## Everything the renderer needs for one terminal frame; `welcome` is false
## when a resumed session's history replaces the welcome header.
export type Screen = {
  entries: List[Entry],
  usage: Usage,
  scroll: Int,
  busy: Bool,
  permission: Permission?,
  note: Str,
  pending: Int,
  welcome: Bool = true,
  activity: Activity? = null,
  tokens: Tokens = NO_TOKENS,
  interrupt_armed: Bool = false,
  question: QuestionState? = null,
  rejection: Str? = null,
  waiting: Str? = null,
  steer_pending: Bool = false,
  stream_open: Bool = false,
  turn_calls: List[ToolCall] = [],
}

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

## Restore a screen from committed transcript entries and session usage totals;
## a restored screen shows no welcome header unless asked.
export pure restore(entries: List[Entry], usage: Usage, welcome: Bool = false) -> Screen {
  Screen(entries:, usage:, scroll: 0, busy: false, permission: null, note: "", pending: 0, welcome:)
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
  {...screen, entries: kept}
}

# The text of the trailing streaming reply, "" when none is open.
pure streaming_text(entries: List[Entry]) -> Str {
  if entries.is_empty() { return "" }
  match entries[entries.len() - 1] {
    Streaming(text) => { return text }
    else => { return "" }
  }
}

# Replace the trailing streaming reply's text, pushing one when absent.
pure put_streaming(entries: List[Entry], text: Str) -> List[Entry] {
  if entries.is_empty() { return push(entries, Streaming(text)) }
  let last = entries[entries.len() - 1]
  match last {
    Streaming(_) => [@entries[0..entries.len() - 1], Streaming(text)]
    else => push(entries, Streaming(text))
  }
}

# Turn the trailing streaming reply into a settled reply, dropping an empty one.
pure settle_streaming(entries: List[Entry], text: Str) -> List[Entry] {
  if entries.is_empty() {
    return push(entries, Reply(text)) when !text.is_empty()
    return entries
  }
  match entries[entries.len() - 1] {
    Streaming(_) => {
      let final = if !text.is_empty() { text } else { streaming_text(entries) }
      if final.is_empty() { return entries[0..entries.len() - 1] }
      return [@entries[0..entries.len() - 1], Reply(final)]
    }
    else => {
      return push(entries, Reply(text)) when !text.is_empty()
      return entries
    }
  }
}

# Add a call to the trailing tool group, pushing a group when the last entry is not one.
pure add_call(entries: List[Entry], call: ToolCall) -> List[Entry] {
  if entries.is_empty() { return push(entries, ToolGroup([call])) }
  match entries[entries.len() - 1] {
    ToolGroup(calls) => { return [@entries[0..entries.len() - 1], ToolGroup([@calls, call])] }
    else => { return push(entries, ToolGroup([call])) }
  }
}

# Update a call in the trailing group with a new status and result text.
pure finish_call(entries: List[Entry], id: Str, status: Str, text: Str) -> List[Entry] {
  if entries.is_empty() { return entries }
  match entries[entries.len() - 1] {
    ToolGroup(calls) => {
      var updated: List[ToolCall] = []
      for item in calls {
        if item.id == id { updated += [{...item, status: status, text: text}] } else { updated += [item] }
      }
      return [@entries[0..entries.len() - 1], ToolGroup(updated)]
    }
    else => { return entries }
  }
}

pure call_of(calls: List[ToolCall], id: Str, status: Str, text: Str) -> List[ToolCall] {
  var updated: List[ToolCall] = []
  for item in calls {
    if item.id == id { updated += [{...item, status: status, text: text}] } else { updated += [item] }
  }
  updated
}

## Fold one event into the screen; scroll changes do not disturb other state.
export pure apply(screen: Screen, event: Event) -> Screen {
  match event {
    Submitted(text) => {
      let tokens = Tokens(inputs: prompt_tokens(text), outputs_settled: 0, estimate: 0)
      {...screen, entries: push(screen.entries, Prompt(text)), usage: {...screen.usage, known: true}, scroll: 0, busy: true, permission: null, note: "", pending: prompt_tokens(text), activity: Activity(phase: "working", seconds: 0, blink: true), tokens: tokens, interrupt_armed: false, question: null, rejection: null, waiting: null, steer_pending: false, stream_open: false, turn_calls: []}
    }
    Replied(text) => {
      {...screen, entries: push(screen.entries, Reply(text)), busy: true}
    }
    ToolStarted(name, summary) => {
      {...screen, entries: push(screen.entries, ToolStart(name, summary)), busy: true}
    }
    ToolFinished(name, status, text) => {
      {...screen, entries: push(screen.entries, ToolEnd(name, status, text)), busy: true}
    }
    Settled(stop, seconds, inputs, outputs, recap) => {
      if stop is Refused and screen.rejection != null {
        var entries = settle_streaming(screen.entries, "")
        entries = push(entries, Rejected(screen.rejection))
        entries = push(entries, RejectedHint)
        let usage = {...screen.usage, known: true}
        return {...screen, entries: entries, usage: usage, busy: false, permission: null, pending: 0, activity: null, interrupt_armed: false, question: null, rejection: null, waiting: null, steer_pending: false, stream_open: false, turn_calls: []}
      }
      if stop is Cancelled {
        let entries = push(settle_streaming(screen.entries, ""), CancelledNotice)
        let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs, context: screen.usage.context + inputs, known: true)
        return {...screen, entries: entries, usage: usage, busy: false, permission: null, pending: 0, activity: null, interrupt_armed: false, question: null, rejection: null, waiting: null, steer_pending: false, stream_open: false, turn_calls: []}
      }
      let entries = settle_streaming(screen.entries, "")
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs, context: screen.usage.context + inputs, known: true)
      let progress_out = screen.tokens.outputs_settled + screen.tokens.estimate
      let total_out = if progress_out > 0 { progress_out } else { outputs }
      var finished = push(entries, Summary(seconds, screen.tokens.inputs, total_out, recap))
      finished = push(finished, Notice(stop_label(stop))) unless stop is EndTurn
      {...screen, entries: finished, usage: usage, busy: false, permission: null, pending: 0, activity: null, tokens: Tokens(inputs: screen.tokens.inputs, outputs_settled: total_out, estimate: 0), interrupt_armed: false, question: null, rejection: null, waiting: null, steer_pending: false, stream_open: false, turn_calls: []}
    }
    UsageAdded(inputs, outputs) => {
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs, context: screen.usage.context, known: screen.usage.known)
      {...screen, usage: usage}
    }
    ContextCompacted(seconds) => {
      let usage = {...screen.usage, context: 0}
      {...screen, entries: push(screen.entries, SuccessLine(f"Context compacted ({seconds}s)")), usage: usage, busy: false, permission: null, activity: null, question: null, waiting: null}
    }
    Errored(text) => {
      let entries = settle_streaming(screen.entries, "")
      {...screen, entries: push(entries, Failure(text)), busy: false, permission: null, activity: null, interrupt_armed: false, question: null, rejection: null, waiting: null, steer_pending: false, stream_open: false}
    }
    ShowNotice(text) => {
      {...screen, entries: push(screen.entries, Notice(text))}
    }
    ShowInfo(text) => {
      {...screen, entries: push(screen.entries, InfoLine(text))}
    }
    ShowSystem(label, text) => {
      {...screen, entries: push(screen.entries, SystemLine(label, text))}
    }
    ShowCancel(text) => {
      {...screen, entries: push(screen.entries, CancelLine(text))}
    }
    ShowFailed(text) => {
      {...screen, entries: push(screen.entries, FailedLine(text))}
    }
    ShowSuccess(text) => {
      {...screen, entries: push(screen.entries, SuccessLine(text))}
    }
    ShowToolLine(text) => {
      {...screen, entries: push(screen.entries, ToolLine(text))}
    }
    ShowNote(text) => {
      {...screen, note: text}
    }
    PermissionAsked(id, key, path) => {
      {...screen, permission: Permission(id: id, key: key, path:)}
    }
    ApprovalAsked(permission) => {
      {...screen, permission: permission}
    }
    Resolved => {
      {...screen, permission: null}
    }
    Scrolled(delta) => {
      let next = screen.scroll + delta
      let limit = screen.entries.len()
      let clamped = if next < 0 { 0 } else if next > limit { limit } else { next }
      {...screen, scroll: clamped}
    }
    StreamStart => {
      let activity = if let current = screen.activity { Activity(phase: "working", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "working", seconds: 0, blink: true) }
      {...screen, activity: activity, tokens: Tokens(inputs: screen.tokens.inputs, outputs_settled: screen.tokens.outputs_settled, estimate: 0), waiting: null, steer_pending: false}
    }
    Delta(piece) => {
      if screen.steer_pending {
        return screen
      }
      let text = streaming_text(screen.entries) + piece
      let entries = put_streaming(screen.entries, text)
      let tokens = Tokens(inputs: screen.tokens.inputs, outputs_settled: screen.tokens.outputs_settled, estimate: prompt_tokens(text))
      let activity = if let current = screen.activity { Activity(phase: "generating", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "generating", seconds: 0, blink: true) }
      {...screen, entries: entries, activity: activity, tokens: tokens, steer_pending: false, stream_open: true}
    }
    StepDone(text, outputs) => {
      let entries = settle_streaming(screen.entries, text)
      let tokens = Tokens(inputs: screen.tokens.inputs, outputs_settled: screen.tokens.outputs_settled + outputs, estimate: 0)
      let activity = if let current = screen.activity { Activity(phase: "working", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "working", seconds: 0, blink: true) }
      {...screen, entries: entries, activity: activity, tokens: tokens, waiting: null, steer_pending: false, stream_open: false}
    }
    ToolBegan(id, name, arguments) => {
      let call = ToolCall(id:, name:, arguments:, status: "running", text: "")
      let entries = add_call(screen.entries, call)
      let activity = if let current = screen.activity { Activity(phase: "working", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "working", seconds: 0, blink: true) }
      {...screen, entries: entries, activity: activity, waiting: null, steer_pending: false, stream_open: false, turn_calls: [@screen.turn_calls, call]}
    }
    ToolEnded(id, status, text) => {
      let entries = finish_call(screen.entries, id, status, text)
      let activity = if let current = screen.activity { Activity(phase: "working", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "working", seconds: 0, blink: true) }
      {...screen, entries: entries, activity: activity, waiting: null, steer_pending: false, stream_open: false, turn_calls: call_of(screen.turn_calls, id, status, text)}
    }
    Steer(text) => {
      let entries = settle_streaming(screen.entries, "")
      let banked = screen.tokens.outputs_settled + screen.tokens.estimate
      let tokens = Tokens(inputs: screen.tokens.inputs, outputs_settled: banked, estimate: 0)
      let activity = if let current = screen.activity { Activity(phase: "working", seconds: current.seconds, blink: current.blink) } else { Activity(phase: "working", seconds: 0, blink: true) }
      {...screen, entries: push(entries, Prompt(text)), busy: true, activity: activity, tokens: tokens, waiting: null, steer_pending: true, stream_open: false}
    }
    Heartbeat(seconds, blink) => {
      let activity = if let current = screen.activity { Activity(phase: current.phase, seconds:, blink:) } else { null }
      {...screen, activity: activity}
    }
    InterruptArmed => {
      {...screen, interrupt_armed: true}
    }
    InterruptDisarmed => {
      {...screen, interrupt_armed: false}
    }
    ApprovalMoved(delta) => {
      guard let current = screen.permission else { return screen }
      let next = current.selected + delta
      let selected = if next < 0 { 0 } else if next > 2 { 2 } else { next }
      {...screen, permission: Permission(id: current.id, key: current.key, path: current.path, command: current.command, tool_name: current.tool_name, shell: current.shell, selected:)}
    }
    RejectedBody(body) => {
      {...screen, rejection: body, waiting: null}
    }
    RetryRow(text) => {
      {...screen, waiting: text}
    }
    QuestionAsked(question) => {
      {...screen, activity: null, question: question, waiting: null}
    }
    QuestionMoved(delta) => {
      guard let current = screen.question else { return screen }
      let next = current.selected + delta
      let limit = if current.options.len() > 0 { current.options.len() - 1 } else { 0 }
      let selected = if next < 0 { 0 } else if next > limit { limit } else { next }
      {...screen, question: QuestionState(id: current.id, title: current.title, options: current.options, selected: selected, call_id: current.call_id)}
    }
    QuestionAnswered(index) => {
      guard let current = screen.question else { return screen }
      let shown = if index >= 0 and index < current.options.len() { current.options[index].label } else { "" }
      let entries = push(screen.entries, Question(f"1) {current.title}", shown))
      {...screen, entries: entries, question: null, steer_pending: false}
    }
    QuestionDismissed => {
      {...screen, question: null, steer_pending: false}
    }
  }
}
