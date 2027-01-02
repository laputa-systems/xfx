##! Bounded decoder for Chat Completions SSE and Gateway native v4 streams.

## A function invocation decoded from a tool call.
export type Invocation = {name: Str, arguments: Str}

## A decoded tool call in wire order.
export type Tool = {id: Str, function: Invocation}

## Why a watched response stopped before its end.
export enum Stop { Cancelled, TimedOut, Steered }
## A stream interrupted by the caller's cancellation probe or deadline.
export error StreamError = Interrupted(why: Stop)

const MAX_BYTES = 1048576
const MAX_EVENTS = 4096
const MAX_TOOL_CALLS = 128
const MAX_NAME_BYTES = 256
const MAX_ARGUMENT_BYTES = 1048576
const RESPONSES_BENIGN_EVENTS = ["response.output_item.added", "response.content_part.added", "response.content_part.done", "response.output_text.done", "response.function_call_arguments.delta", "response.function_call_arguments.done", "response.reasoning_summary_part.added", "response.reasoning_summary_part.done", "response.reasoning_summary_text.delta", "response.reasoning_summary_text.done", "response.reasoning_text.delta", "response.reasoning_text.done", "response.queued"]

proc clean_code(raw: Str?) -> Str {
  if let code = raw {
    return code when rx"^[A-Za-z0-9_.-]{1,64}$".matches(code)
  }
  "unknown_error"
}


## One completed model reply with optional accounting and provider identity.
export type Reply = {text: Str, calls: List[Tool], inputs: Int, outputs: Int, accounted: Bool, limited: Bool, request_id: Str? = null, reasoning: Int? = null, cache_read: Int? = null, cache_write: Int? = null, model_observed: Str? = null, effort_observed: Str? = null}

type UsageCounts = {inputs: Int, outputs: Int, reasoning: Int? = null, cache_read: Int? = null, cache_write: Int? = null}
type UsageTotals = {inputs: Int, outputs: Int, reasoning: Int?, cache_read: Int?, cache_write: Int?}


proc as_object(value: Any) -> Result[Map[Any], Error] {
  if let Ok(object) = value.require(Map[Any]) { return Ok(object) }
  fail "expected JSON object"
}

proc as_list(value: Any) -> Result[List[Any], Error] {
  if let Ok(items) = value.require(List[Any]) { return Ok(items) }
  fail "expected JSON array"
}

proc as_str(value: Any) -> Result[Str, Error] {
  if let Ok(text) = value.require(Str) { return Ok(text) }
  fail "expected JSON string"
}

proc as_int(value: Any) -> Result[Int, Error] {
  if let Ok(number) = value.require(Int) { return Ok(number) }
  fail "expected JSON integer"
}

proc as_nonnegative(value: Any) -> Result[Int, Error] {
  let number = as_int(value)?
  fail "expected nonnegative integer" if number < 0
  Ok(number)
}

proc field(object: Map[Any], key: Str) -> Result[Any, Error] {
  if let Ok(value) = object.get(key) { return Ok(value) }
  fail "missing JSON field"
}

proc bounded_summary(text: Str) -> Str {
  let flat = text.replace("\n", with: " ").replace("\r", with: " ").replace("\t", with: " ").trim()
  let raw = bytes.from_text(flat)
  if raw.len() <= 300 { return flat }
  (raw.slice(0, 300).utf8() ?? "") + "..."
}

proc error_summary(value: Any) -> Str {
  if let Ok(text) = as_str(value) { return text }
  var out = ""
  if let Ok(fields) = as_object(value) {
    for key in ["type", "code", "message"] {
      if let Ok(inner) = fields.get(key) {
        if let Ok(text) = as_str(inner) {
          if !text.is_empty() {
            if out.is_empty() { out = text } else { out = f"{out}: {text}" }
          }
        }
      }
    }
  }
  out
}

proc check_error(object: Map[Any]) -> Result[Bool, Error] {
  if let Ok(value) = object.get("error") {
    if value != null {
      let summary = bounded_summary(error_summary(value))
      return Err(error.failure(if summary.is_empty() { "provider error" } else { f"provider error: {summary}" }))
    }
  }
  Ok(true)
}

