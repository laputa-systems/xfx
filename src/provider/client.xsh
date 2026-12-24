##! Loopback transports and route-specific request framing.
use config.identity
use provider.wire
use tools.read

type Header = {name: Str, value: Str}
## Encoded provider submission.
export type Request = {headers: List[Header], body: Str}
type Plain = {role: Str, content: Str}

## Encode history using the selected protocol.
export proc request(cmd: identity.Ask, messages: List[Any], session: Str) -> Result[Request, Error] {
  var headers = [Header(name: "Content-Type", value: "application/json")]
  let tools = [read.schema()]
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

## Retry only an explicit immediate rejection of the first submission.
export proc exchange(cmd: identity.Ask, outbound: Request, retryable: Bool) -> Result[wire.Reply, Error] {
  for attempt in range(2) {
    let response = net.open({method: "POST", url: cmd.url, headers: outbound.headers, body: bytes.from_text(outbound.body), redirects: 0, timeout: cmd.timeout, max_body_bytes: 1048576})?
    if response.status == 429 and attempt == 0 and retryable {
      let delays = [h.value for h in response.headers if h.name.lower() == "retry-after"]
      continue if delays == ["0"]
    }
    fail "request rejected" unless response.status == 200
    let types = [h.value.split(";")[0].trim().lower() for h in response.headers if h.name.lower() == "content-type"]
    fail "expected event stream" unless types == ["text/event-stream"]
    let reply = wire.receive(response, cmd.model, cmd.route == .Gateway)?
    fail "unsolicited Gateway tool" if cmd.route == .Gateway and !reply.calls.is_empty()
    return Ok(reply)
  }
  fail "retry limit"
}
