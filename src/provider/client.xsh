##! Loopback transports and route-specific request framing.
use composition.subagent as subagent
use composition.toolbox
use config.identity
use config.secrets as secrets
use json
use provider.wire
use tools.edit
use tools.question
use tools.read
use tools.shell

## One request header name and value.
export type Header = {name: Str, value: Str}
## Encoded provider submission.
export type Request = {headers: List[Header], body: Str}
type Plain = {role: Str, content: Str}
type ResponsesInput = {instructions: Str, input: List[Any]}


proc responses_tool(schema: Any) -> Result[Map[Any], Error] {
  let fields = schema.require(Map[Any])?
  let function = fields.get("function")?.require(Map[Any])?
  let name = function.get("name")?.require(Str)?
  var out: Map[Any] = {type: "function", name: name}
  if let Ok(desc) = function.get("description") {
    if desc != null { out["description"] = desc }
  }
  if let Ok(params) = function.get("parameters") {
    if params != null { out["parameters"] = params }
  }
  Ok(out)
}

proc responses_input(messages: List[Any]) -> Result[ResponsesInput, Error] {
  var instructions = []
  var items: List[Any] = []
  for message in messages {
    let fields = message.require(Map[Any])?
    let role = fields.get("role")?.require(Str)?
    let raw_content = fields.get("content") ?? null
    let content = if raw_content == null {
      ""
    } else if let Ok(found) = raw_content.require(Str) {
      found
    } else {
      fail "message content must be a string on the subscription route"
    }
    if role == "system" {
      instructions += [content]
    } else if role == "user" {
      items += [{role: "user", content: content}]
    } else if role == "assistant" {
      if !content.is_empty() { items += [{role: "assistant", content: content}] }
      if let Ok(value) = fields.get("tool_calls") {
        if value != null {
          let calls = value.require(List[Any])?
          for entry in calls {
            let call = entry.require(Map[Any])?
            let function = call.get("function")?.require(Map[Any])?
            items += [{type: "function_call", call_id: call.get("id")?.require(Str)?, name: function.get("name")?.require(Str)?, arguments: function.get("arguments")?.require(Str)?}]
          }
        }
      }
    } else if role == "tool" {
      items += [{type: "function_call_output", call_id: fields.get("tool_call_id")?.require(Str)?, output: content}]
    } else {
      fail f"unsupported message role: {role}"
    }
  }
  Ok({instructions: instructions.join("\n\n"), input: items})
}

proc responses_request(cmd: identity.Ask, messages: List[Any], tools: List[Any]) -> Result[Request, Error] {
  let effort_name = identity.effort_name(cmd.effort)
  fail "unsupported effort for the subscription route" if effort_name == "max"
  let translated = responses_input(messages)?
  let schemas = [responses_tool(tool)? for tool in tools]
  var body: Map[Any] = {model: cmd.model, input: translated.input, store: false, stream: true}
  # FX names the effort only when it is not the model's default (`auto`).
  if effort_name != "auto" { body["reasoning"] = {effort: effort_name} }
  if !translated.instructions.is_empty() { body["instructions"] = translated.instructions }
  if !schemas.is_empty() { body["tools"] = schemas }
  let headers = [Header(name: "Content-Type", value: "application/json")]
  Ok(Request(headers, json.encode(body)?))
}

# The effort XFX sends on Chat Completions: the chosen level, or XFX's default `low`
# for FX's `auto` (which sends no effort on routes that omit the field).
proc chat_effort(effort: identity.Effort) -> Str {
  let name = identity.effort_name(effort)
  return "low" when name == "auto"
  name
}

# The AI Gateway route's request body: FX's v4 gateway shape (`prompt`, `tools`,
# `reasoning`, `providerOptions`). Fast mode asks for `providerOptions.gateway.speed`
# and Ultrafast for `providerOptions.gateway.only` plus the OpenAI `serviceTier`,
# as FX's `vercel_protocol.writeProviderOptions` writes them.
proc gateway_body(cmd: identity.Ask, prompt: List[Any]) -> Map[Any] {
  let effort = identity.effort_name(cmd.effort)
  var options: Map[Any] = {}
  if effort != "auto" { options["reasoning"] = effort }
  options["prompt"] = prompt
  if cmd.ultrafast_mode {
    options["providerOptions"] = {gateway: {only: ["openai"]}, openai: {serviceTier: "ultrafast"}}
  } else if cmd.fast_mode {
    options["providerOptions"] = {gateway: {speed: "fast"}}
  }
  options
}

