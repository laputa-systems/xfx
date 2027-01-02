##! The ask_user_question tool: offers the model's multiple-choice questions to the interactive
##! surface through the turn's control directory and returns the chosen answers.

use json
use time

const MAX_QUESTIONS = 20
const MIN_OPTIONS = 2
const MAX_OPTIONS = 6

## The tool result text when the person cancels the question panel (FX `cancel_sentinel`).
export const CANCEL_SENTINEL = "(user cancelled the question)"
## The tool result text where no person can answer (FX `no_answer_route_text`).
export const NO_ANSWER_TEXT = "ask_user_question is not available in this run: no person or parent can answer a question here. Do not call it again. Decide from your task, or end your turn and ask your question in plain text in your final reply."
## The tool result text when the wait runs past the turn deadline (FX `timed_out_text`).
export const TIMED_OUT_TEXT = "The user did not answer your question in time. Decide from your task, or end your turn and ask your question in plain text in your final reply."

## The recorded tool outcome for one ask_user_question call.
export type Outcome = {arguments: Map[Any], success: Bool, text: Str}

## One option the model asked for, as the panel shows and the answer returns it.
export type OptionPayload = {label: Str, description: Str}

## One question of a batch: its title and the model's options (the panel appends the freeform `Other`).
export type QuestionPayload = {title: Str, options: List[OptionPayload]}

## A parsed question batch.
export type Batch = {questions: List[QuestionPayload]}

type Parse = {ok: Bool, message: Str, batch: Batch}

## OpenAI function schema for ask_user_question (FX `src/builtins/tools.zig`).
export proc schema() -> Map[Any] {
  let text = {type: "string"}
  let option: Map[Any] = {type: "object", properties: {label: {type: "string", description: "1-5 words of plain text."}, description: {type: "string", description: "Markdown, on one or more lines."}}, required: ["label"], additionalProperties: false}
  let question: Map[Any] = {type: "object", properties: {question: {type: "string", description: "Markdown, on one or more lines."}, options: {type: "array", minItems: MIN_OPTIONS, maxItems: MAX_OPTIONS, items: option}}, required: ["question", "options"], additionalProperties: false}
  {type: "function", function: {name: "ask_user_question", description: f"Ask the user 1-{MAX_QUESTIONS} multiple-choice questions when a decision blocks you, such as a preference the workspace cannot answer. The user can also type an answer, so do not add an \"Other\" option. The user may see the text you write before this call only as a short summary, so put everything the user needs to decide, such as findings and tradeoffs, in the questions.", parameters: {type: "object", properties: {questions: {type: "array", minItems: 1, maxItems: MAX_QUESTIONS, items: question}}, required: ["questions"], additionalProperties: false}}}
}

pure unknown_at(fields: Map[Any], allowed: List[Str]) -> List[Str] {
  collect {
    for key in fields.keys() {
      if key not in allowed {
        let value = fields.get(key) ?? null
        if value != null { yield key }
      }
    }
  }
}

pure quoted_names(names: List[Str]) -> Str {
  var out = ""
  for index in range(names.len()) {
    if index > 0 { out += ", " }
    out += f"\"{names[index]}\""
  }
  return f"has no field {out}" when names.len() == 1
  f"has no fields {out}"
}

pure place_fields(question: Int, option: Int) -> Str {
  return f"question {question}, option {option}" when question > 0 and option > 0
  return f"question {question}" when question > 0
  ""
}

type UnknownPlace = {names: List[Str], question: Int, option: Int}

