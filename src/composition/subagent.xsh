##! Native child turns: one `subagent` tool to spawn, resume and list child agent sessions.

use json

const MAX_TEXT = 24576
const ACTIONS = ["spawn", "resume", "list"]
const ALLOWED_KEYS = ["action", "prompt", "session"]

## Model-visible outcome of one subagent call.
export type Outcome = {success: Bool, text: Str}

## One parsed subagent call.
export type Call = {action: Str, prompt: Str, session: Str}

## OpenAI function schema for the subagent tool.
export proc schema() -> Map[Any] {
  {
    type: "function",
    function: {
      name: "subagent",
      description: "Run a child agent turn in its own retained session. spawn starts a new child with the profile's pinned child model and effort and returns the child session id and reply; resume continues an existing child session with new input; list shows the children this session started. A child has the profile's leaf tools, cannot start further children, and any ask rule is denied inside it.",
      parameters: {
        type: "object",
        properties: {
          action: {type: "string", description: "spawn a child, resume a child session, or list this session's children."},
          prompt: {type: "string", description: "The child's task or follow-up (spawn and resume)."},
          session: {type: "string", description: "The child session id to resume."},
        },
        required: ["action"],
        additionalProperties: false,
      },
    },
  }
}

proc failure(kind: Str, reason: Str, message: Str) -> Outcome {
  Outcome(false, json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: "subagent"}}) ?? "{}")
}

## Validate the model's arguments into one call.
export proc parse(arguments: Map[Any]) -> Result[Call, Outcome] {
  for {key, value} in arguments {
    let _ = value
    return Err(failure("tool_argument_error", "unexpected_argument", "subagent accepts only action, prompt and session")) unless key in ALLOWED_KEYS
  }
  return Err(failure("tool_argument_error", "missing_action", "subagent needs an action: spawn, resume or list")) unless "action" in arguments
  guard let action = (arguments.get("action") ?? null).require(Str) else { return Err(failure("tool_argument_error", "invalid_argument", "subagent action must be a string")) }
  return Err(failure("tool_argument_error", "invalid_argument", "subagent action must be spawn, resume or list")) unless action in ACTIONS
  var prompt = ""
  if "prompt" in arguments {
    guard let text = (arguments.get("prompt") ?? null).require(Str) else { return Err(failure("tool_argument_error", "invalid_argument", "subagent prompt must be a string")) }
    prompt = text.trim()
  }
  var session = ""
  if "session" in arguments {
    guard let text = (arguments.get("session") ?? null).require(Str) else { return Err(failure("tool_argument_error", "invalid_argument", "subagent session must be a string")) }
    session = text.trim()
  }
  return Err(failure("tool_argument_error", "missing_prompt", f"subagent {action} needs a prompt")) when action != "list" and prompt.is_empty()
  return Err(failure("tool_argument_error", "unexpected_argument", "subagent list takes no prompt or session")) when action == "list" and (!prompt.is_empty() or !session.is_empty())
  return Err(failure("tool_argument_error", "unexpected_argument", "subagent spawn takes no session; use resume for an existing child")) when action == "spawn" and !session.is_empty()
  return Err(failure("tool_argument_error", "missing_session", "subagent resume needs a child session id")) when action == "resume" and session.is_empty()
  return Err(failure("tool_argument_error", "invalid_argument", "subagent session must be a 32-hex child session id")) when !session.is_empty() and !rx"^[0-9a-f]{32}$".matches(session)
  Ok(Call(action:, prompt:, session:))
}

## Bound one child reply for the parent's tool result.
export pure clip(text: Str) -> Str {
  let marker = "\n[subagent reply truncated]"
  return text when bytes.from_text(text).len() <= MAX_TEXT
  let kept = bytes.from_text(text).slice(0, MAX_TEXT - bytes.from_text(marker).len())
  (kept.utf8() ?? "") + marker
}

## A completed child turn as the parent sees it.
export pure completed(session: Str, text: Str, steps: Int, inputs: Int, outputs: Int) -> Outcome {
  let body = json.encode({session: session, status: "completed", text: clip(text), steps: steps, usage: {input_tokens: inputs, output_tokens: outputs}}) ?? "{}"
  Outcome(true, body)
}

## A child call that could not run at all, in the same JSON shape as a reply.
export pure failed(message: Str) -> Outcome {
  Outcome(false, json.encode({session: "", status: "failed", error: message}) ?? "{}")
}

## A child turn that stopped before finishing, reported without throwing the parent turn.
export pure stopped(session: Str, status: Str, text: Str, steps: Int) -> Outcome {
  let body = json.encode({session: session, status: status, text: clip(text), steps: steps}) ?? "{}"
  Outcome(false, body)
}

## The parent's children as seen through their session sidecars.
export proc listed(home: Path, parent: Str) -> Outcome {
  let base = home / "sessions/v2"
  let rows: List[Any] = collect {
    if let Ok(entries) = fs.children(base, ordered: true) {
      for entry in entries {
        let sidecar = entry.path / "child.json"
        let text = sidecar.read_text() ?? { |_| "" }
        continue when text.is_empty()
        let decoded = json.decode(text) ?? { |_| continue }
        guard let fields = decoded.require(Map[Any]) else { continue }
        if ((fields.get("parent") ?? null).require(Str) ?? "") == parent {
          yield {session: entry.path.basename(), prompt: (fields.get("prompt") ?? null).require(Str) ?? "", created_at: fields.get("created_at") ?? null}
        }
      }
    }
  }
  Outcome(true, json.encode({children: rows}) ?? "{}")
}