proc broker_authorization() -> Result[Header, Error] {
  guard let key = e"XFX_BROKER_KEY" else { fail "missing broker key" }
  fail "missing broker key" if key.is_empty()
  Ok(Header(name: "Authorization", value: f"Bearer {key}"))
}

proc failure_code(text: Str) -> Str {
  if let Ok(decoded) = json.decode(text) {
    if let Ok(fields) = decoded.require(Map[Any]) {
      if let Ok(error) = fields.get("error") {
        if let Ok(error_fields) = error.require(Map[Any]) {
          if let Ok(code) = error_fields.get("code")?.require(Str) {
            return code when rx"^[A-Za-z0-9_.-]{1,64}$".matches(code)
            return ""
          }
        }
      }
      if let Ok(code) = fields.get("code")?.require(Str) {
        return code when rx"^[A-Za-z0-9_.-]{1,64}$".matches(code)
        return ""
      }
    }
  }
  ""
}

## Encode history using the selected protocol.
export proc request(cmd: identity.Ask, messages: List[Any], session: Str, extra_tools: List[Any] = []) -> Result[Request, Error] {
  var headers = [Header(name: "Content-Type", value: "application/json")]
  if let key_path = cmd.auth_path {
    let credential = secrets.read_key(key_path)?
    headers += [Header(name: "Authorization", value: f"Bearer {credential.value}")]
  } else if cmd.route == .Stencil {
    guard let key = e"XFX_BROKER_KEY" else { fail "missing broker key" }
    fail "missing broker key" if key.is_empty()
    headers += [Header(name: "Authorization", value: f"Bearer {key}")]
  }
  var tools: List[Any] = []
  for name in cmd.tools {
    if name == "read_file" {
      tools += [read.schema()]
    } else if name == "write_file" {
      tools += [edit.write_schema()]
    } else if name == "edit_file" {
      tools += [edit.edit_schema()]
    } else if name == "shell" {
      tools += [shell.schema()]
    } else if name == "toolbox" {
      tools += [toolbox.schema()]
    } else if name == "subagent" {
      tools += [subagent.schema()]
    } else if name == "ask_user_question" {
      tools += [question.schema()]
    }
  }
  for extra in extra_tools { tools += [extra] }
  return responses_request(cmd, messages, tools) when cmd.route == .Responses
  if cmd.route == .Gateway {
    var prompt: List[Any] = []
    for message in messages {
      let line = message.require(Plain)?
      prompt += [{role: line.role, content: [{type: "text", text: line.content}]}]
    }
    let extra: Map[Str] = {"ai-gateway-protocol-version": "0.0.1", "ai-language-model-specification-version": "4", "ai-language-model-streaming": "true", "ai-language-model-id": cmd.model, "x-session-id": session, "x-session-affinity": session}
    for {key, value} in extra {
      headers += [Header(name: key, value:)]
    }
    return Ok(Request(headers:, body: json.encode(gateway_body(cmd, prompt))?))
  }
  let common = {model: cmd.model, stream: true, stream_options: {include_usage: true}, messages, tools, reasoning_effort: chat_effort(cmd.effort)}
  if cmd.route == .Router {
    let provider = {zdr: true, data_collection: "deny", require_parameters: true, allow_fallbacks: false, max_price: {prompt: "0.15", completion: "0.60"}}
    let body = json.encode({model: cmd.model, stream: true, stream_options: {include_usage: true}, messages, tools, reasoning: {effort: chat_effort(cmd.effort)}, provider})?
    return Ok(Request(headers:, body:))
  }
  Ok(Request(headers:, body: json.encode(common)?))
}

proc rejection_message(status: Int, detail: Str, headers: List[Header]) -> Str {
  let delays = [h.value.trim() for h in headers if h.name.lower() == "retry-after"]
  let flat = detail.replace("\n", with: " ").replace("\r", with: " ").replace("\t", with: " ").trim()
  let raw = bytes.from_text(flat)
  let bounded = if raw.len() <= 300 { flat } else { (raw.slice(0, 300).utf8() ?? "") + "..." }
  var text = f"provider request rejected ({status})"
  if !delays.is_empty() { text += f": retry-after {delays[0]}" }
  if !bounded.is_empty() { text += if delays.is_empty() { f": {bounded}" } else { f"; {bounded}" } }
  text
}

