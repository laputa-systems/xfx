##! Native child turns: one `subagent` tool to spawn, resume, start, wait, steer, answer, cancel and list child agent sessions.

use json
use session.admission

const MAX_TEXT = 24576
const ACTIONS = ["spawn", "resume", "list", "start", "status", "wait", "steer", "answer", "cancel"]
const ALLOWED_KEYS = ["action", "prompt", "session", "text", "question", "timeout_seconds", "admission"]
const MAX_TIMEOUT_SECONDS = 600

## Model-visible outcome of one subagent call.
export type Outcome = {success: Bool, text: Str}

## One parsed subagent call.
export type Call = {action: Str, prompt: Str, session: Str, text: Str, question: Str, timeout_seconds: Int? = null, admission: admission.Input? = null}

## OpenAI function schema for the subagent tool.
export proc schema() -> Map[Any] {
  {
    type: "function",
    function: {
      name: "subagent",
      description: "Delegate work to child agent turns in retained child sessions. spawn runs a new child synchronously and returns its reply; resume continues a child synchronously. start launches a child in the background, optionally with a worktree admission scope, and returns its session immediately; status shows one child or all children in this workspace; wait blocks until a child finishes or asks a question; steer queues a note for a running child; answer replies to a child's pending question; cancel stops a running child; list shows children with their state. A child has the profile's leaf tools, cannot start further children, and any ask rule is denied inside it.",
      parameters: {
        type: "object",
        properties: {
          action: {type: "string", description: "spawn, resume, list, start, status, wait, steer, answer or cancel."},
          prompt: {type: "string", description: "The child's task or follow-up (spawn, resume and start)."},
          session: {type: "string", description: "A child session id (resume, start to resume in the background, status, wait, steer, answer and cancel)."},
          text: {type: "string", description: "Steering note text (steer) or question answer text (answer)."},
          question: {type: "string", description: "The pending question id from status (answer)."},
          timeout_seconds: {type: "integer", description: "Most seconds wait blocks, from 0 to 600."},
          admission: {
            type: "object",
            description: "Worktree admission for a new background child (start only): a clean linked Git worktree is created for the child, which runs there under a writable-path scope and attempt limit. Adopted worktrees refuse a second holder.",
            properties: {
              writable_paths: {type: "array", items: {type: "string"}, description: "Required. Relative file paths or directory prefixes ending / the child may write, at most 20; [] for a read-only child."},
              base_revision: {type: "string", description: "40-hex commit id the worktree starts at; default the parent checkout's HEAD."},
              branch: {type: "string", description: "Branch created from the base revision; default child/<first 12 hex of the child id>."},
              worktree: {type: "string", description: "Absolute linked worktree path; default <repo>/.work/wt/child-<first 12 hex of the child id>."},
              attempt_limit: {type: "integer", description: "1 or 2 attempts including the first; default 1."},
              acceptance_proof: {type: "string", description: "What proves the task done, recorded in the admission and shown to the child."},
              stop_on: {type: "string", description: "Condition that stops the child, recorded in the admission and shown to the child."},
            },
            required: ["writable_paths"],
            additionalProperties: false,
          },
        },
        required: ["action"],
        additionalProperties: false,
      },
    },
  }
}

## OpenAI function schema for the child-only question tool.
export proc question_schema() -> Map[Any] {
  {
    type: "function",
    function: {
      name: "question",
      description: "Ask the parent a question when a decision or missing information blocks the task, and wait for the parent's answer. The call blocks until the parent answers or the child is cancelled.",
      parameters: {
        type: "object",
        properties: {text: {type: "string", description: "The question for the parent."}},
        required: ["text"],
        additionalProperties: false,
      },
    },
  }
}

proc failure(kind: Str, reason: Str, message: Str) -> Outcome {
  Outcome(false, json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: "subagent"}}) ?? "{}")
}

proc arg_error(reason: Str, message: Str) -> Result[Call, Outcome] {
  Err(failure("tool_argument_error", reason, message))
}

