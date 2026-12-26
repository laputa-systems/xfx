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
const REFRESH_SKEW_MS = 120000
const UNUSABLE_REFRESH = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"]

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

## Current access token, refreshed under a lock when near expiry.
export proc access_token(home: Path, auth_base: Str) -> Result[Str, Error] {
  let fields = auth.read(home)?
  guard let found = fields else { fail "no subscription sign-in" }
  guard let account = auth.active_account(found) else { fail "no subscription sign-in" }
  let tokens = auth.tokens_of(account)
  let access = tokens.get("access_token")?.require(Str) ?? ""
  let expires_at = tokens.get("expires_at")?.require(Int) ?? 0
  let refresh = tokens.get("refresh_token")?.require(Str) ?? ""
  return Ok(access) when !access.is_empty() and expires_at - time.now() >= REFRESH_SKEW_MS
  fail "subscription refresh token unavailable" if refresh.is_empty()
  let dir = auth.state_dir(home)
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let reloaded = auth.read(home)?
  guard let latest = reloaded else { fail "no subscription sign-in" }
  guard let current = auth.active_account(latest) else { fail "no subscription sign-in" }
  let latest_tokens = auth.tokens_of(current)
  let latest_access = latest_tokens.get("access_token")?.require(Str) ?? ""
  let latest_expires = latest_tokens.get("expires_at")?.require(Int) ?? 0
  return Ok(latest_access) when !latest_access.is_empty() and latest_expires - time.now() >= REFRESH_SKEW_MS
  let attempt = auth.refresh_tokens(auth_base, current, 30000, time.now())
  if let Err(problem) = attempt {
    for code in UNUSABLE_REFRESH {
      if code in problem.message {
        let _ = auth.clear_tokens(home)
        break
      }
    }
    return Err(problem)
  }
  let fresh = attempt?
  auth.save_tokens(home, fresh)
  Ok(fresh.access_token)
}

proc forward(api_base: Str, method: Str, path: Str, body: Bytes, token: Str, streaming: Bool) -> Result[BrokerReply, Error] {
  let url = api_base + path
  var headers = [{name: "Authorization", value: "Bearer " + token}, {name: "Accept", value: if streaming { "text/event-stream" } else { "application/json" }}]
  if method == "POST" { headers += [{name: "Content-Type", value: "application/json"}] }
  let response = net.request({method: method, url: url, headers: headers, body: body, redirects: 0, timeout: 120s, max_body_bytes: MAX_RESPONSE})?
  let types = [h.value for h in response.headers if h.name.lower() == "content-type"]
  let content_type = if types.is_empty() { if streaming { "text/event-stream" } else { "application/json" } } else { types[0].split(";")[0].trim() }
  Ok({status: response.status, content_type: content_type, body: response.body.utf8() ?? ""})
}

proc handle(conn: TcpConnection, home: Path, key: Str, auth_base: Str, api_base: Str) {
  let head = read_request(conn)?
  if !authorized(head, key) {
    reply_json(conn, 401, error_body("unauthorized", "missing or invalid broker key"))
    return Ok(())
  }
  let path = if let q = head.target.find("?") { head.target[0..q] } else { head.target }
  if head.method == "POST" and path == "/v1/responses" {
    let token = access_token(home, auth_base)?
    let forwarded = forward(api_base, "POST", "/responses", head.body, token, true)?
    reply(conn, forwarded.status, forwarded.content_type, bytes.from_text(forwarded.body))
    return Ok(())
  }
  if head.method == "GET" and path == "/v1/models" {
    let token = access_token(home, auth_base)?
    let forwarded = forward(api_base, "GET", "/models", b"", token, false)?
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