proc check_model(object: Map[Any], model: Str) -> Result[Str?, Error] {
  if let Ok(value) = object.get("model") {
    guard value == null else {
      let found = as_str(value)?
      fail "provider model mismatch" unless found == model
      return Ok(found)
    }
  }
  Ok(null)
}

proc optional_count(object: Map[Any], key: Str) -> Result[Int?, Error] {
  if let Ok(value) = object.get(key) {
    return Ok(as_nonnegative(value)?) when value != null
  }
  Ok(null)
}

proc optional_section(object: Map[Any], key: Str) -> Result[Map[Any], Error] {
  if let Ok(value) = object.get(key) {
    return Ok(as_object(value)?) when value != null
  }
  Ok({})
}

proc parse_chat_usage(value: Any) -> Result[UsageCounts, Error] {
  let usage = as_object(value)?
  let inputs = as_nonnegative(field(usage, "prompt_tokens")?)?
  let outputs = as_nonnegative(field(usage, "completion_tokens")?)?
  var reasoning: Int? = null
  let completion = optional_section(usage, "completion_tokens_details")?
  if !completion.is_empty() { reasoning = optional_count(completion, "reasoning_tokens")? }
  var cache_read: Int? = null
  var cache_write: Int? = null
  let prompt = optional_section(usage, "prompt_tokens_details")?
  if !prompt.is_empty() {
    cache_read = optional_count(prompt, "cached_tokens")?
    cache_write = optional_count(prompt, "cache_write_tokens")?
  }
  if cache_read == null { cache_read = optional_count(usage, "prompt_cache_hit_tokens")? }
  Ok(UsageCounts(inputs:, outputs:, reasoning:, cache_read:, cache_write:))
}

proc parse_gateway_usage(value: Any) -> Result[UsageCounts, Error] {
  let usage = as_object(value)?
  let input_section = as_object(field(usage, "inputTokens")?)?
  let output_section = as_object(field(usage, "outputTokens")?)?
  let inputs = as_nonnegative(field(input_section, "total")?)?
  let outputs = as_nonnegative(field(output_section, "total")?)?
  Ok(UsageCounts(inputs:, outputs:))
}

proc merge_optional(current: Int?, next: Int?) -> Result[Int?, Error] {
  if current != null and next != null {
    fail "conflicting usage" unless current == next
    return Ok(current)
  }
  return Ok(current) when current != null
  Ok(next)
}

proc merge_usage(accounted: Bool, current: UsageTotals, next: UsageCounts) -> Result[UsageTotals, Error] {
  if accounted {
    fail "conflicting usage" unless current.inputs == next.inputs and current.outputs == next.outputs
    let reasoning = merge_optional(current.reasoning, next.reasoning)?
    let cache_read = merge_optional(current.cache_read, next.cache_read)?
    let cache_write = merge_optional(current.cache_write, next.cache_write)?
    return Ok(UsageTotals(inputs: current.inputs, outputs: current.outputs, reasoning:, cache_read:, cache_write:))
  }
  Ok(UsageTotals(...next))
}

proc record_request_id(current: Str?, value: Any) -> Result[Str?, Error] {
  return Ok(current) when value == null
  let id = as_str(value)?
  fail "empty response id" if id.is_empty()
  fail "conflicting response id" when current != null and current != id
  Ok(id)
}

proc build_calls(ids: Map[Int, Str], names: Map[Int, Str], arguments: Map[Int, Str], types: Map[Int, Str]) -> Result[List[Tool], Error] {
  var seen = set.empty()
  var expected = 0
  let calls: List[Tool] = collect {
    for index in ids.keys() {
      fail "non-contiguous tool call index" unless index == expected
      expected += 1
      let id = ids[index]
      let name = names[index]
      let arguments_text = arguments[index]
      fail "missing tool call id" if id.is_empty()
      fail "tool call id too long" if id.byte_len() > MAX_NAME_BYTES
      fail "duplicate tool call id" if id in seen
      seen = seen.add(id)
      fail "missing tool call name" if name.is_empty()
      fail "tool call name too long" if name.byte_len() > MAX_NAME_BYTES
      fail "tool arguments too large" if arguments_text.byte_len() > MAX_ARGUMENT_BYTES
      fail "unsupported tool call type" unless types[index] == "function"
      yield Tool(id:, function: Invocation(name:, arguments: arguments_text))
    }
  }
  Ok(calls)
}

