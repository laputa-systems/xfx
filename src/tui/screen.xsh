##! Pure screen state for the interactive terminal session.

use permission.mode as pmode
use tui.view

## Terminal state of the displayed turn.
export enum Stop { EndTurn, Cancelled, Refused, MaxTurnRequests, MaxTokens, StoppedOn }

## One input event folded into the screen.
export enum Event {
  Prompt(Str),
  Assistant(Str),
  ToolStart(Str, Str),
  ToolEnd(Str, Str, Str),
  Settled(Stop, Int, Int),
  Compacted(Int, Int, Int),
  Failed(Str),
  Notice(Str),
  Permission(Str, Str, Str),
  Resolved,
  Scrolled(Int),
}

## Usage accumulated for the displayed session.
export type Usage = {inputs: Int, outputs: Int}

## Everything the renderer needs for one terminal frame.
export type Screen = {transcript: List[Str], status: Str, usage: Usage, scroll: Int, busy: Bool, permission: Str?}

const MAX_TRANSCRIPT = 2000

## A fresh screen with a ready status and no transcript entries.
export pure empty() -> Screen {
  Screen(transcript: [], status: "ready", usage: Usage(inputs: 0, outputs: 0), scroll: 0, busy: false, permission: null)
}

pure push(lines: List[Str], extra: List[Str]) -> List[Str] {
  let combined = [@lines, @extra]
  return combined when combined.len() <= MAX_TRANSCRIPT
  combined[combined.len() - MAX_TRANSCRIPT..combined.len()]
}

pure text_lines(prefix: Str, text: Str) -> List[Str] {
  let parts = text.split("\n")
  [f"{prefix}{part}" for part in parts]
}

## Render one stop label for the status line.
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

pure state(transcript: List[Str], status: Str, usage: Usage, scroll: Int, busy: Bool, permission: Str?) -> Screen {
  Screen(transcript:, status:, usage:, scroll:, busy:, permission:)
}

## Restore a ready screen from committed transcript lines and usage totals.
export pure restore(transcript: List[Str], usage: Usage) -> Screen {
  state(push([], transcript), "ready", usage, 0, false, null)
}

## Fold one event into the screen; scroll changes do not disturb other state.
export pure apply(screen: Screen, event: Event) -> Screen {
  match event {
    Prompt(text) => {
      state(push(screen.transcript, text_lines("> ", text)), "thinking", screen.usage, 0, true, screen.permission)
    }
    Assistant(text) => {
      state(push(screen.transcript, text_lines("", text)), "thinking", screen.usage, screen.scroll, true, screen.permission)
    }
    ToolStart(name, summary) => {
      let entry = if summary.is_empty() { f"* {name}" } else { f"* {name} {summary}" }
      state(push(screen.transcript, [entry]), f"tool: {name}", screen.usage, screen.scroll, true, screen.permission)
    }
    ToolEnd(name, status, text) => {
      let first = text.split("\n")[0]
      let entry = f"  {name} {status}: {first}"
      state(push(screen.transcript, [entry]), "thinking", screen.usage, screen.scroll, true, screen.permission)
    }
    Settled(stop, inputs, outputs) => {
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs)
      state(screen.transcript, stop_label(stop), usage, screen.scroll, false, null)
    }
    Compacted(count, inputs, outputs) => {
      let usage = Usage(inputs: screen.usage.inputs + inputs, outputs: screen.usage.outputs + outputs)
      let message = if count == 1 {
        "~ compacted 1 message into a summary; conversation continues"
      } else {
        f"~ compacted {count} messages into a summary; conversation continues"
      }
      state(push(screen.transcript, [message]), "ready", usage, screen.scroll, false, null)
    }
    Failed(text) => {
      state(push(screen.transcript, text_lines("! ", text)), "error", screen.usage, screen.scroll, false, null)
    }
    Notice(text) => {
      state(push(screen.transcript, text_lines("~ ", text)), screen.status, screen.usage, screen.scroll, screen.busy, screen.permission)
    }
    Permission(id, key, path) => {
      let prompt = if path.is_empty() { f"allow {key}? [y/n]" } else { f"allow {key} {path}? [y/n]" }
      state(screen.transcript, prompt, screen.usage, screen.scroll, screen.busy, id)
    }
    Resolved => {
      state(screen.transcript, "thinking", screen.usage, screen.scroll, screen.busy, null)
    }
    Scrolled(delta) => {
      let next = screen.scroll + delta
      let clamped = if next < 0 { 0 } else if next > screen.transcript.len() { screen.transcript.len() } else { next }
      state(screen.transcript, screen.status, screen.usage, clamped, screen.busy, screen.permission)
    }
  }
}

## The one-line footer: the active permission mode leads, as FX's statusline does,
## followed by the turn status, token usage and scroll offset.
export pure footer(screen: Screen, mode: pmode.Mode) -> Str {
  let usage = f"in {screen.usage.inputs} out {screen.usage.outputs}"
  f"{pmode.mode_label(mode)} | {screen.status} | {usage} | scroll {screen.scroll}"
}

## Render one terminal frame of the screen for the given size and permission mode.
export pure render(screen: Screen, width: Int, height: Int, mode: pmode.Mode) -> view.View {
  view.render(screen.transcript, width, height, screen.scroll, footer(screen, mode))
}

## Render the transcript with the editable prompt line above the footer.
export pure render_input(screen: Screen, draft: Str, width: Int, height: Int, mode: pmode.Mode) -> view.View {
  view.render([@screen.transcript, f"> {draft}"], width, height, screen.scroll, footer(screen, mode))
}
