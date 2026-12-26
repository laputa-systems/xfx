##! Trusted-side loopback broker for the ChatGPT subscription route.

use bytes
use fs
use hash
use io
use json
use net
use random
use subscription.auth
use time

const MAX_REQUEST = 8388608
const MAX_RESPONSE = 8388608
const STREAM_SCAN_LIMIT = 262144
const ERROR_BODY_LIMIT = 1048576

type BrokerHead = {method: Str, target: Str, headers: List[Any], body: Bytes, raw_head: Bytes}

type BrokerReply = {status: Int, content_type: Str, body: Str}

proc header_value(headers: List[Any], name: Str) -> Str? {
  let wanted = name.lower()
  for entry in headers {
    if let Ok(fields) = entry.require(Map[Any]) {
      let key = fields.get("name")?.require(Str) ?? ""
      if key.lower() == wanted {
        if let Ok(value) = fields.get("value")?.require(Str) { return value }
      }
    }
  }
  null
}

proc content_length(headers: List[Any]) -> Int {
  let raw = header_value(headers, "content-length") ?? "0"
  return 0 unless rx"^[0-9]{1,8}$".matches(raw)
  json.decode(raw)?.require(Int) ?? 0
}

proc read_request(conn: TcpConnection) -> Result[BrokerHead, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    fail "connection closed before a request arrived" if part.is_empty()
    raw = bytes.concat([raw, part])
    fail "request head too large" if raw.len() > 65536
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let headers: List[Any] = collect {
    for h in head.headers { yield {name: h.name, value: h.value} }
  }
  let size = content_length(headers)
  fail "request body too large" if size > MAX_REQUEST
  var body = raw[head.consumed..]
  while body.len() < size {
    let part = conn.recv(65536)?
    fail "connection closed during the request body" if part.is_empty()
    body = bytes.concat([body, part])
  }
  Ok({method: head.method, target: head.target, headers: headers, body: body[0..size], raw_head: raw[0..head.consumed]})
}

proc reply(conn: TcpConnection, status: Int, content_type: Str, body: Bytes) {
  let reason = match status {
    200 => "OK"
    400 => "Bad Request"
    401 => "Unauthorized"
    403 => "Forbidden"
    404 => "Not Found"
    405 => "Method Not Allowed"
    429 => "Too Many Requests"
    502 => "Bad Gateway"
    503 => "Service Unavailable"
    else => "Error"
  }
  let head = f"HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {body.len()}\r\nConnection: close\r\n\r\n"
  let _ = conn.send(bytes.from_text(head))
  let _ = conn.send(body)
  let _ = conn.close()
}

proc reply_json(conn: TcpConnection, status: Int, body: Str) {
  reply(conn, status, "application/json", bytes.from_text(body))
}

proc error_body(code: Str, message: Str) -> Str {
  json.encode({error: {code: code, message: message}}) ?? "{}"
}

proc authorized(head: BrokerHead, key: Str) -> Bool {
  guard let supplied = header_value(head.headers, "authorization") else { return false }
  let expected_hash = hash.sha256(bytes.from_text("Bearer " + key)).hex()
  let supplied_hash = hash.sha256(bytes.from_text(supplied)).hex()
  supplied_hash == expected_hash
}

proc write_key_file(key_file: Path, key: Str) {
  let parent = key_file.parent()
  parent.mkdir() ?? { |problem| return Err(problem) }
  let root = fs.open_root(parent)?
  let rel = fp"{key_file.name()}".require(RelPath)?
  root.write_atomic(rel, key + "\n", mode: 0o600, replace: "regular_or_absent") ?? { |problem| return Err(problem) }
  Ok(())
}

proc model_of(body: Bytes) -> Str {
  let text = body.utf8() ?? ""
  let decoded = json.decode(text) ?? { |_| return "" }
  if let Ok(fields) = decoded.require(Map[Any]) {
    if let Ok(model) = (fields.get("model") ?? null).require(Str) { return model }
  }
  ""
}

proc str_of(value: Any) -> Str {
  if let Ok(found) = value.require(Str) { found } else { "" }
}