## Report a pending cancellation marker or elapsed deadline.
export proc watch(cancel: Path?, deadline: Int?, global_cancel: Path?) -> Result[Unit, Error] {
  return Err(StreamError.Interrupted(.Cancelled)) when cancel != null and cancel.exists()
  # A steer request beside the cancel marker supersedes the in-flight request.
  return Err(StreamError.Interrupted(.Steered)) when cancel != null and ((cancel.parent() / "steer").exists() ?? false)
  return Err(StreamError.Interrupted(.Cancelled)) when global_cancel != null and global_cancel.exists()
  if deadline != null {
    let now = time.monotonic()?
    return Err(StreamError.Interrupted(.TimedOut)) when now >= deadline
  }
  Ok(())
}

## Append one JSON progress record for the interactive projection; a failed write never breaks the stream.
export proc note_progress(progress: Path?, event: Map[Any]) {
  guard let file = progress else { return }
  let row = (json.encode(event) ?? "") + "\n"
  guard let fd = unix.open_fd(file, write: true, flags: ["append"]) else { return }
  let _ = unix.write_all_fd(fd, bytes.from_text(row))
  let _ = unix.close_fd(fd)
}

proc count_field(object: Map[Any], key: Str) -> Result[Int?, Error] {
  if let Ok(value) = object.get(key) {
    return Ok(as_nonnegative(value)?) when value != null
  }
  Ok(null)
}

proc parse_responses_usage(usage: Map[Any]) -> Result[UsageCounts, Error] {
  let inputs = as_nonnegative(field(usage, "input_tokens")?)?
  let outputs = as_nonnegative(field(usage, "output_tokens")?)?
  var reasoning = null
  let output_details = optional_section(usage, "output_tokens_details")?
  if !output_details.is_empty() { reasoning = count_field(output_details, "reasoning_tokens")? }
  var cache_read = null
  var cache_write = null
  let input_details = optional_section(usage, "input_tokens_details")?
  if !input_details.is_empty() {
    cache_read = count_field(input_details, "cached_tokens")?
    cache_write = count_field(input_details, "cache_write_tokens")?
  }
  Ok(UsageCounts(inputs:, outputs:, reasoning:, cache_read:, cache_write:))
}

