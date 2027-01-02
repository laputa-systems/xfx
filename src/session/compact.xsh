##! Summarize committed session history through the configured provider and record compaction.

use config.identity
use permission.rules as permission
use provider.client
use provider.wire
use session.store
use time
use turn.step

## Maximum summary size in bytes; larger summaries are refused.
export const MAX_SUMMARY_BYTES = 32768
## Maximum serialized transcript bytes sent to the summarizer in one request.
export const MAX_TRANSCRIPT_BYTES = 65536
const TRANSCRIPT_HEAD_BYTES = 16384
const TOKEN_BYTES = 4
const MAX_AUTO_ROUNDS = 3
const MIN_SUMMARY_BYTES = 256

enum Role { UserRole, AssistantRole, ToolRole, SystemRole, OtherRole }

proc role_of(text: Str) -> Role {
  match text {
    "user" => UserRole
    "assistant" => AssistantRole
    "tool" => ToolRole
    "system" => SystemRole
    else => OtherRole
  }
}

proc role_label(role: Role) -> Str {
  match role {
    UserRole => "USER"
    AssistantRole => "ASSISTANT"
    ToolRole => "TOOL"
    SystemRole => "SYSTEM"
    OtherRole => "MESSAGE"
  }
}

## Outcome of one compaction: replaced message count, summarizing token usage and summary text.
export type Outcome = {summarized: Int, inputs: Int, outputs: Int, summary: Str}

## Result of automatic pre-turn compaction: effective history, accumulated usage, rounds
## and the session cursor advanced by any compaction records appended.
export type Auto = {history: List[Any], inputs: Int, outputs: Int, rounds: List[Outcome], cursor: store.Cursor? = null}

type Draft = {summary: Str, inputs: Int, outputs: Int, rows: List[Any]}

proc field_text(fields: Map[Any], key: Str) -> Str {
  let value = fields.get(key) ?? null
  if let Ok(text) = value.require(Str) { text } else { "" }
}

# Bytes the serialized transcript occupies: the blocks transcript() joins with "\n\n",
# counted without building the joined string.
proc transcript_bytes(messages: List[Any]) -> Int {
  var total = 0
  var count = 0
  for value in messages {
    if let Ok(fields) = value.require(Map[Any]) {
      let label = role_label(role_of(field_text(fields, "role")))
      let content = field_text(fields, "content")
      if !content.is_empty() {
        total += f"{label}: {content}".byte_len() + 2
        count += 1
      }
      let calls = fields.get("tool_calls") ?? null
      if let Ok(items) = calls.require(List[Any]) {
        for item in items {
          if let Ok(call) = item.require(Map[Any]) {
            let function_value = call.get("function") ?? null
            if let Ok(function) = function_value.require(Map[Any]) {
              let name = field_text(function, "name")
              let arguments = field_text(function, "arguments")
              total += f"ASSISTANT TOOL CALL: {name} {arguments}".byte_len() + 2
              count += 1
            }
          }
        }
      }
    }
  }
  if count == 0 { return 0 }
  total - 2
}

proc transcript(messages: List[Any]) -> Str {
  let blocks = collect {
    for value in messages {
      if let Ok(fields) = value.require(Map[Any]) {
        let label = role_label(role_of(field_text(fields, "role")))
        let content = field_text(fields, "content")
        yield f"{label}: {content}" unless content.is_empty()
        let calls = fields.get("tool_calls") ?? null
        if let Ok(items) = calls.require(List[Any]) {
          for item in items {
            if let Ok(call) = item.require(Map[Any]) {
              let function_value = call.get("function") ?? null
              if let Ok(function) = function_value.require(Map[Any]) {
                let name = field_text(function, "name")
                let arguments = field_text(function, "arguments")
                yield f"ASSISTANT TOOL CALL: {name} {arguments}"
              }
            }
          }
        }
      }
    }
  }
  blocks.join("\n\n")
}

pure head_prefix(text: Str, budget: Int) -> Str {
  var low = 0
  var high = text.count_chars()
  while low < high {
    let mid = (low + high + 1) / 2
    if text[0..mid].byte_len() <= budget {
      low = mid
    } else {
      high = mid - 1
    }
  }
  text[0..low]
}

pure tail_suffix(text: Str, budget: Int) -> Str {
  let total = text.count_chars()
  var low = 0
  var high = total
  while low < high {
    let mid = (low + high) / 2
    if text[mid..total].byte_len() <= budget {
      high = mid
    } else {
      low = mid + 1
    }
  }
  text[low..total]
}