# The refusal naming every field outside the schema, in the batch, each question and each option
# (FX `unknownFieldsText`); null fields are not unknown.
pure unknown_refusal(fields: Map[Any]) -> Str {
  var places: List[UnknownPlace] = []
  let top = unknown_at(fields, ["questions"])
  if !top.is_empty() { places += [UnknownPlace(names: top, question: 0, option: 0)] }
  if let items = array_value(fields.get("questions") ?? null) {
    for index in range(items.len()) {
      if let Ok(item) = items[index].require(Map[Any]) {
        let unknown = unknown_at(item, ["question", "options"])
        if !unknown.is_empty() { places += [UnknownPlace(names: unknown, question: index + 1, option: 0)] }
        if let options = array_value(item.get("options") ?? null) {
          for option_index in range(options.len()) {
            if let Ok(entry) = options[option_index].require(Map[Any]) {
              let found = unknown_at(entry, ["label", "description"])
              if !found.is_empty() { places += [UnknownPlace(names: found, question: index + 1, option: option_index + 1)] }
            }
          }
        }
      }
    }
  }
  if places.is_empty() { return "" }
  var out = "ask_user_question"
  for index in range(places.len()) {
    if index >= 8 { break }
    let place = places[index]
    let at = place_fields(place.question, place.option)
    let fields_text = if at.is_empty() { "questions" } else if place.option > 0 { "label, description" } else { "question, options" }
    if index > 0 { out += ";" }
    if at.is_empty() {
      out += f" {quoted_names(place.names)}; its fields are {fields_text}"
    } else {
      out += f" {at} {quoted_names(place.names)}; its fields are {fields_text}"
    }
  }
  let unnamed = places.len() - 8
  if unnamed == 1 { out += "; and 1 more question or option has fields it does not take" }
  if unnamed > 1 { out += f"; and {unnamed} more questions or options have fields it does not take" }
  out
}

pure refuse(message: Str) -> Parse {
  Parse(ok: false, message:, batch: Batch(questions: []))
}

pure question_refusal(number: Int, option: Int, reason: Str) -> Parse {
  return refuse(f"(ask_user_question: question {number}, option {option}: {reason})") when option > 0
  refuse(f"(ask_user_question: question {number}: {reason})")
}

pure array_value(raw: Any) -> List[Any]? {
  if let Ok(items) = raw.require(List[Any]) { return items }
  if let Ok(text) = raw.require(Str) {
    if let Ok(decoded) = json.decode(text) {
      if let Ok(items) = decoded.require(List[Any]) { return items }
    }
  }
  null
}

pure parse_batch(raw: Str) -> Parse {
  guard let decoded = json.decode(raw) else {
    return refuse("(ask_user_question: invalid arguments; provide {questions})")
  }
  guard let fields = decoded.require(Map[Any]) else {
    return refuse("(ask_user_question: invalid arguments; provide {questions})")
  }
  let unknown = unknown_refusal(fields)
  if !unknown.is_empty() { return refuse(unknown) }
  if "questions" not in fields {
    return refuse("(ask_user_question: missing required array \"questions\")")
  }
  let questions_value = fields.get("questions") ?? null
  guard let items = array_value(questions_value) else {
    return refuse("(ask_user_question: \"questions\" must be an array)")
  }
  if items.is_empty() or items.len() > MAX_QUESTIONS {
    return refuse(f"(ask_user_question: provide 1 to {MAX_QUESTIONS} questions)")
  }
  var questions: List[QuestionPayload] = []
  for index in range(items.len()) {
    let number = index + 1
    guard let item = items[index].require(Map[Any]) else {
      return question_refusal(number, 0, "must be an object with a \"question\" and \"options\"")
    }
    if "question" not in item {
      return question_refusal(number, 0, "requires a \"question\" string")
    }
    let question_value = item.get("question") ?? null
    guard let raw_question = question_value.require(Str) else {
      return question_refusal(number, 0, "\"question\" must be a string")
    }
    let title = raw_question.trim()
    if title.is_empty() {
      return question_refusal(number, 0, "question text must not be empty")
    }
    if "options" not in item {
      return question_refusal(number, 0, "requires an \"options\" array")
    }
    let options_value = item.get("options") ?? null
    guard let raw_options = array_value(options_value) else {
      return question_refusal(number, 0, "\"options\" must be an array")
    }
    if raw_options.len() < MIN_OPTIONS or raw_options.len() > MAX_OPTIONS {
      return question_refusal(number, 0, f"provide {MIN_OPTIONS} to {MAX_OPTIONS} options")
    }
    var options: List[OptionPayload] = []
    var labels: List[Str] = []
    var saw_other = false
    for option_index in range(raw_options.len()) {
      let option_number = option_index + 1
      guard let entry = raw_options[option_index].require(Map[Any]) else {
        return question_refusal(number, option_number, "must be an object with a \"label\"")
      }
      if "label" not in entry {
        return question_refusal(number, option_number, "requires a \"label\" string")
      }
      let label_value = entry.get("label") ?? null
      guard let raw_label = label_value.require(Str) else {
        return question_refusal(number, option_number, "\"label\" must be a string")
      }
      var label = raw_label.trim()
      label = label.replace("\t", with: " ").replace("\n", with: " ").replace("\r", with: " ")
      if label.is_empty() {
        return question_refusal(number, option_number, "label must not be empty")
      }
      let lower = label.lower()
      if lower == "other" {
        if saw_other {
          return question_refusal(number, option_number, "label repeats an earlier option; labels must be unique within a question")
        }
        saw_other = true
        continue
      }
      for existing in labels {
        if existing.lower() == lower {
          return question_refusal(number, option_number, "label repeats an earlier option; labels must be unique within a question")
        }
      }
      var description = ""
      if let Ok(desc) = (entry.get("description") ?? null).require(Str) { description = desc.trim() }
      labels += [label]
      options += [OptionPayload(label:, description:)]
    }
    questions += [QuestionPayload(title:, options:)]
  }
  Parse(ok: true, message: "", batch: Batch(questions:))
}