## Decode one bounded model response from an open HTTP stream. When progress is a file, each
## streamed text delta is appended to it as a JSON line so an interactive projection can paint
## partial assistant text before the reply settles.
export proc receive(response: HttpStream, model: Str, gateway: Bool, cancel: Path? = null, deadline: Int? = null, global_cancel: Path? = null, progress: Path? = null) -> Result[Reply, Error] {
  fail "empty model" if model.is_empty()
  note_progress(progress, {op: "start"})
  var pending = b""
  var event_data = ""
  var has_event_data = false
  var event_count = 0
  var total_bytes = 0
  var text = ""
  var inputs = 0
  var outputs = 0
  var reasoning: Int? = null
  var cache_read: Int? = null
  var cache_write: Int? = null
  var request_id: Str? = null
  var model_observed: Str? = null
  var accounted = false
  var finished = false
  var finish_reason = null
  var limited = false
  var complete = false
  var eof = false
  var call_ids: Map[Int, Str] = {}
  var call_names: Map[Int, Str] = {}
  var call_args: Map[Int, Str] = {}
  var call_types: Map[Int, Str] = {}
  var gateway_ids: Map[Str, Int] = {}
  var gateway_next = 0

  while !complete and !eof {
    var incoming = null
    if cancel != null or deadline != null or global_cancel != null {
      watch(cancel, deadline, global_cancel)
      # Poll often enough that an interactive cancel or steer prompt is noticed while the
      # provider is quiet; the blocking path below has no watcher and is unchanged.
      match response.read(8192, timeout: 10ms) {
        Ok(bytes) => { incoming = bytes }
        Err(.Timeout {..}) => { continue }
        Err(problem) => { return Err(problem) }
      }
    } else {
      incoming = response.read(8192)?
    }
    if let part = incoming {
      total_bytes += part.len()
      fail "response too large" if total_bytes > MAX_BYTES
      pending = bytes.concat([pending, part])
      while !complete {
        guard let offset = pending.find(b"\n") else { break }
        let line_text = pending[..offset].utf8()?.trim()
        pending = pending[offset + 1..]
        if line_text.is_empty() {
          if has_event_data {
            let data = event_data
            event_data = ""
            has_event_data = false
            event_count += 1
            fail "too many stream events" if event_count > MAX_EVENTS
            if data == "[DONE]" {
              fail "missing finish" unless finished
              complete = true
            } else if gateway {
              fail "event after finish" if finished
              let root = as_object(json.decode(data)?)?
              let _ = check_error(root)?
              let kind = as_str(field(root, "type")?)?
              if kind == "text-delta" {
                if let Ok(id_value) = root.get("id") {
                  if id_value != null {
                    let _ = as_str(id_value)?
                  }
                }
                let piece = as_str(field(root, "delta")?)?
                text += piece
                note_progress(progress, {op: "delta", text: piece})
              } else if kind == "text-start" or kind == "text-end" {
                if let Ok(id_value) = root.get("id") {
                  if id_value != null {
                    let _ = as_str(id_value)?
                  }
                }
              } else if kind == "reasoning-start" or kind == "reasoning-end" {
                if let Ok(id_value) = root.get("id") {
                  if id_value != null {
                    let _ = as_str(id_value)?
                  }
                }
              } else if kind == "reasoning-delta" {
                if let Ok(id_value) = root.get("id") {
                  if id_value != null {
                    let _ = as_str(id_value)?
                  }
                }
                if let Ok(delta_value) = root.get("delta") {
                  if delta_value != null {
                    let _ = as_str(delta_value)?
                  }
                }
              } else if kind == "tool-input-start" {
                let id = as_str(field(root, "id")?)?
                fail "empty tool call id" if id.is_empty()
                fail "duplicate tool call id" if id in gateway_ids
                fail "too many tool calls" if gateway_next >= MAX_TOOL_CALLS
                let index = gateway_next
                gateway_next += 1
                gateway_ids[id] = index
                call_ids[index] = id
                call_names[index] = ""
                call_args[index] = ""
                call_types[index] = "function"
                if let Ok(name_value) = root.get("toolName") {
                  if name_value != null {
                    call_names[index] = as_str(name_value)?
                  }
                }
              } else if kind == "tool-input-delta" {
                let id = as_str(field(root, "id")?)?
                fail "unknown tool call" unless id in gateway_ids
                let index = gateway_ids[id]
                let updated = call_args[index] + as_str(field(root, "delta")?)?
                fail "tool arguments too large" if updated.byte_len() > MAX_ARGUMENT_BYTES
                call_args[index] = updated
              } else if kind == "tool-input-end" {
                let id = as_str(field(root, "id")?)?
                fail "unknown tool call" unless id in gateway_ids
              } else if kind == "tool-call" {
                var call_id = null
                if let Ok(id_value) = root.get("toolCallId") {
                  if id_value != null { call_id = as_str(id_value)? }
                }
                if call_id == null {
                  if let Ok(id_value) = root.get("id") {
                    if id_value != null { call_id = as_str(id_value)? }
                  }
                }
                guard let id = call_id else { fail "missing tool call id" }
                fail "empty tool call id" if id.is_empty()
                var index = 0
                if id in gateway_ids {
                  index = gateway_ids[id]
                } else {
                  fail "too many tool calls" if gateway_next >= MAX_TOOL_CALLS
                  index = gateway_next
                  gateway_next += 1
                  gateway_ids[id] = index
                  call_ids[index] = id
                  call_names[index] = ""
                  call_args[index] = ""
                  call_types[index] = "function"
                }
                var name_value = null
                if let Ok(found_name) = root.get("toolName") {
                  if found_name != null { name_value = as_str(found_name)? }
                }
                if name_value == null {
                  if let Ok(found_name) = root.get("name") {
                    if found_name != null { name_value = as_str(found_name)? }
                  }
                }
                if let name = name_value {
                  if call_names[index].is_empty() {
                    call_names[index] = name
                  } else {
                    fail "conflicting tool call name" unless call_names[index] == name
                  }
                }
                if call_args[index].is_empty() {
                  if let Ok(input_value) = root.get("input") {
                    if input_value != null {
                      let encoded = if input_value is Str { input_value } else { json.encode(input_value)? }
                      fail "tool arguments too large" if encoded.byte_len() > MAX_ARGUMENT_BYTES
                      call_args[index] = encoded
                    }
                  } else if let Ok(input_value) = root.get("arguments") {
                    if input_value != null {
                      let encoded = as_str(input_value)?
                      fail "tool arguments too large" if encoded.byte_len() > MAX_ARGUMENT_BYTES
                      call_args[index] = encoded
                    }
                  }
                }
              } else if kind == "finish" {
                let reason_object = as_object(field(root, "finishReason")?)?
                let unified = as_str(field(reason_object, "unified")?)?
                if unified == "stop" {
                  fail "unexpected tool calls" unless call_ids.is_empty()
                } else if unified == "tool-calls" or unified == "tool_calls" {
                  fail "missing tool calls" if call_ids.is_empty()
                } else if unified == "length" {
                  fail "unexpected tool calls" unless call_ids.is_empty()
                  limited = true
                } else {
                  fail "unsupported finish reason"
                }
                if let Ok(usage_value) = root.get("usage") {
                  if usage_value != null {
                    let next = parse_gateway_usage(usage_value)?
                    let merged = merge_usage(accounted, UsageTotals(inputs:, outputs:, reasoning:, cache_read:, cache_write:), next)?
                    inputs = merged.inputs
                    outputs = merged.outputs
                    reasoning = merged.reasoning
                    cache_read = merged.cache_read
                    cache_write = merged.cache_write
                    accounted = true
                  } else {
                    fail "missing usage" if call_ids.is_empty()
                  }
                } else {
                  fail "missing usage" if call_ids.is_empty()
                }
                finished = true
              } else if kind == "start" or kind == "finish-step" or kind == "response-metadata" or kind == "message-metadata" {
              } else {
                fail "unsupported stream event"
              }
            } else {
              let root = as_object(json.decode(data)?)?
              let _ = check_error(root)?
              let seen_model = check_model(root, model)?
              if seen_model != null { model_observed = seen_model }
              if let Ok(id_value) = root.get("id") { request_id = record_request_id(request_id, id_value)? }
              let choices = as_list(field(root, "choices")?)?
              fail "expected at most one choice" if choices.len() > 1
              if finished {
                if choices.is_empty() {
                  let next = parse_chat_usage(field(root, "usage")?)?
                  let merged = merge_usage(accounted, UsageTotals(inputs:, outputs:, reasoning:, cache_read:, cache_write:), next)?
                  inputs = merged.inputs
                  outputs = merged.outputs
                  reasoning = merged.reasoning
                  cache_read = merged.cache_read
                  cache_write = merged.cache_write
                  accounted = true
                } else {
                  let choice = as_object(choices[0])?
                  let index = as_nonnegative(field(choice, "index")?)?
                  fail "unexpected choice index" unless index == 0
                  let delta = as_object(field(choice, "delta")?)?
                  if let Ok(value) = delta.get("content") {
                    if value != null {
                      let content = as_str(value)?
                      fail "content after finish" unless content.is_empty()
                    }
                  }
                  if let Ok(value) = delta.get("tool_calls") {
                    if value != null {
                      let calls = as_list(value)?
                      fail "tool calls after finish" unless calls.is_empty()
                    }
                  }
                  if let Ok(value) = delta.get("role") {
                    if value != null {
                      let role = as_str(value)?
                      fail "invalid role" unless role == "assistant"
                    }
                  }
                  if let Ok(value) = choice.get("finish_reason") {
                    if value != null {
                      let reason = as_str(value)?
                      fail "conflicting finish reason" unless finish_reason != null and reason == finish_reason
                    }
                  }
                  let next = parse_chat_usage(field(root, "usage")?)?
                  let merged = merge_usage(accounted, UsageTotals(inputs:, outputs:, reasoning:, cache_read:, cache_write:), next)?
                  inputs = merged.inputs
                  outputs = merged.outputs
                  reasoning = merged.reasoning
                  cache_read = merged.cache_read
                  cache_write = merged.cache_write
                  accounted = true
                }
              } else if choices.is_empty() {
                fail "missing finish reason"
              } else {
                let choice = as_object(choices[0])?
                let index = as_nonnegative(field(choice, "index")?)?
                fail "unexpected choice index" unless index == 0
                let delta = as_object(field(choice, "delta")?)?
                if let Ok(value) = delta.get("role") {
                  if value != null {
                    let role = as_str(value)?
                    fail "invalid role" unless role == "assistant"
                  }
                }
                if let Ok(value) = delta.get("content") {
                  if value != null {
                    let piece = as_str(value)?
                    text += piece
                    note_progress(progress, {op: "delta", text: piece})
                  }
                }
                if let Ok(value) = delta.get("tool_calls") {
                  if value != null {
                    let tool_deltas = as_list(value)?
                    var seen_in_delta = []
                    for item in tool_deltas {
                      let tool_delta = as_object(item)?
                      let tool_index = as_nonnegative(field(tool_delta, "index")?)?
                      fail "too many tool calls" if tool_index >= MAX_TOOL_CALLS
                      fail "duplicate tool index" if tool_index in seen_in_delta
                      seen_in_delta += [tool_index]
                      if tool_index not in call_ids {
                        call_ids[tool_index] = ""
                        call_names[tool_index] = ""
                        call_args[tool_index] = ""
                        call_types[tool_index] = "function"
                      }
                      if let Ok(kind_value) = tool_delta.get("type") {
                        if kind_value != null {
                          let kind = as_str(kind_value)?
                          fail "unsupported tool type" unless kind == "function"
                          call_types[tool_index] = kind
                        }
                      }
                      if let Ok(id_value) = tool_delta.get("id") {
                        if id_value != null {
                          let id = as_str(id_value)?
                          fail "empty tool call id" if id.is_empty()
                          fail "tool call id too long" if id.byte_len() > MAX_NAME_BYTES
                          let prior = call_ids[tool_index]
                          if prior.is_empty() {
                            call_ids[tool_index] = id
                          } else {
                            fail "conflicting tool call id" unless prior == id
                          }
                        }
                      }
                      if let Ok(function_value) = tool_delta.get("function") {
                        if function_value != null {
                          let function = as_object(function_value)?
                          if let Ok(name_value) = function.get("name") {
                            if name_value != null {
                              let updated = call_names[tool_index] + as_str(name_value)?
                              fail "tool call name too long" if updated.byte_len() > MAX_NAME_BYTES
                              call_names[tool_index] = updated
                            }
                          }
                          if let Ok(arguments_value) = function.get("arguments") {
                            if arguments_value != null {
                              let updated = call_args[tool_index] + as_str(arguments_value)?
                              fail "tool arguments too large" if updated.byte_len() > MAX_ARGUMENT_BYTES
                              call_args[tool_index] = updated
                            }
                          }
                        }
                      }
                    }
                  }
                }
                if let Ok(usage_value) = root.get("usage") {
                  if usage_value != null {
                    let next = parse_chat_usage(usage_value)?
                    let merged = merge_usage(accounted, UsageTotals(inputs:, outputs:, reasoning:, cache_read:, cache_write:), next)?
                    inputs = merged.inputs
                    outputs = merged.outputs
                    reasoning = merged.reasoning
                    cache_read = merged.cache_read
                    cache_write = merged.cache_write
                    accounted = true
                  }
                }
                if let Ok(value) = choice.get("finish_reason") {
                  if value != null {
                    let reason = as_str(value)?
                    fail "unsupported finish reason" unless reason in ["stop", "tool_calls", "length"]
                    if reason == "tool_calls" {
                      fail "missing tool call" if call_ids.is_empty()
                    } else {
                      fail "unexpected tool call" unless call_ids.is_empty()
                    }
                    if reason == "length" { limited = true }
                    finish_reason = reason
                    finished = true
                  }
                }
              }
            }
          }
        } else if line_text.starts_with(":") {
        } else if line_text.starts_with("data:") {
          let value = line_text.byte_slice(5).trim()
          if has_event_data { event_data += "\n" }
          event_data += value
          has_event_data = true
        } else if line_text.starts_with("event:") or line_text.starts_with("id:") or line_text.starts_with("retry:") {
        } else {
          fail "malformed event stream"
        }
      }
    } else {
      eof = true
    }
  }

  if !gateway {
    fail "missing stream terminator" unless complete
  } else if !complete {
    fail "truncated event stream" unless pending.is_empty()
    fail "truncated event stream" if has_event_data
    fail "missing finish" unless finished
  }
  fail "missing finish" unless finished
  let calls = build_calls(call_ids, call_names, call_args, call_types)?
  fail "missing usage" unless accounted or !calls.is_empty()
  Ok(Reply(text:, calls:, inputs:, outputs:, accounted:, limited:, request_id:, reasoning:, cache_read:, cache_write:, model_observed:, effort_observed: null))
}