## Validate the model's arguments into one call.
export proc parse(arguments: Map[Any]) -> Result[Call, Outcome] {
  for {key, value} in arguments {
    let _ = value
    return arg_error("unexpected_argument", "subagent accepts only action, prompt, session, text, question, timeout_seconds and admission") unless key in ALLOWED_KEYS
  }
  return arg_error("missing_action", "subagent needs an action: spawn, resume, list, start, status, wait, steer, answer or cancel") unless "action" in arguments
  guard let action = (arguments.get("action") ?? null).require(Str) else { return arg_error("invalid_argument", "subagent action must be a string") }
  return arg_error("invalid_argument", "subagent action must be spawn, resume, list, start, status, wait, steer, answer or cancel") unless action in ACTIONS
  var prompt = ""
  if "prompt" in arguments {
    guard let text = (arguments.get("prompt") ?? null).require(Str) else { return arg_error("invalid_argument", "subagent prompt must be a string") }
    prompt = text.trim()
  }
  var session = ""
  if "session" in arguments {
    guard let text = (arguments.get("session") ?? null).require(Str) else { return arg_error("invalid_argument", "subagent session must be a string") }
    session = text.trim()
  }
  var note = ""
  if "text" in arguments {
    guard let text = (arguments.get("text") ?? null).require(Str) else { return arg_error("invalid_argument", "subagent text must be a string") }
    note = text.trim()
  }
  var question = ""
  if "question" in arguments {
    guard let text = (arguments.get("question") ?? null).require(Str) else { return arg_error("invalid_argument", "subagent question must be a string") }
    question = text.trim()
  }
  var timeout_seconds = null
  if "timeout_seconds" in arguments {
    guard let value = (arguments.get("timeout_seconds") ?? null).require(Int) else { return arg_error("invalid_argument", "subagent timeout_seconds must be an integer") }
    return arg_error("invalid_argument", "subagent timeout_seconds must be between 0 and 600") unless value >= 0 and value <= MAX_TIMEOUT_SECONDS
    timeout_seconds = value
  }
  if action == "list" or action == "status" {
    return arg_error("unexpected_argument", f"subagent {action} takes no prompt, text, question or timeout_seconds") when !prompt.is_empty() or !note.is_empty() or !question.is_empty() or timeout_seconds != null
  } else if action == "wait" {
    return arg_error("unexpected_argument", "subagent wait takes no prompt, text or question") when !prompt.is_empty() or !note.is_empty() or !question.is_empty()
  } else if action == "cancel" {
    return arg_error("unexpected_argument", "subagent cancel takes only session") when !prompt.is_empty() or !note.is_empty() or !question.is_empty() or timeout_seconds != null
  } else if action == "steer" {
    return arg_error("unexpected_argument", "subagent steer takes only session and text") when !prompt.is_empty() or !question.is_empty() or timeout_seconds != null
  } else if action == "answer" {
    return arg_error("unexpected_argument", "subagent answer takes only session, question and text") when !prompt.is_empty() or timeout_seconds != null
  } else {
    return arg_error("unexpected_argument", "subagent takes text, question and timeout_seconds only with steer, answer and wait") when timeout_seconds != null or !note.is_empty() or !question.is_empty()
  }
  if action in ["spawn", "resume", "start"] {
    return arg_error("missing_prompt", f"subagent {action} needs a prompt") if prompt.is_empty()
  }
  if action in ["resume", "wait", "steer", "answer", "cancel"] {
    return arg_error("missing_session", f"subagent {action} needs a child session id") if session.is_empty()
  }
  if action == "steer" {
    return arg_error("missing_text", "subagent steer needs note text") if note.is_empty()
  }
  if action == "answer" {
    return arg_error("missing_question", "subagent answer needs a question id from status") if question.is_empty()
    return arg_error("missing_text", "subagent answer needs answer text") if note.is_empty()
  }
  return arg_error("unexpected_argument", "subagent spawn takes no session; use resume or start with a session for an existing child") when action == "spawn" and !session.is_empty()
  return arg_error("invalid_argument", "subagent session must be a 32-hex child session id") when !session.is_empty() and !rx"^[0-9a-f]{32}$".matches(session)
  return arg_error("invalid_argument", "subagent question must be a hex question id") when !question.is_empty() and !rx"^[0-9a-f]{1,64}$".matches(question)
  var admitted: admission.Input? = null
  if "admission" in arguments {
    return arg_error("invalid_admission", f"subagent {action} cannot change admission scope; admission is accepted only by start for a new child") when action == "resume" or (action == "start" and !session.is_empty())
    return arg_error("unexpected_argument", "subagent admission is accepted only by start for a new child") unless action == "start"
    let parsed = admission.parse_input(arguments.get("admission") ?? null) ?? { return arg_error("invalid_admission", .message) }
    admitted = parsed
  }
  Ok(Call(action:, prompt:, session:, text: note, question:, timeout_seconds:, admission: admitted))
}

## Bound one child reply for the parent's tool result.
export pure clip(text: Str) -> Str {
  let marker = "\n[subagent reply truncated]"
  return text when bytes.from_text(text).len() <= MAX_TEXT
  let kept = bytes.from_text(text).slice(0, MAX_TEXT - bytes.from_text(marker).len())
  (kept.utf8() ?? "") + marker
}

## Wrap one successful result object as a tool outcome.
export pure ok(body: Map[Any]) -> Outcome {
  Outcome(true, json.encode(body) ?? "{}")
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