proc hex_text(value: Int) -> Str {
  let digits = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
  var rest = value
  let stack = collect {
    yield "0" when rest == 0
    while rest > 0 {
      yield digits[rest % 16]
      rest = rest / 16
    }
  }
  let ordered = collect {
    var i = stack.len() - 1
    while i >= 0 {
      yield stack[i]
      i -= 1
    }
  }
  ordered.join("")
}

proc send_chunk(conn: TcpConnection, part: Bytes) {
  conn.send(bytes.from_text(hex_text(part.len()) + "\r\n"))
  conn.send(part)
  conn.send(bytes.from_text("\r\n"))
  Ok(())
}

proc response_content_type(types: List[Str], streaming: Bool) -> Str {
  if types.is_empty() { return if streaming { "text/event-stream" } else { "application/json" } }
  types[0].split(";")[0].trim()
}

proc upstream_headers(token: Str, streaming: Bool, method: Str) -> List[Any] {
  var headers: List[Any] = [{name: "Authorization", value: "Bearer " + token}, {name: "Accept", value: if streaming { "text/event-stream" } else { "application/json" }}]
  if method == "POST" { headers += [{name: "Content-Type", value: "application/json"}] }
  headers
}

proc forward_models(api_base: Str, token: Str) -> Result[BrokerReply, Error] {
  let response = net.request({method: "GET", url: api_base + "/models", headers: upstream_headers(token, false, "GET"), body: b"", redirects: 0, timeout: 30s, max_body_bytes: MAX_RESPONSE})?
  let types = [h.value for h in response.headers if h.name.lower() == "content-type"]
  Ok({status: response.status, content_type: response_content_type(types, false), body: response.body.utf8() ?? ""})
}

proc read_bounded(response: HttpStream, limit: Int) -> Result[Bytes, Error] {
  var out = b""
  while out.len() < limit {
    match response.read(65536, timeout: 30s) {
      Ok(part) => {
        break when part == null
        out = bytes.concat([out, part])
      }
      Err(.Timeout {..}) => { continue }
      Err(problem) => { return Err(problem) }
    }
  }
  let capped = if out.len() < limit { out.len() } else { limit }
  Ok(out[0..capped])
}

proc nested_code(fields: Map[Any]) -> Str {
  let error_value = fields.get("error") ?? null
  if let Ok(error_fields) = error_value.require(Map[Any]) {
    let code = str_of(error_fields.get("code") ?? null)
    return code unless code.is_empty()
    let error_text = str_of(error_fields.get("type") ?? null)
    return error_text unless error_text.is_empty()
  }
  let top = str_of(fields.get("code") ?? null)
  return top unless top.is_empty()
  str_of(error_value)
}

proc stream_stop_code(text: Str) -> Str {
  for line in text.split(separator: "\n") {
    let trimmed = line.trim()
    continue unless trimmed.starts_with("data:")
    let payload = trimmed.byte_slice(5).trim()
    continue if payload.is_empty() or payload == "[DONE]"
    guard let decoded = json.decode(payload) else { continue }
    guard let fields = decoded.require(Map[Any]) else { continue }
    let kind = str_of(fields.get("type") ?? null)
    if kind == "response.failed" or kind == "response.completed" or kind == "response.incomplete" {
      if let Ok(answer) = (fields.get("response") ?? null).require(Map[Any]) {
        if kind == "response.failed" or str_of(answer.get("status") ?? null) == "failed" {
          let code = nested_code(answer)
          return code unless code.is_empty()
        }
      }
    } else if kind == "error" {
      let code = nested_code(fields)
      return code unless code.is_empty()
    }
  }
  ""
}

proc record_stop_body(home: Path, status: Int, text: Str) {
  return when status == 200
  let code = auth.error_code(text)
  auth.record_stop_event(home, code, status)
}

