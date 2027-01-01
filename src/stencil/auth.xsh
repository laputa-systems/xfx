##! Stencil sign-in state and OAuth helpers, trusted side only.

use bytes
use fs
use hash
use io
use json
use net
use random
use time

const MAX_FILE = 65536
const GROUP_OR_OTHER_WRITE = 0o022
## The Stencil OIDC issuer.
export const DEFAULT_AUTH_BASE = "https://auth.stencil.so"
## The Stencil Cloud inference origin.
export const DEFAULT_API_BASE = "https://cloud.stencil.so/v1"
## The public Stencil OAuth client id omp uses; PKCE is mandatory.
export const CLIENT_ID = "omp"
## Scopes the broker needs: identity plus offline refresh.
export const REQUESTED_SCOPE = "openid profile email offline_access"
const TOKEN_PATH = "/oauth/token"
const REFRESH_SKEW_MS = 300000
const UNUSABLE_REFRESH = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"]

## Token endpoint reply reduced to the fields stored and checked.
export type TokenReply = {access_token: Str, refresh_token: Str, token_type: Str, expires_in: Int, scope: Str, expires_at: Int}

## Options shared by the trusted-side stencil commands.
export type Options = {home: Path, action: Str, json: Bool, key_file: Str?, port: Int, auth_base: Str, api_base: Str, callback_timeout_ms: Int}

type FormPair = {name: Str, value: Str}
type Pkce = {verifier: Str, challenge: Str}
type HttpResult = {status: Int, body: Str}

proc text_of(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc int_of(value: Any) -> Int? {
  if let Ok(found) = value.require(Int) { found } else { null }
}

proc map_of(value: Any) -> Map[Any] {
  if let Ok(found) = value.require(Map[Any]) { found } else { {} }
}

proc list_of(value: Any) -> List[Any] {
  if let Ok(items) = value.require(List[Any]) { items } else { [] }
}

proc scopes_of(value: Any) -> List[Str] {
  collect {
    for item in list_of(value) {
      if let Ok(text) = item.require(Str) { yield text }
    }
  }
}

proc int_text(text: Str) -> Result[Int, Error] {
  fail "expected a non-negative integer" unless rx"^[0-9]{1,6}$".matches(text)
  let value = json.decode(text)?.require(Int)?
  Ok(value)
}

proc endpoint_base(value: Str) -> Result[Str, Error] {
  var trimmed = value
  while trimmed.ends_with("/") { trimmed = trimmed.byte_slice(0, length: trimmed.byte_len() - 1) }
  return Ok(trimmed) when rx"^https://auth\.stencil\.so$".matches(trimmed) or rx"^https://cloud\.stencil\.so/v1$".matches(trimmed)
  return Ok(trimmed) when rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}$".matches(trimmed) or rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(trimmed)
  fail "stencil endpoint must be the public Stencil host or a loopback fixture base"
}

## Parse the stencil options into one typed record.
export proc options(home: Path, words: List[Str]) -> Result[Options, Error] {
  fail "missing stencil command" if words.is_empty()
  let action = words[0]
  fail "unknown stencil command" unless action in ["status", "logout", "login", "models", "broker"]
  var json_mode = false
  var key_file = null
  var port = 0
  var auth_base = DEFAULT_AUTH_BASE
  var api_base = DEFAULT_API_BASE
  var callback_timeout_ms = 300000
  var i = 1
  while i < words.len() {
    let flag = words[i]
    i += 1
    if flag == "--json" {
      fail "only status and models take --json" unless action == "status" or action == "models"
      json_mode = true
      continue
    }
    guard flag in ["--key-file", "--port", "--auth-base", "--api-base", "--callback-timeout"] else { fail f"unknown stencil option: {flag}" }
    fail f"missing value for {flag}" unless i < words.len()
    let value = words[i]
    i += 1
    if flag == "--key-file" {
      key_file = value
    } else if flag == "--port" {
      port = int_text(value)?
    } else if flag == "--auth-base" {
      auth_base = endpoint_base(value)?
    } else if flag == "--api-base" {
      api_base = endpoint_base(value)?
    } else {
      callback_timeout_ms = int_text(value)?
    }
  }
  fail "stencil broker requires --key-file" when action == "broker" and key_file == null
  Ok(Options(home:, action:, json: json_mode, key_file:, port:, auth_base:, api_base:, callback_timeout_ms:))
}