## Send one encoded provider submission with the serialized route and model identity.
##
## With progress set, each streamed text delta and each retry or rejection is appended to that file
## as a JSON line for an interactive projection. With retries above zero, transient server and
## rate-limit rejections wait the backoff schedule (1s, 2s, 4s, ...) and resend until the budget
## is spent; cancellation and a steering request end the wait and the request at once.
export proc exchange_request(url: Str, timeout: Duration, model: Str, gateway: Bool, outbound: Request, retryable: Bool, responses: Bool, cancel: Path? = null, deadline: Int? = null, global_cancel: Path? = null, progress: Path? = null, retries: Int = 0) -> Result[wire.Reply, Error] {
  if responses {
    return exchange_responses(url, timeout, model, outbound, cancel, deadline, global_cancel, progress)
  }
  let delays_ms = [1000, 2000, 4000, 8000, 16000, 30000]
  var retried_429 = false
  var retry_index = 0
  loop {
    match wire.watch(cancel, deadline, global_cancel) {
      Ok(_) => ()
      Err(cause) => { return Err(cause) }
    }
    let response = net.open({method: "POST", url: url, headers: outbound.headers, body: bytes.from_text(outbound.body), redirects: 0, timeout: timeout, max_body_bytes: 1048576})?
    if response.status == 429 and !retried_429 and retryable {
      let delays = [h.value for h in response.headers if h.name.lower() == "retry-after"]
      if delays == ["0"] {
        retried_429 = true
        continue
      }
    }
    if response.status != 200 {
      var detail = ""
      if let Ok(part) = response.read(4096, timeout: 200ms) {
        if let found = part { detail = found.utf8() ?? "" }
      }
      if retryable and retry_index < retries and retryable_status(response.status) {
        let at = if retry_index < delays_ms.len() { retry_index } else { delays_ms.len() - 1 }
        let wait_ms = delays_ms[at]
        wire.note_progress(progress, {op: "retry", label: retry_label(response.status), seconds: wait_ms / 1000, try: retry_index + 2})
        retry_wait(wait_ms, cancel, deadline, global_cancel)?
        retry_index += 1
        continue
      }
      wire.note_progress(progress, {op: "reject", status: response.status, body: detail.trim()})
      fail rejection_message(response.status, detail, response.headers)
    }
    let types = [h.value.split(";")[0].trim().lower() for h in response.headers if h.name.lower() == "content-type"]
    fail "expected event stream" unless types == ["text/event-stream"]
    let reply = wire.receive(response, model, gateway, cancel, deadline, global_cancel, progress)?
    fail "unsolicited Gateway tool" if gateway and !reply.calls.is_empty()
    return Ok(reply)
  }
  fail "retry limit"
}

proc retry_label(status: Int) -> Str {
  return "Rate limited" when status == 429
  "Provider error"
}

proc retryable_status(status: Int) -> Bool {
  status == 408 or status == 429 or (status >= 500 and status <= 599)
}

proc retry_wait(ms: Int, cancel: Path?, deadline: Int?, global_cancel: Path?) -> Result[Unit, Error] {
  let started = time.monotonic() ?? 0
  loop {
    match wire.watch(cancel, deadline, global_cancel) {
      Ok(_) => ()
      Err(cause) => { return Err(cause) }
    }
    let now = time.monotonic() ?? 0
    return Ok(()) when now - started >= ms * 1000000
    time.sleep(25ms)
  }
}

proc exchange_responses(url: Str, timeout: Duration, model: Str, outbound: Request, cancel: Path?, deadline: Int?, global_cancel: Path?, progress: Path? = null) -> Result[wire.Reply, Error] {
  fail "subscription route requires a loopback broker" unless rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1/responses$".matches(url)
  let auth = broker_authorization()?
  match wire.watch(cancel, deadline, global_cancel) {
    Ok(_) => ()
    Err(cause) => { return Err(cause) }
  }
  let headers = [@outbound.headers, auth]
  let response = net.open({method: "POST", url: url, headers: headers, body: bytes.from_text(outbound.body), redirects: 0, timeout: timeout, max_body_bytes: 1048576})?
  if response.status != 200 {
    var detail = ""
    if let Ok(bytes) = response.read(4096, timeout: 200ms) {
      if let part = bytes { detail = part.utf8() ?? "" }
    }
    let code = failure_code(detail)
    wire.note_progress(progress, {op: "reject", status: response.status, body: detail.trim()})
    fail f"subscription route rejected ({response.status}): {code}" unless code.is_empty()
    fail f"subscription route rejected ({response.status})"
  }
  let types = [h.value.split(";")[0].trim().lower() for h in response.headers if h.name.lower() == "content-type"]
  fail "expected event stream" unless types == ["text/event-stream"]
  wire.receive_responses(response, model, cancel, deadline, global_cancel, progress)
}