proc map_of_value(value: Any) -> Map[Any] {
  if let Ok(found) = value.require(Map[Any]) { found } else { {} }
}

proc text_of_value(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc responses_effort(response: Map[Any]) -> Str? {
  if let Ok(value) = response.get("reasoning_effort") {
    let found = text_of_value(value)
    return found when found != null
  }
  if let Ok(value) = response.get("reasoning") {
    if value != null {
      if let Ok(fields) = value.require(Map[Any]) {
        if let Ok(effort) = fields.get("effort") {
          return text_of_value(effort) when effort != null
        }
      }
    }
  }
  null
}

type ResponseIdentity = {request_id: Str?, model_observed: Str?}

proc note_response_identity(response: Map[Any], model: Str, request_id: Str?, model_observed: Str?) -> Result[ResponseIdentity, Error] {
  var seen_id = request_id
  if let Ok(id_value) = response.get("id") { seen_id = record_request_id(seen_id, id_value)? }
  var seen_model = model_observed
  let checked = check_model(response, model)?
  if checked != null { seen_model = checked }
  Ok({request_id: seen_id, model_observed: seen_model})
}

## Decode one Responses API event stream from an open HTTP stream.
export proc receive_responses(response: HttpStream, model: Str, cancel: Path? = null, deadline: Int? = null, global_cancel: Path? = null, progress: Path? = null) -> Result[Reply, Error] {
  fail "empty model" if model.is_empty()
  note_progress(progress, {op: "start"})
  var pending = b""
  var event_data = ""
  var has_event_data = false
  var event_count = 0
  var total_bytes = 0
  var text = ""
  var totals = UsageTotals(inputs: 0, outputs: 0, reasoning: null, cache_read: null, cache_write: null)
  var accounted = false
  var request_id: Str? = null
  var model_observed: Str? = null
  var effort_observed: Str? = null
  var limited = false
  var finished = false
  var complete = false
  var eof = false
  var call_ids: Map[Int, Str] = {}
  var call_names: Map[Int, Str] = {}
  var call_args: Map[Int, Str] = {}
  var call_types: Map[Int, Str] = {}
  var seen_calls = set.empty()
  var next_call = 0

  while !complete and !eof {
    var incoming = null
    if cancel != null or deadline != null or global_cancel != null {
      watch(cancel, deadline, global_cancel)
      # Poll often enough that an interactive cancel or steer prompt is noticed while the
      # provider is quiet; the blocking path below has no watcher and is unchanged.
      match response.read(8192, timeout: 10ms) {
        Ok(bytes) => { incoming = bytes }
        Err(.Timeout {..}) => { continue }
        Err(problem) => { return Err(problem) }
      }
    } else {
      incoming = response.read(8192)?
    }
    if let part = incoming {
      total_bytes += part.len()
      fail "response too large" if total_bytes > MAX_BYTES
      pending = bytes.concat([pending, part])
      while !complete {
        guard let offset = pending.find(b"\n") else { break }
        let line_text = pending[..offset].utf8()?.trim()
        pending = pending[offset + 1..]
        if line_text.is_empty() {
          if has_event_data {
            let data = event_data
            event_data = ""
            has_event_data = false
            event_count += 1
            fail "too many stream events" if event_count > MAX_EVENTS
            if data == "[DONE]" {
              fail "missing response completion" unless finished
              complete = true
            } else {
              let root = as_object(json.decode(data)?)?
              let kind = as_str(field(root, "type")?)?
              if kind == "response.output_text.delta" {
                let piece = as_str(field(root, "delta")?)?
                text += piece
                note_progress(progress, {op: "delta", text: piece})
              } else if kind == "response.output_item.done" {
                fail "event after finish" if finished
                let item = as_object(field(root, "item")?)?
                let item_type = as_str(field(item, "type")?)?
                if item_type == "function_call" {
                  let call_id = as_str(field(item, "call_id")?)?
                  let name = as_str(field(item, "name")?)?
                  let arguments = text_of_value(item.get("arguments") ?? null) ?? ""
                  fail "empty tool call id" if call_id.is_empty()
                  fail "empty tool call name" if name.is_empty()
                  fail "duplicate tool call id" if call_id in seen_calls
                  fail "too many tool calls" if next_call >= MAX_TOOL_CALLS
                  fail "tool arguments too large" if arguments.byte_len() > MAX_ARGUMENT_BYTES
                  call_ids[next_call] = call_id
                  call_names[next_call] = name
                  call_args[next_call] = arguments
                  call_types[next_call] = "function"
                  seen_calls = seen_calls.add(call_id)
                  next_call += 1
                } else if item_type != "message" and item_type != "reasoning" {
                  fail f"unsupported response output item: {item_type}"
                }
              } else if kind == "response.completed" or kind == "response.incomplete" {
                fail "event after finish" if finished
                let answer = as_object(field(root, "response")?)?
                let identity = note_response_identity(answer, model, request_id, model_observed)?
                request_id = identity.request_id
                model_observed = identity.model_observed
                effort_observed = responses_effort(answer)
                let status = as_str(field(answer, "status")?)?
                if let Ok(details_value) = answer.get("incomplete_details") {
                  if details_value != null {
                    let details = as_object(details_value)?
                    let reason = as_str(field(details, "reason")?)?
                    fail f"incomplete response: {reason}" unless reason == "max_output_tokens"
                    fail "incomplete response status" unless status == "incomplete"
                    limited = true
                  }
                }
                if status == "failed" {
                  let error = map_of_value(answer.get("error") ?? null)
                  let code = clean_code(text_of_value(error.get("code") ?? null))
                  fail f"provider response failed: {code}"
                }
                fail "unexpected response status" unless status == "completed" or status == "incomplete"
                fail "incomplete response status" unless status == "completed" or limited
                if let Ok(usage_value) = answer.get("usage") {
                  if usage_value != null {
                    let counts = parse_responses_usage(as_object(usage_value)?)?
                    let merged = merge_usage(accounted, totals, counts)?
                    totals = merged
                    accounted = true
                  }
                }
                for item in as_list(answer.get("output") ?? [])? {
                  let fields = map_of_value(item)
                  let item_type = text_of_value(fields.get("type") ?? null) ?? ""
                  if item_type == "function_call" {
                    let call_id = text_of_value(fields.get("call_id") ?? null) ?? ""
                    fail "unhandled function call" unless call_id in seen_calls
                  } else if item_type != "message" and item_type != "reasoning" {
                    fail f"unsupported response output item: {item_type}"
                  }
                }
                finished = true
                complete = true
              } else if kind == "response.failed" {
                fail "event after finish" if finished
                let answer = as_object(field(root, "response")?)?
                let error = map_of_value(answer.get("error") ?? null)
                let code = clean_code(text_of_value(error.get("code") ?? null))
                fail f"provider response failed: {code}"
              } else if kind == "error" {
                let code = clean_code(text_of_value(root.get("code") ?? null))
                fail f"provider stream error: {code}"
              } else if kind == "response.created" or kind == "response.in_progress" {
                fail "event after finish" if finished
                let answer = map_of_value(root.get("response") ?? null)
                let identity = note_response_identity(answer, model, request_id, model_observed)?
                request_id = identity.request_id
                model_observed = identity.model_observed
              } else if kind not in RESPONSES_BENIGN_EVENTS {
                fail f"unsupported response stream event: {kind}"
              }
            }
          }
        } else if line_text.starts_with(":") {
        } else if line_text.starts_with("data:") {
          let value = line_text.byte_slice(5).trim()
          if has_event_data { event_data += "\n" }
          event_data += value
          has_event_data = true
        } else if line_text.starts_with("event:") or line_text.starts_with("id:") or line_text.starts_with("retry:") {
        } else {
          fail "malformed event stream"
        }
      }
    } else {
      eof = true
    }
  }

  fail "missing response completion" unless complete and finished
  let calls = build_calls(call_ids, call_names, call_args, call_types)?
  fail "missing usage" unless accounted or !calls.is_empty()
  let {inputs, outputs, reasoning, cache_read, cache_write, ..} = totals
  Ok(Reply(text:, calls:, inputs:, outputs:, accounted:, limited:, request_id:, reasoning:, cache_read:, cache_write:, model_observed:, effort_observed:))
}
