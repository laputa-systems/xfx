##! The ask_user_question tool: offers the model's multiple-choice questions to the interactive
##! surface through the turn's control directory and returns the chosen answers.

use json
use time

const MAX_QUESTIONS = 12

## The recorded tool outcome for one ask_user_question call.
export type Outcome = {arguments: Map[Any], success: Bool, text: Str}
const MAX_OPTIONS = 8

## OpenAI function schema for ask_user_question.
export proc schema() -> Map[Any] {
  let text = {type: "string"}
  let option: Map[Any] = {type: "object", properties: {label: text, description: text}, required: ["label"], additionalProperties: false}
  let question: Map[Any] = {type: "object", properties: {question: text, options: {type: "array", items: option}}, required: ["question", "options"], additionalProperties: false}
  {type: "function", function: {name: "ask_user_question", description: "Ask the user one or more multiple-choice questions and wait for the answers. Each question has a short title and two to six options; the user may also type an answer of their own. Use this when a decision belongs to the user, not for questions you can answer from the workspace.", parameters: {type: "object", properties: {questions: {type: "array", items: question}}, required: ["questions"], additionalProperties: false}}}
}

proc failure(arguments: Map[Any], kind: Str, reason: Str, message: Str) -> Outcome {
  let text = json.encode({error: {type: kind, reason: reason, message: message, denied: false, tool_name: "ask_user_question"}}) ?? "{}"
  Outcome(arguments:, success: false, text:)
}

## Perform one ask_user_question call: write each question to the control directory as
## `question.json`, wait for `answer.json` (or cancellation), and return the answers.
export proc perform(call_id: Str, name: Str, raw_arguments: Str, control: Path?, deadline: Int?) -> Result[Outcome, Error] {
  fail "unsupported tool request" unless name == "ask_user_question"
  fail "invalid tool call id" if call_id.is_empty()
  guard let decoded = json.decode(raw_arguments) else {
    return Ok(failure({}, "tool_argument_error", "invalid_json", "ask_user_question arguments must be valid JSON"))
  }
  guard let fields = decoded.require(Map[Any]) else {
    return Ok(failure({}, "tool_argument_error", "invalid_arguments", "ask_user_question arguments must be a JSON object"))
  }
  guard let raw_questions = (fields.get("questions") ?? null).require(List[Any]) else {
    return Ok(failure(fields, "tool_argument_error", "missing_questions", "ask_user_question requires a questions array"))
  }
  if raw_questions.is_empty() or raw_questions.len() > MAX_QUESTIONS {
    return Ok(failure(fields, "tool_argument_error", "invalid_questions", "ask_user_question needs one to twelve questions"))
  }
  guard let dir = control else {
    return Ok(failure(fields, "tool_question_unavailable", "no_interactive_surface", "ask_user_question needs an interactive session"))
  }
  var lines: List[Str] = []
  for index in range(raw_questions.len()) {
    guard let question = raw_questions[index].require(Map[Any]) else {
      return Ok(failure(fields, "tool_argument_error", "invalid_questions", "ask_user_question questions must be objects"))
    }
    let title = (question.get("question") ?? null).require(Str) ?? ""
    if title.trim().is_empty() {
      return Ok(failure(fields, "tool_argument_error", "invalid_questions", "ask_user_question question must be non-empty text"))
    }
    var options: List[Any] = []
    var labels: List[Str] = []
    if let Ok(items) = (question.get("options") ?? null).require(List[Any]) {
      for item in items {
        if let Ok(entry) = item.require(Map[Any]) {
          let label = (entry.get("label") ?? null).require(Str) ?? ""
          let description = (entry.get("description") ?? null).require(Str) ?? ""
          if !label.is_empty() and labels.len() < MAX_OPTIONS {
            labels += [label]
            options += [{label: label, description: description}]
          }
        }
      }
    }
    if labels.is_empty() { return Ok(failure(fields, "tool_argument_error", "invalid_questions", "ask_user_question question needs at least one option")) }
    if "Other" not in labels {
      labels += ["Other"]
      options += [{label: "Other", description: ""}]
    }
    let id = f"q-{time.monotonic() ?? 0}-{index}"
    let payload: Map[Any] = {id: id, call_id: call_id, title: title, options: options}
    (dir / "question.json").write_atomic(json.encode(payload)?) ?? { |cause| return Err(cause) }
    defer { let _ = (dir / "question.json").remove() }
    loop {
      let top = dir.parent()
      if ((top / "cancel").exists() ?? false) or ((dir / "signal").exists() ?? false) {
        let _ = (dir / "question.json").remove()
        return Ok(failure(fields, "cancelled", "question cancelled", "question was cancelled"))
      }
      if deadline != null and (time.monotonic() ?? 0) >= deadline {
        let _ = (dir / "question.json").remove()
        return Ok(failure(fields, "timeout", "question timed out", "question timed out"))
      }
      let answer_path = dir / "answer.json"
      if answer_path.exists() ?? false {
        let raw = answer_path.read_text() ?? ""
        let _ = answer_path.remove()
        guard let parsed = json.decode(raw) else { continue }
        guard let answer = parsed.require(Map[Any]) else { continue }
        let answer_id = (answer.get("id") ?? null).require(Str) ?? ""
        if answer_id != id { continue }
        let chosen = (answer.get("index") ?? null).require(Int) ?? -1
        let typed = (answer.get("text") ?? null).require(Str) ?? ""
        var text = typed
        if text.is_empty() and chosen >= 0 and chosen < labels.len() { text = labels[chosen] }
        let _ = (dir / "question.json").remove()
        lines += [f"{title}: {text}"]
        break
      }
      time.sleep(25ms)
    }
  }
  Ok(Outcome(arguments: fields, success: true, text: lines.join("\n")))
}