proc bounded_transcript(history: List[Any]) -> Str {
  let full = transcript(history)
  return full when full.byte_len() <= MAX_TRANSCRIPT_BYTES
  let head = head_prefix(full, TRANSCRIPT_HEAD_BYTES)
  let tail = tail_suffix(full, MAX_TRANSCRIPT_BYTES - TRANSCRIPT_HEAD_BYTES - 160)
  let omitted = full.byte_len() - head.byte_len() - tail.byte_len()
  f"{head}\n\n[... {omitted} transcript bytes omitted ...]\n\n{tail}"
}

proc summary_prompt(history: List[Any], instructions: Str, limit_hint: Int?) -> Str {
  var text = "Summarize the conversation so far for continuing the work. Capture decisions, files, open tasks, facts, constraints and open questions. Respond with plain text only."
  let extra = instructions.trim()
  if !extra.is_empty() {
    text += "\nAdditional instructions: " + extra
  }
  if let limit = limit_hint {
    text += f"\nKeep the summary under {limit} bytes."
  }
  text += "\n\nConversation transcript:\n" + bounded_transcript(history)
  text
}

proc ask_for(cfg: identity.AcpConfig, session: Str, workspace: Str) -> identity.Ask {
  let policy = cfg.permission
  let rules = permission.decode(policy.get("read") ?? "deny")
  identity.Ask(
    home: cfg.home, provider: cfg.provider, route: cfg.route, url: cfg.url, model: cfg.model, effort: cfg.effort,
    prompt: "", mode: .Interactive, resume: session, save: false, steps: 1,
    timeout: time.millis(cfg.deadline_ms), timeout_ms: cfg.deadline_ms,
    rules:, policy:, permission_mode: cfg.permission_mode, workspace:, mcp_limit: 0, system: "", tools: [], auth_path: cfg.auth_path,
    subagent: null, compaction: cfg.compaction,
  )
}

proc auto_ask(cmd: identity.Ask, session: Str, workspace: Str) -> identity.Ask {
  identity.Ask(
    home: cmd.home, provider: cmd.provider, route: cmd.route, url: cmd.url, model: cmd.model, effort: cmd.effort,
    prompt: "", mode: .Interactive, resume: session, save: false, steps: 1,
    timeout: cmd.timeout, timeout_ms: cmd.timeout_ms, rules: cmd.rules, policy: cmd.policy, permission_mode: cmd.permission_mode,
    workspace:, mcp_limit: 0, system: "", tools: [], auth_path: cmd.auth_path, subagent: null, compaction: cmd.compaction,
  )
}

proc request_summary(ask: identity.Ask, history: List[Any], session: Str, workspace: Str, instructions: Str, limit_hint: Int?, cancel: Path?, global_cancel: Path?, deadline: Int?) -> Result[Draft, Error] {
  let prompt = summary_prompt(history, instructions, limit_hint)
  let messages: List[Any] = [{role: "user", content: prompt}]
  let outbound = client.request(ask, messages, session, [])?
  let gateway = ask.route == .Gateway
  let responses = ask.route == .Responses
  let reply = client.exchange_request(ask.url, ask.timeout, ask.model, gateway, outbound, false, responses, cancel, deadline, global_cancel)?
  fail "compaction reply had tool calls" unless reply.calls.is_empty()
  fail "compaction reply incomplete" when reply.limited
  let summary = reply.text.trim()
  fail "compaction reply was empty" when summary.is_empty()
  fail "compaction summary too large" when summary.byte_len() > MAX_SUMMARY_BYTES
  let config = step.config_of(ask, session, workspace, [], "")?
  let row = step.compaction_usage(config, step.reply_record(reply))?
  Ok(Draft(summary:, inputs: reply.inputs, outputs: reply.outputs, rows: [row]))
}

proc commit_summary(s: store.Store, history: List[Any], draft: Draft, ask: identity.Ask) -> Result[Outcome, Error] {
  store.compact(s, store.CompactionRecord(summary: draft.summary, summarized: history.len(), model: ask.model, provider: ask.provider, usage: draft.rows))
  Ok(Outcome(summarized: history.len(), inputs: draft.inputs, outputs: draft.outputs, summary: draft.summary))
}