## Directory holding the credential record.
export proc state_dir(home: Path) -> Path {
  home / "stencil"
}

## Read the credential record; null when no sign-in exists yet.
export proc read(home: Path) -> Result[Map[Any]?, Error> {
  let dir = state_dir(home)
  let info = dir.metadata() ?? { |_| return Ok(null) }
  fail "stencil state path is not a directory" unless info.kind == "dir"
  fail "stencil state directory is writable by group or others" when info.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let root = fs.open_root(dir)?
  let present = root.exists(p"credentials.json", follow_symlinks: false) ?? { |_| return Err(error.failure("unreadable credentials")) }
  return Ok(null) unless present
  let snapshot = root.read_regular(p"credentials.json", max_bytes: MAX_FILE) ?? { |_| return Err(error.failure("unreadable credentials")) }
  fail "credentials file is writable by group or others" when snapshot.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let text = snapshot.data.utf8() ?? { |_| return Err(error.failure("credentials file is not UTF-8")) }
  let decoded = json.decode(text) ?? { |_| return Err(error.failure("credentials file is not JSON")) }
  let fields = decoded.require(Map[Any]) ?? { |_| return Err(error.failure("credentials file is not an object")) }
  let version = (fields.get("v") ?? null).require(Int) ?? { |_| return Err(error.failure("credentials file has no version")) }
  fail "unsupported credentials version" unless version == 1
  Ok(fields)
}

proc write_fields(home: Path, fields: Map[Any]) {
  home.mkdir() ?? { |problem| return Err(problem) }
  let root = fs.open_root(home)?
  root.mkdir(p"stencil", mode: 0o700, parents: true) ?? { |problem| return Err(problem) }
  let info = state_dir(home).metadata() ?? { |_| return Err(error.failure("stencil state directory unavailable")) }
  fail "stencil state path is not a directory" unless info.kind == "dir"
  fail "stencil state directory is writable by group or others" when info.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let text = json.encode(fields) ?? { |_| return Err(error.failure("credentials cannot be encoded")) }
  root.write_atomic(p"stencil/credentials.json", text, mode: 0o600, replace: "regular_or_absent") ?? { |problem| return Err(problem) }
  Ok(())
}

proc tokens_of(fields: Map[Any]) -> Map[Any] {
  map_of(fields.get("tokens") ?? null)
}

## Redacted status of the stored credential; never includes tokens.
export proc status(home: Path) -> Result[Map[Any], Error> {
  let fields = read(home)?
  guard let found = fields else { return Ok({configured: false, account: null}) }
  let tokens = tokens_of(found)
  let expires_at = int_of(tokens.get("expires_at") ?? null)
  return Ok({configured: false, account: null}) when (tokens.get("access_token")?.require(Str) ?? "") == "" and (tokens.get("refresh_token")?.require(Str) ?? "") == ""
  Ok({
    configured: true,
    account: {
      email: text_of(found.get("email") ?? null),
      subject: text_of(found.get("subject") ?? null),
      client_id: text_of(found.get("client_id") ?? null),
      issuer: text_of(found.get("issuer") ?? null),
    },
    scopes: scopes_of(found.get("scopes") ?? null),
    expires_at: expires_at,
    expired: expires_at == null or expires_at <= time.now(),
  })
}

proc replace_tokens(home: Path, reply: TokenReply) -> Result[Unit, Error] {
  let fields = read(home)?
  guard let found = fields else { fail "no stencil sign-in" }
  var next = found
  next["tokens"] = {access_token: reply.access_token, refresh_token: reply.refresh_token, token_type: reply.token_type, expires_at: reply.expires_at}
  write_fields(home, next)
  Ok(())
}

## Current access token, refreshed under a lock when near expiry.
export proc access_token(home: Path, auth_base: Str) -> Result[Str, Error] {
  let fields = read(home)?
  guard let found = fields else { fail "no stencil sign-in" }
  let tokens = tokens_of(found)
  let access = tokens.get("access_token")?.require(Str) ?? ""
  let expires_at = tokens.get("expires_at")?.require(Int) ?? 0
  return Ok(access) when !access.is_empty() and expires_at - time.now() >= REFRESH_SKEW_MS
  let refresh = tokens.get("refresh_token")?.require(Str) ?? ""
  fail "stencil refresh token unavailable" if refresh.is_empty()
  let dir = state_dir(home)
  let root = fs.open_root(home)?
  root.mkdir(p"stencil", mode: 0o700, parents: true)?
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let reloaded = read(home)?
  guard let latest = reloaded else { fail "no stencil sign-in" }
  let latest_tokens = tokens_of(latest)
  let latest_access = latest_tokens.get("access_token")?.require(Str) ?? ""
  let latest_expires = latest_tokens.get("expires_at")?.require(Int) ?? 0
  return Ok(latest_access) when !latest_access.is_empty() and latest_expires - time.now() >= REFRESH_SKEW_MS
  let attempt = refresh_tokens(auth_base, latest, 30000, time.now())
  if let Err(problem) = attempt {
    for code in UNUSABLE_REFRESH {
      if code in problem.message {
        let _ = clear_tokens(home)
        break
      }
    }
    return Err(problem)
  }
  let fresh = attempt?
  replace_tokens(home, fresh)
  Ok(fresh.access_token)
}

## Clear the stored tokens; the account record stays so a re-login keeps its identity.
export proc clear_tokens(home: Path) -> Result[Unit, Error] {
  let fields = read(home)?
  guard let found = fields else { return Ok(()) }
  var next = found
  next["tokens"] = {access_token: "", refresh_token: "", token_type: "Bearer", expires_at: 0}
  write_fields(home, next)
  Ok(())
}

## Clear the stored account and tokens.
export proc logout(home: Path) -> Result[Bool, Error] {
  let fields = read(home)?
  guard let found = fields else { return Ok(false) }
  guard (tokens_of(found).get("access_token")?.require(Str) ?? "") != "" else { return Ok(false) }
  let dir = state_dir(home)
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let latest = read(home)?
  guard let current = latest else { return Ok(false) }
  var next = current
  next["tokens"] = {access_token: "", refresh_token: "", token_type: "Bearer", expires_at: 0}
  write_fields(home, next)
  Ok(true)
}

## The authenticated model roster, filtered to models this account may call.
export proc models(home: Path, auth_base: Str, api_base: Str) -> Result[List[Any], Error> {
  let token = access_token(home, auth_base)?
  let headers = [{name: "Authorization", value: "Bearer " + token}, {name: "Accept", value: "application/json"}]
  let response = net.request({method: "GET", url: api_base + "/models", headers: headers, body: b"", redirects: 0, timeout: 30s, max_body_bytes: 262144})?
  fail f"stencil discovery rejected ({response.status})" unless response.status == 200
  let decoded = json.decode(response.body.utf8() ?? "") ?? { |_| fail "model roster is not JSON" }
  let fields = decoded.require(Map[Any]) ?? { |_| fail "model roster is not an object" }
  let data = (fields.get("data") ?? null).require(List[Any]) ?? { |_| fail "model roster has no data" }
  collect {
    for item in data {
      guard let row = item.require(Map[Any]) else { continue }
      guard let id = text_of(row.get("id") ?? null) else { continue }
      guard let available = (row.get("available") ?? null).require(Bool) else { continue }
      yield {id: id, available: available, pool_tier: text_of(row.get("poolTier") ?? null) ?? "", context_window: int_of(row.get("contextWindow") ?? null)}
    }
  }
}

proc hex_digits() -> List[Str] {
  ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
}

proc percent_encode(text: Str) -> Str {
  let digits = hex_digits()
  let out = collect {
    for index in range(text.count_chars()) {
      let ch = text[index..index + 1]
      if rx"^[A-Za-z0-9._~-]$".matches(ch) {
        yield ch
      } else {
        let code = bytes.from_text(ch).byte_at(0) ?? 0
        yield "%" + digits[code / 16] + digits[code % 16]
      }
    }
  }
  out.join("")
}

proc hex_value(code: Int) -> Int {
  return code - 48 when code >= 48 and code <= 57
  return code - 55 when code >= 65 and code <= 70
  return code - 87 when code >= 97 and code <= 102
  -1
}

proc percent_decode(text: Str) -> Str {
  let raw = bytes.from_text(text.replace("+", with: " "))
  let out = collect {
    var i = 0
    while i < raw.len() {
      let byte = raw.byte_at(i) ?? 0
      if byte == 37 and i + 2 < raw.len() {
        let high = hex_value(raw.byte_at(i + 1) ?? -1)
        let low = hex_value(raw.byte_at(i + 2) ?? -1)
        if high >= 0 and low >= 0 {
          yield high * 16 + low
          i += 3
          continue
        }
      }
      yield byte
      i += 1
    }
  }
  bytes.from_ints(out)?.utf8() ?? text
}

## Split a form- or query-encoded string into decoded pairs.
export proc decode_pairs(text: Str) -> List[FormPair] {
  collect {
    for part in text.split(separator: "&") {
      continue when part.is_empty()
      let sep = part.find("=")
      let raw_name = if let found = sep { part[0..found] } else { part }
      let raw_value = if let found = sep { part[found + 1..] } else { "" }
      yield {name: percent_decode(raw_name), value: percent_decode(raw_value)}
    }
  }
}

## Encode pairs for a query string or form body.
export proc encode_pairs(pairs: List[FormPair]) -> Str {
  let parts = [f"{percent_encode(pair.name)}={percent_encode(pair.value)}" for pair in pairs]
  parts.join("&")
}

proc post_form(url: Str, pairs: List[FormPair], timeout_ms: Int) -> Result[HttpResult, Error] {
  let body = encode_pairs(pairs)
  let headers = [{name: "Content-Type", value: "application/x-www-form-urlencoded"}, {name: "Accept", value: "application/json"}]
  let response = net.request({method: "POST", url: url, headers: headers, body: bytes.from_text(body), redirects: 0, timeout: time.millis(timeout_ms), max_body_bytes: 65536})?
  Ok({status: response.status, body: response.body.utf8() ?? ""})
}

proc error_code(text: Str) -> Str {
  if let Ok(decoded) = json.decode(text) {
    if let Ok(fields) = decoded.require(Map[Any]) {
      if let Ok(error) = fields.get("error") {
        if let Ok(error_fields) = error.require(Map[Any]) {
          if let Ok(code) = error_fields.get("code")?.require(Str) { return code }
        }
        if let Ok(code) = error.require(Str) { return code }
      }
    }
  }
  ""
}

## Parse a token endpoint success body.
export proc parse_token_reply(body: Str, expires_base_ms: Int) -> Result[TokenReply, Error] {
  let decoded = json.decode(body) ?? { |_| fail "token response is not JSON" }
  let fields = decoded.require(Map[Any]) ?? { |_| fail "token response is not an object" }
  guard let access = text_of(fields.get("access_token") ?? null) else { fail "token response has no access token" }
  let refresh = text_of(fields.get("refresh_token") ?? null) ?? ""
  let token_type = text_of(fields.get("token_type") ?? null) ?? "Bearer"
  guard let expires_in = int_of(fields.get("expires_in") ?? null) else { fail "token response has no expiry" }
  fail "token response expiry out of range" when expires_in <= 0 or expires_in > 86400
  let scope = text_of(fields.get("scope") ?? null) ?? ""
  let expires_at = expires_base_ms + expires_in * 1000
  Ok(TokenReply(access_token: access, refresh_token: refresh, token_type:, expires_in:, scope:, expires_at:))
}

proc exchange_code(auth_base: Str, code: Str, verifier: Str, redirect_uri: Str, timeout_ms: Int, now_ms: Int) -> Result[TokenReply, Error] {
  let pairs = [
    {name: "grant_type", value: "authorization_code"},
    {name: "client_id", value: CLIENT_ID},
    {name: "code", value: code},
    {name: "code_verifier", value: verifier},
    {name: "redirect_uri", value: redirect_uri},
  ]
  let reply = post_form(auth_base + TOKEN_PATH, pairs, timeout_ms)?
  let code_text = error_code(reply.body)
  fail f"token exchange rejected ({reply.status}): {code_text}" unless reply.status == 200
  parse_token_reply(reply.body, now_ms)
}

proc refresh_tokens(auth_base: Str, fields: Map[Any], timeout_ms: Int, now_ms: Int) -> Result[TokenReply, Error] {
  let tokens = tokens_of(fields)
  let refresh = text_of(tokens.get("refresh_token") ?? null) ?? ""
  fail "no refresh token stored" if refresh.is_empty()
  let pairs = [
    {name: "grant_type", value: "refresh_token"},
    {name: "client_id", value: CLIENT_ID},
    {name: "refresh_token", value: refresh},
  ]
  let reply = post_form(auth_base + TOKEN_PATH, pairs, timeout_ms)?
  let code_text = error_code(reply.body)
  fail f"token refresh rejected ({reply.status}): {code_text}" unless reply.status == 200
  let parsed = parse_token_reply(reply.body, now_ms)?
  fail "refresh response omitted the replacement refresh token" if parsed.refresh_token.is_empty()
  Ok(parsed)
}

proc base64url(data: Bytes) -> Str {
  var text = data.base64().replace("+", with: "-").replace("/", with: "_")
  while text.ends_with("=") { text = text.byte_slice(0, length: text.byte_len() - 1) }
  text
}

## PKCE verifier and S256 challenge for one authorization attempt.
export proc pkce_pair() -> Result[Pkce, Error] {
  let verifier = base64url(random.secure_bytes(32)?)
  let digest = hash.sha256(bytes.from_text(verifier)).hex()
  let raw = collect {
    var i = 0
    while i < digest.count_chars() {
      yield hex_value(digest.byte_at(i) ?? -1) * 16 + hex_value(digest.byte_at(i + 1) ?? -1)
      i += 2
    }
  }
  let challenge = base64url(bytes.from_ints(raw)?)
  Ok(Pkce(verifier:, challenge:))
}

## Fresh random OAuth state value.
export proc fresh_state() -> Result[Str, Error] {
  Ok(base64url(random.secure_bytes(24)?))
}

## Build the authorize URL for the public client.
export proc authorize_url(auth_base: Str, redirect_uri: Str, state: Str, challenge: Str) -> Str {
  let pairs = [
    {name: "client_id", value: CLIENT_ID},
    {name: "response_type", value: "code"},
    {name: "redirect_uri", value: redirect_uri},
    {name: "scope", value: REQUESTED_SCOPE},
    {name: "state", value: state},
    {name: "code_challenge_method", value: "S256"},
    {name: "code_challenge", value: challenge},
  ]
  auth_base + "/oauth/authorize?" + encode_pairs(pairs)
}

proc fetch_userinfo(auth_base: Str, token: Str) -> Result[Map[Any], Error> {
  let response = net.request({method: "GET", url: auth_base + "/oauth/userinfo", headers: [{name: "Authorization", value: "Bearer " + token}, {name: "Accept", value: "application/json"}], body: b"", redirects: 0, timeout: 30s, max_body_bytes: 65536})?
  fail f"userinfo rejected ({response.status})" unless response.status == 200
  let decoded = json.decode(response.body.utf8() ?? "") ?? { |_| fail "userinfo is not JSON" }
  decoded.require(Map[Any]) ?? { |_| fail "userinfo is not an object" }
}

type Callback = {target: Str, query: List[FormPair]}

proc read_callback(conn: TcpConnection, timeout_ms: Int) -> Result[Callback, Error] {
  var raw = b""
  let deadline = time.now() + timeout_ms
  while net.parse_request_head(raw)? == null {
    let remaining = deadline - time.now()
    fail "callback timed out" when remaining <= 0
    let part = conn.recv(8192, timeout: time.millis(remaining))?
    fail "callback closed before a request arrived" if part.is_empty()
    raw = bytes.concat([raw, part])
    fail "callback request too large" if raw.len() > 16384
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing callback request" }
  let target = head.target
  let q = target.find("?")
  let query_text = if let found = q { target[found + 1..] } else { "" }
  Ok({target: target, query: decode_pairs(query_text)})
}

## One authorization attempt in progress.
export type LoginStart = {url: Str, state: Str, verifier: Str, redirect_uri: Str, auth_base: Str, listener: TcpListener, port: Int}

## Start a Stencil authorization attempt: PKCE values and a loopback callback listener.
export proc begin_login(home: Path, auth_base: Str, port: Int) -> Result[LoginStart, Error] {
  let pkce = pkce_pair()?
  let state_value = fresh_state()?
  let listener = net.listen("127.0.0.1", port)?
  let callback_port = listener.port
  let redirect_uri = f"http://127.0.0.1:{callback_port}/callback"
  let url = authorize_url(auth_base, redirect_uri, state_value, pkce.challenge)
  Ok(LoginStart(url:, state: state_value, verifier: pkce.verifier, redirect_uri:, auth_base:, listener:, port: callback_port))
}

## Complete an authorization attempt from its loopback callback and store the credentials.
export proc finish_login(home: Path, start: LoginStart, timeout_ms: Int) -> Result[Map[Any], Error> {
  let conn = start.listener.accept(timeout: time.millis(timeout_ms))?
  let callback = read_callback(conn, timeout_ms)?
  let path = if let q = callback.target.find("?") { callback.target[0..q] } else { callback.target }
  var declined = ""
  var code = ""
  var returned_state = ""
  for pair in callback.query {
    if pair.name == "error" { declined = pair.value }
    if pair.name == "code" { code = pair.value }
    if pair.name == "state" { returned_state = pair.value }
  }
  fail "not a callback request" unless path == "/callback"
  fail f"sign-in declined: {declined}" if declined == "access_denied"
  fail f"sign-in failed: {declined}" if !declined.is_empty()
  fail "callback state mismatch" unless returned_state == start.state
  fail "callback omitted the authorization code" if code.is_empty()
  let reply = exchange_code(start.auth_base, code, start.verifier, start.redirect_uri, 30000, time.now())?
  let identity = fetch_userinfo(start.auth_base, reply.access_token)?
  let scopes = collect {
    for piece in reply.scope.split(separator: " ") {
      yield piece when !piece.is_empty()
    }
  }
  home.mkdir()?
  let dir = state_dir(home)
  let root = fs.open_root(home)?
  root.mkdir(p"stencil", mode: 0o700, parents: true)?
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  var next: Map[Any] = {v: 1, issuer: start.auth_base, subject: text_of(identity.get("sub") ?? null) ?? "", email: text_of(identity.get("email") ?? null) ?? "", client_id: CLIENT_ID, scopes: scopes, tokens: {access_token: reply.access_token, refresh_token: reply.refresh_token, token_type: reply.token_type, expires_at: reply.expires_at}}
  write_fields(home, next)
  let html = "<html><body><p>Signed in. You can close this window.</p></body></html>"
  let _ = conn.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {html.byte_len()}\r\nConnection: close\r\n\r\n"))
  let _ = conn.send(bytes.from_text(html))
  let _ = conn.close()
  Ok({subject: text_of(identity.get("sub") ?? null) ?? "", email: text_of(identity.get("email") ?? null) ?? "", client_id: CLIENT_ID})
}

## Interactive Stencil sign-in: print the authorize URL, accept the loopback callback, store tokens.
export proc login(home: Path, auth_base: Str, port: Int, timeout_ms: Int) -> Result[Map[Any], Error> {
  let start = begin_login(home, auth_base, port)?
  print "Open this URL in a browser to sign in:"
  print $start.url
  io.flush_stdout()
  finish_login(home, start, timeout_ms)
}
