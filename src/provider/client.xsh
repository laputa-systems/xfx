##! Loopback transports and route-specific request framing.
use config.identity
use provider.wire
use tools.edit
use tools.read
use tools.shell

## One request header name and value.
export type Header = {name: Str, value: Str}
## Encoded provider submission.
export type Request = {headers: List[Header], body: Str}
type Plain = {role: Str, content: Str}

## Encode history using the selected protocol.
export proc request(cmd: identity.Ask, messages: List[Any], session: Str, extra_tools: List[Any] = []) -> Result[Request, Error] {
  var headers = [Header(name: "Content-Type", value: "application/json")]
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
    }
  }
  for extra in extra_tools { tools += [extra] }
  if cmd.route == .Gateway {
    let prompt = collect {
      for message in messages {
        let line = message.require(Plain)?
        yield {role: line.role, content: [{type: "text", text: line.content}]}
      }
    }
    let extra: Map[Str] = {"ai-gateway-protocol-version": "0.0.1", "ai-language-model-specification-version": "4", "ai-language-model-streaming": "true", "ai-language-model-id": cmd.model, "x-session-id": session, "x-session-affinity": session}
    for {key, value} in extra {
      headers += [Header(name: key, value:)]
    }
    return Ok(Request(headers:, body: json.encode({prompt, providerOptions: {gateway: {}}})?))
  }
  let common = {model: cmd.model, stream: true, stream_options: {include_usage: true}, messages, tools, reasoning_effort: identity.effort_name(cmd.effort)}
  if cmd.route == .Router {
    let provider = {zdr: true, data_collection: "deny", require_parameters: true, allow_fallbacks: false, max_price: {prompt: "0.15", completion: "0.60"}}
    let body = json.encode({model: cmd.model, stream: true, stream_options: {include_usage: true}, messages, tools, reasoning: {effort: identity.effort_name(cmd.effort)}, provider})?
    return Ok(Request(headers:, body:))
  }
  Ok(Request(headers:, body: json.encode(common)?))
}

## Send one encoded provider submission with the serialized route and model identity.
export proc exchange_request(url: Str, timeout: Duration, model: Str, gateway: Bool, outbound: Request, retryable: Bool, cancel: Path? = null, deadline: Int? = null, global_cancel: Path? = null) -> Result[wire.Reply, Error] {
  for attempt in range(2) {
    match wire.watch(cancel, deadline, global_cancel) {
      Ok(_) => ()
      Err(cause) => { return Err(cause) }
    }
    let response = net.open({method: "POST", url: url, headers: outbound.headers, body: bytes.from_text(outbound.body), redirects: 0, timeout: timeout, max_body_bytes: 1048576})?
    if response.status == 429 and attempt == 0 and retryable {
      let delays = [h.value for h in response.headers if h.name.lower() == "retry-after"]
      continue if delays == ["0"]
    }
    fail "request rejected" unless response.status == 200
    let types = [h.value.split(";")[0].trim().lower() for h in response.headers if h.name.lower() == "content-type"]
    fail "expected event stream" unless types == ["text/event-stream"]
    let reply = wire.receive(response, model, gateway, cancel, deadline, global_cancel)?
    fail "unsolicited Gateway tool" if gateway and !reply.calls.is_empty()
    return Ok(reply)
  }
  fail "retry limit"
}