## Summarize the session's effective committed history and append one durable compaction record.
export proc summarize(cfg: identity.AcpConfig, session: Str, workspace: Str, instructions: Str, cancel: Path?, global_cancel: Path?) -> Result[Outcome, Error] {
  let s = store.Store(home: cfg.home, id: session, workspace:, provider: cfg.provider, model: cfg.model)
  let _writer = fs.lock(cfg.home / f"writer-{session}.lock", nonblocking: true, mode: 0o600)?
  let history = store.history(s)?
  fail "nothing to compact" when history.is_empty()
  let ask = ask_for(cfg, session, workspace)
  let draft = request_summary(ask, history, session, workspace, instructions, null, cancel, global_cancel, null)?
  commit_summary(s, history, draft, ask)
}

## Estimated prompt tokens: serialized effective history, system context and new prompt bytes divided by four.
export proc estimate_tokens(history: List[Any], system: Str, prompt: Str) -> Int {
  let total = transcript_bytes(history) + system.byte_len() + prompt.byte_len()
  (total + TOKEN_BYTES - 1) / TOKEN_BYTES
}

proc tokens_over(history: List[Any], system: Str, prompt: Str, compaction: identity.Compaction) -> Bool {
  guard let threshold = compaction.threshold_tokens else { return false }
  estimate_tokens(history, system, prompt) >= threshold
}

proc tighter_summary_bound(system: Str, prompt: Str, compaction: identity.Compaction, previous: Int) -> Int? {
  guard let threshold = compaction.threshold_tokens else { return null }
  let available = threshold * TOKEN_BYTES - system.byte_len() - prompt.byte_len() - store.SUMMARY_PREFIX.byte_len() - 64
  let capped = if available < MAX_SUMMARY_BYTES { available } else { MAX_SUMMARY_BYTES }
  return capped when capped >= MIN_SUMMARY_BYTES and capped < previous
  null
}

## Compact the effective history before a provider submission while thresholds are exceeded.
## The caller holds the session writer lock and a settled session. Each round summarizes the
## full effective history with a bounded transcript and summary; a summary over MAX_SUMMARY_BYTES
## fails, and a later round whose reply misses its tighter bound leaves the previous record in place.
export proc auto_before_turn(cmd: identity.Ask, session: Str, workspace: Str, history: List[Any], system: Str, prompt: Str, cancel: Path?, global_cancel: Path?, deadline: Int?, cursor: store.Cursor? = null) -> Result[Auto, Error] {
  let s = store.Store(home: cmd.home, id: session, workspace:, provider: cmd.provider, model: cmd.model)
  var live = store.cursor_for(s, cursor)?
  let ask = auto_ask(cmd, session, workspace)
  var current = history
  var inputs = 0
  var outputs = 0
  var rounds: List[Outcome] = []
  var previous_bound = MAX_SUMMARY_BYTES
  loop {
    let messages: List[Any] = [@current, {role: "user", content: prompt}]
    let projection = store.cursor_project_submit(live, messages)?
    let limit = cmd.compaction.threshold_bytes ?? store.MAX_LOG
    let over_journal = projection > store.MAX_LOG or projection > limit
    let over_tokens = tokens_over(current, system, prompt, cmd.compaction)
    break when !over_journal and !over_tokens
    break when current.is_empty()
    break when rounds.len() >= MAX_AUTO_ROUNDS
    var bound = MAX_SUMMARY_BYTES
    if !rounds.is_empty() {
      guard let tighter = tighter_summary_bound(system, prompt, cmd.compaction, previous_bound) else { break }
      bound = tighter
    }
    let hint: Int? = if bound < MAX_SUMMARY_BYTES { bound } else { null }
    let draft = request_summary(ask, current, session, workspace, "", hint, cancel, global_cancel, deadline)?
    break when draft.summary.byte_len() > bound
    live = store.cursor_compact(live, store.CompactionRecord(summary: draft.summary, summarized: current.len(), model: ask.model, provider: ask.provider, usage: draft.rows))?
    let recorded = Outcome(summarized: current.len(), inputs: draft.inputs, outputs: draft.outputs, summary: draft.summary)
    current = store.cursor_history(live)
    inputs += recorded.inputs
    outputs += recorded.outputs
    rounds += [recorded]
    previous_bound = bound
  }
  let final_messages: List[Any] = [@current, {role: "user", content: prompt}]
  let projected = store.cursor_project_turn(live, final_messages)?
  fail "session log exceeds limit" when projected > store.MAX_LOG
  Ok(Auto(history: current, inputs:, outputs:, rounds:, cursor: live))
}