pure refused(arguments: Map[Any], message: Str) -> Outcome {
  Outcome(arguments:, success: true, text: message)
}

## Perform one ask_user_question call: write the whole batch to the control directory as
## `question.json` (`{id, call_id, questions: [{title, options}]}`), wait for `answer.json`
## (`{id, answers: [Str]}`, one answer per question, in order), and return FX's JSON array
## `[{"question": ..., "answer": ...}]`.
export proc perform(call_id: Str, name: Str, raw_arguments: Str, control: Path?, deadline: Int?) -> Result[Outcome, Error] {
  fail "unsupported tool request" unless name == "ask_user_question"
  fail "invalid tool call id" if call_id.is_empty()
  let parsed = parse_batch(raw_arguments)
  var arguments: Map[Any] = {}
  if let Ok(decoded) = json.decode(raw_arguments) {
    if let Ok(found) = decoded.require(Map[Any]) { arguments = found }
  }
  if !parsed.ok { return Ok(refused(arguments, parsed.message)) }
  guard let dir = control else {
    return Ok(Outcome(arguments:, success: false, text: NO_ANSWER_TEXT))
  }
  let id = f"q-{time.monotonic() ?? 0}"
  var questions_payload: List[Any] = []
  for question in parsed.batch.questions {
    var options_payload: List[Any] = []
    for option in question.options {
      options_payload += [{label: option.label, description: option.description}]
    }
    questions_payload += [{title: question.title, options: options_payload}]
  }
  let payload: Map[Any] = {id: id, call_id: call_id, questions: questions_payload}
  (dir / "question.json").write_atomic(json.encode(payload)?) ?? { |cause| return Err(cause) }
  defer { let _ = (dir / "question.json").remove() }
  loop {
    let top = dir.parent()
    if ((top / "cancel").exists() ?? false) or ((dir / "signal").exists() ?? false) {
      let _ = (dir / "question.json").remove()
      return Ok(Outcome(arguments:, success: true, text: CANCEL_SENTINEL))
    }
    if deadline != null and (time.monotonic() ?? 0) >= deadline {
      let _ = (dir / "question.json").remove()
      return Ok(Outcome(arguments:, success: false, text: TIMED_OUT_TEXT))
    }
    let answer_path = dir / "answer.json"
    if answer_path.exists() ?? false {
      let raw = answer_path.read_text() ?? ""
      let _ = answer_path.remove()
      guard let decoded = json.decode(raw) else { continue }
      guard let answer = decoded.require(Map[Any]) else { continue }
      let answer_id = (answer.get("id") ?? null).require(Str) ?? ""
      if answer_id != id { continue }
      guard let raw_answers = (answer.get("answers") ?? null).require(List[Any]) else { continue }
      if raw_answers.len() != parsed.batch.questions.len() { continue }
      var texts: List[Str] = []
      var valid = true
      for item in raw_answers {
        if let Ok(text) = item.require(Str) { texts += [text] } else { valid = false }
      }
      if !valid { continue }
      let _ = (dir / "question.json").remove()
      var rows: List[Str] = []
      for index in range(parsed.batch.questions.len()) {
        let q = json.encode(parsed.batch.questions[index].title) ?? "\"\""
        let a = json.encode(texts[index]) ?? "\"\""
        rows += [f"{{\"question\":{q},\"answer\":{a}}}"]
      }
      return Ok(Outcome(arguments:, success: true, text: "[" + rows.join(",") + "]"))
    }
    time.sleep(25ms)
  }
}