proc stream_responses(conn: TcpConnection, home: Path, api_base: Str, body: Bytes, token: Str) {
  let headers = upstream_headers(token, true, "POST")
  let response = net.open({method: "POST", url: api_base + "/responses", headers: headers, body: body, redirects: 0, headers_timeout: 30s, body_idle_timeout: 300s})?
  let status = response.status
  let types = [h.value for h in response.headers if h.name.lower() == "content-type"]
  let content_type = response_content_type(types, true)
  if status != 200 {
    let detail = read_bounded(response, ERROR_BODY_LIMIT) ?? b""
    response.close()
    let text = detail.utf8() ?? ""
    record_stop_body(home, status, text)
    return reply(conn, status, content_type, bytes.from_text(text))
  }
  let head = f"HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
  if let Err(_) = conn.send(bytes.from_text(head)) { response.close(); return Ok(()) }
  var scan = ""
  var failed = false
  loop {
    match response.read(65536, timeout: 30s) {
      Ok(part) => {
        break when part == null
        continue when part.is_empty()
        if let Err(_) = send_chunk(conn, part) { failed = true; break }
        if scan.byte_len() < STREAM_SCAN_LIMIT {
          let remaining = STREAM_SCAN_LIMIT - scan.byte_len()
          let piece = if part.len() > remaining { part.slice(0, remaining) } else { part }
          scan += piece.decode_lossy()
        }
      }
      Err(.Timeout {..}) => { continue }
      Err(problem) => { response.close(); let _ = conn.close(); return Err(problem) }
    }
  }
  response.close()
  if failed {
    let _ = conn.close()
    return Ok(())
  }
  let code = stream_stop_code(scan)
  if !code.is_empty() { auth.record_stop_event(home, code, 200) }
  let _ = conn.send(bytes.from_text("0\r\n\r\n"))
  let _ = conn.close()
  Ok(())
}

proc handle(conn: TcpConnection, home: Path, key: Str, auth_base: Str, api_base: Str) {
  let head = read_request(conn)?
  if !authorized(head, key) {
    reply_json(conn, 401, error_body("unauthorized", "missing or invalid broker key"))
    return Ok(())
  }
  let path = if let q = head.target.find("?") { head.target[0..q] } else { head.target }
  if head.method == "POST" and path == "/v1/responses" {
    let model = model_of(head.body)
    if model.is_empty() {
      reply_json(conn, 400, error_body("invalid_request", "responses request has no model"))
      return Ok(())
    }
    let view = auth.catalog(home, auth_base, api_base, 30000, false)?
    if !auth.entitled(view, model) {
      reply_json(conn, 403, error_body("model_not_entitled", "model is not in the account entitlement catalog"))
      return Ok(())
    }
    let token = auth.access_token(home, auth_base)?
    return stream_responses(conn, home, api_base, head.body, token)
  }
  if head.method == "GET" and path == "/v1/models" {
    let token = auth.access_token(home, auth_base)?
    let forwarded = forward_models(api_base, token)?
    record_stop_body(home, forwarded.status, forwarded.body)
    reply(conn, forwarded.status, forwarded.content_type, bytes.from_text(forwarded.body))
    return Ok(())
  }
  reply_json(conn, 404, error_body("unsupported_route", "the subscription broker serves only POST /v1/responses and GET /v1/models"))
  Ok(())
}

## Serve the loopback broker until terminated; the key is written to --key-file.
export proc serve(home: Path, key_file: Path, port: Int, auth_base: Str, api_base: Str) -> Result[Unit, Error] {
  let fields = auth.read(home)?
  guard let found = fields else { fail "no subscription sign-in: run xfx subscription login first" }
  guard let account = auth.active_account(found) else { fail "no subscription sign-in: run xfx subscription login first" }
  let scopes: List[Any] = if let Ok(items) = (account.get("scopes") ?? null).require(List[Any]) { items } else { [] }
  var plan_usage = false
  for item in scopes {
    if let Ok(text) = item.require(Str) {
      if text == "chatgpt.tokens.use.direct" { plan_usage = true }
    }
  }
  fail "ChatGPT plan usage is not enabled for this sign-in" unless plan_usage
  let key = random.secure_bytes(32)?.hex()
  write_key_file(key_file, key)
  let listener = net.listen("127.0.0.1", port)?
  print f"xfx subscription broker listening on 127.0.0.1:{listener.port}"
  io.flush_stdout()
  loop {
    match listener.accept(timeout: 5m) {
      Ok(conn) => {
        match handle(conn, home, key, auth_base, api_base) {
          Ok(_) => ()
          Err(problem) => {
            let message = error_body("broker_error", problem.message)
            reply_json(conn, 502, message)
          }
        }
      }
      Err(.Timeout {..}) => { continue }
      Err(problem) => { return Err(problem) }
    }
  }
}
