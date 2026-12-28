##! Summarize committed session history through the configured provider and record compaction.

use config.identity
use permission.rules as permission
use provider.client
use provider.wire
use session.store
use time
use turn.step

const MAX_SUMMARY_BYTES = 32768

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

proc field_text(fields: Map[Any], key: Str) -> Str {
  let value = fields.get(key) ?? null
  if let Ok(text) = value.require(Str) { text } else { "" }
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

proc summary_prompt(history: List[Any], instructions: Str) -> Str {
  var text = "Summarize the conversation so far for continuing the work. Capture decisions, files, open tasks, facts, constraints and open questions. Respond with plain text only."
  let extra = instructions.trim()
  if !extra.is_empty() {
    text += "\nAdditional instructions: " + extra
  }
  text += "\n\nConversation transcript:\n" + transcript(history)
  text
}

proc ask_for(cfg: identity.AcpConfig, session: Str, workspace: Str) -> identity.Ask {
  let policy = cfg.permission
  let rules = permission.decode(policy.get("read") ?? "deny")
  identity.Ask(
    home: cfg.home, provider: cfg.provider, route: cfg.route, url: cfg.url, model: cfg.model, effort: cfg.effort,
    prompt: "", mode: .Interactive, resume: session, save: false, steps: 1,
    timeout: time.millis(cfg.deadline_ms), timeout_ms: cfg.deadline_ms,
    rules:, policy:, workspace:, mcp_limit: 0, system: "", tools: [], auth_path: cfg.auth_path, subagent: null,
  )
}

## Summarize the session's effective committed history and append one durable compaction record.
export proc summarize(cfg: identity.AcpConfig, session: Str, workspace: Str, instructions: Str, cancel: Path?, global_cancel: Path?) -> Result[Outcome, Error] {
  let s = store.Store(home: cfg.home, id: session, workspace:, provider: cfg.provider, model: cfg.model)
  let _writer = fs.lock(cfg.home / f"writer-{session}.lock", nonblocking: true, mode: 0o600)?
  let history = store.history(s)?
  fail "nothing to compact" when history.is_empty()
  let ask = ask_for(cfg, session, workspace)
  let prompt = summary_prompt(history, instructions)
  let messages: List[Any] = [{role: "user", content: prompt}]
  let outbound = client.request(ask, messages, session, [])?
  let gateway = cfg.route == .Gateway
  let responses = cfg.route == .Responses
  let reply = client.exchange_request(cfg.url, time.millis(cfg.deadline_ms), cfg.model, gateway, outbound, false, responses, cancel, null, global_cancel)?
  fail "compaction reply had tool calls" unless reply.calls.is_empty()
  fail "compaction reply incomplete" when reply.limited
  let summary = reply.text.trim()
  fail "compaction reply was empty" when summary.is_empty()
  fail "compaction summary too large" when summary.byte_len() > MAX_SUMMARY_BYTES
  let config = step.config_of(ask, session, workspace, [], "")?
  let row = step.compaction_usage(config, step.reply_record(reply))?
  let rows: List[Any] = [row]
  store.compact(s, store.CompactionRecord(summary:, summarized: history.len(), model: cfg.model, provider: cfg.provider, usage: rows))
  Ok(Outcome(summarized: history.len(), inputs: reply.inputs, outputs: reply.outputs, summary:))
}
