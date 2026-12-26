##! Sign in with ChatGPT credential state and OAuth helpers, trusted side only.

use bytes
use fs
use hash
use io
use json
use net
use random
use subscription.entitlement
use subscription.rs256
use time

const MAX_FILE = 65536
const GROUP_OR_OTHER_WRITE = 0o022
const DEFAULT_AUTH_BASE = "https://auth.openai.com"
const DEFAULT_API_BASE = "https://api.openai.com/v1"
## Scope required before ChatGPT plan usage can serve inference.
export const PLAN_SCOPE = "chatgpt.tokens.use.direct"
const REGISTRATION_CLIENT = "dynamic_agent_client"
const AGENT_NAME = "XFX"
const AUTHORIZE_PATH = "/api/accounts/authorize"
const TOKEN_PATH = "/api/accounts/oauth/token"
const RESOURCE = "https://api.openai.com/v1"
const REQUESTED_SCOPE = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
const REFRESH_SKEW_MS = 120000
const CATALOG_TTL_MS = 900000
const UNUSABLE_REFRESH = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused"]
const KNOWN_STOPS = [
  ["subscription_sharing_usage_limit_exceeded", "plan_limit"],
  ["subscription_sharing_user_not_eligible", "ineligible"],
  ["subscription_sharing_usage_unavailable", "usage_unavailable"],
  ["subscription_sharing_user_unavailable", "user_unavailable"],
  ["subscription_sharing_unsupported_capability", "unsupported_capability"],
  ["subscription_sharing_route_not_supported", "route_not_supported"],
  ["subscription_sharing_invalid_user", "invalid_credential"],
  ["chatpass_v2_scope_not_authorized", "scope_denied"],
  ["chatpass_v2_invalid_authorization_context", "scope_denied"],
]

## Validated ID-token claims.
export type Identity = {issuer: Str, subject: Str, email: Str?, audience: Str, exp: Int}

## Token endpoint reply reduced to the fields stored and checked.
export type TokenReply = {access_token: Str, refresh_token: Str, id_token: Str, token_type: Str, expires_in: Int, earliest_refresh_at: Int?, scope: Str, expires_at: Int}

## Options shared by the trusted-side subscription commands.
export type Options = {home: Path, action: Str, json: Bool, refresh: Bool, key_file: Str?, port: Int, auth_base: Str, api_base: Str, callback_timeout_ms: Int}

type FormPair = {name: Str, value: Str}
type Pkce = {verifier: Str, challenge: Str}
type HttpResult = {status: Int, body: Str}

proc text_of(value: Any) -> Str? {
  if let Ok(found) = value.require(Str) { found } else { null }
}

proc int_of(value: Any) -> Int? {
  if let Ok(found) = value.require(Int) { found } else { null }
}

proc list_of(value: Any) -> List[Any] {
  if let Ok(items) = value.require(List[Any]) { items } else { [] }
}

proc map_of(value: Any) -> Map[Any] {
  if let Ok(found) = value.require(Map[Any]) { found } else { {} }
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
  return Ok(trimmed) when rx"^https://auth\.openai\.com$".matches(trimmed) or rx"^https://api\.openai\.com/v1$".matches(trimmed)
  return Ok(trimmed) when rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}$".matches(trimmed) or rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(trimmed)
  fail "subscription endpoint must be the public OpenAI host or a loopback fixture base"
}

## Parse the subscription options into one typed record.
export proc options(home: Path, words: List[Str]) -> Result[Options, Error] {
  fail "missing subscription command" if words.is_empty()
  let action = words[0]
  fail "unknown subscription command" unless action in ["status", "logout", "login", "models", "broker"]
  var json_mode = false
  var refresh = false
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
    if flag == "--refresh" {
      fail "only models takes --refresh" unless action == "models"
      refresh = true
      continue
    }
    guard flag in ["--key-file", "--port", "--auth-base", "--api-base", "--callback-timeout"] else { fail f"unknown subscription option: {flag}" }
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
  fail "subscription broker requires --key-file" when action == "broker" and key_file == null
  Ok(Options(home:, action:, json: json_mode, refresh:, key_file:, port:, auth_base:, api_base:, callback_timeout_ms:))
}

## Directory holding credentials, the host id and refresh locks.
export proc state_dir(home: Path) -> Path {
  home / "subscription"
}

## Stable opaque host identity persisted before the first sign-in.
export proc host_id(home: Path, create: Bool) -> Result[Str?, Error] {
  let fields = read_fields(home)?
  if let found = fields {
    let existing = text_of(found.get("host_id") ?? null)
    if existing != null and rx"^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$".matches(existing) {
      return Ok(existing)
    }
  }
  return Ok(null) unless create
  let generated = new_host_id()?
  var next: Map[Any] = {}
  if let found = fields { next = found } else { next["v"] = 1; next["accounts"] = []; next["active"] = 0 }
  next["host_id"] = generated
  write_fields(home, next)
  Ok(generated)
}

proc new_host_id() -> Result[Str, Error] {
  let raw = random.secure_bytes(16)?.hex()
  Ok("urn:uuid:" + raw[0..8] + "-" + raw[8..12] + "-4" + raw[13..16] + "-a" + raw[17..20] + "-" + raw[20..32])
}

## Read the credential record; null when no sign-in exists yet.
export proc read(home: Path) -> Result[Map[Any]?, Error] {
  read_fields(home)
}

proc read_fields(home: Path) -> Result[Map[Any]?, Error] {
  let dir = state_dir(home)
  let info = dir.metadata() ?? { |_| return Ok(null) }
  fail "subscription state path is not a directory" unless info.kind == "dir"
  fail "subscription state directory is writable by group or others" when info.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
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
  root.mkdir(p"subscription", mode: 0o700, parents: true) ?? { |problem| return Err(problem) }
  let info = state_dir(home).metadata() ?? { |_| return Err(error.failure("subscription state directory unavailable")) }
  fail "subscription state path is not a directory" unless info.kind == "dir"
  fail "subscription state directory is writable by group or others" when info.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let text = json.encode(fields) ?? { |_| return Err(error.failure("credentials cannot be encoded")) }
  root.write_atomic(p"subscription/credentials.json", text, mode: 0o600, replace: "regular_or_absent") ?? { |problem| return Err(problem) }
  Ok(())
}

## Account list of a credential record.
export proc accounts(fields: Map[Any]) -> List[Any] {
  list_of(fields.get("accounts") ?? null)
}

## The active account record, or null when signed out.
export proc active_account(fields: Map[Any]) -> Map[Any]? {
  let items = accounts(fields)
  let index = int_of(fields.get("active") ?? null) ?? 0
  return null when index < 0 or index >= items.len()
  if let Ok(found) = items[index].require(Map[Any]) { found } else { null }
}

## Tokens of one account record.
export proc tokens_of(account: Map[Any]) -> Map[Any] {
  map_of(account.get("tokens") ?? null)
}

## Redacted status of the stored credential; never includes tokens.
export proc status(home: Path) -> Result[Map[Any], Error] {
  let fields = read(home)?
  guard let found = fields else {
    return Ok({configured: false, host_id: null, account: null, plan_usage: false, entitlement: entitlement_summary(null, time.now()), limits: {known: false, last_event: null}})
  }
  let host = text_of(found.get("host_id") ?? null)
  guard let account = active_account(found) else {
    return Ok({configured: false, host_id: host, account: null, plan_usage: false, entitlement: entitlement_summary(found, time.now()), limits: {known: false, last_event: null}})
  }
  let scopes = scopes_of(account.get("scopes") ?? null)
  let tokens = tokens_of(account)
  let expires_at = int_of(tokens.get("expires_at") ?? null)
  let expired = expires_at == null or expires_at <= time.now()
  Ok({
    configured: true,
    host_id: host,
    account: {
      subject: text_of(account.get("subject") ?? null),
      email: text_of(account.get("email") ?? null),
      client_id: text_of(account.get("client_id") ?? null),
      issuer: text_of(account.get("issuer") ?? null),
    },
    scopes: scopes,
    plan_usage: PLAN_SCOPE in scopes,
    expires_at: expires_at,
    expired: expired,
    entitlement: entitlement_summary(found, time.now()),
    limits: {known: false, last_event: last_stop_of(found)},
  })
}

type CatalogEntry = {subject: Str, client_id: Str, fetched_at: Int, expires_at: Int, models: List[Any]}

proc cache_of(fields: Map[Any], account: Map[Any]) -> CatalogEntry? {
  if let Ok(cache) = (fields.get("entitlement") ?? null).require(Map[Any]) {
    let subject = text_of(cache.get("subject") ?? null) ?? ""
    let client_id = text_of(cache.get("client_id") ?? null) ?? ""
    return null when subject.is_empty() or client_id.is_empty()
    if subject != (text_of(account.get("subject") ?? null) ?? "") or client_id != (text_of(account.get("client_id") ?? null) ?? "") {
      return null
    }
    if let fetched = int_of(cache.get("fetched_at") ?? null) {
      if let expires = int_of(cache.get("expires_at") ?? null) {
        if let Ok(raw) = (cache.get("models") ?? null).require(List[Any]) {
          return CatalogEntry(subject:, client_id:, fetched_at: fetched, expires_at: expires, models: raw)
        }
      }
    }
  }
  null
}

proc entitlement_summary(fields: Map[Any]?, now_ms: Int) -> Map[Any] {
  guard let found = fields else { return {cached: false, fetched_at: null, expires_at: null, expired: true, model_count: null} }
  guard let account = active_account(found) else { return {cached: false, fetched_at: null, expires_at: null, expired: true, model_count: null} }
  guard let entry = cache_of(found, account) else { return {cached: false, fetched_at: null, expires_at: null, expired: true, model_count: null} }
  {cached: true, fetched_at: entry.fetched_at, expires_at: entry.expires_at, expired: entry.expires_at <= now_ms, model_count: entry.models.len()}
}

proc last_stop_of(fields: Map[Any]) -> Map[Any]? {
  if let Ok(stop) = (fields.get("last_stop") ?? null).require(Map[Any]) {
    if let code = text_of(stop.get("code") ?? null) {
      if let kind = text_of(stop.get("kind") ?? null) {
        if let http_status = int_of(stop.get("status") ?? null) {
          if let timestamp = int_of(stop.get("timestamp") ?? null) {
            let found_stop: Map[Any] = {code: code, kind: kind, status: http_status, timestamp: timestamp}
            return found_stop
          }
        }
      }
    }
  }
  null
}

## Kind of a documented ChatGPT plan stop code; "" when the code is not one.
export proc stop_kind(code: Str) -> Str {
  for pair in KNOWN_STOPS {
    return pair[1] when pair[0] == code
  }
  ""
}

## Record the last documented plan stop observed by the trusted side.
export proc record_stop_event(home: Path, code: Str, status: Int) {
  let kind = stop_kind(code)
  return when kind.is_empty()
  let dir = state_dir(home)
  return when !(dir.exists() ?? { |_| false })
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let fields = read(home)?
  guard let existing = fields else { return }
  var next = existing
  let stop: Map[Any] = {code: code, kind: kind, status: status, timestamp: time.now()}
  next["last_stop"] = stop
  write_fields(home, next)
}

## Current access token, refreshed under a lock when near expiry.
export proc access_token(home: Path, auth_base: Str) -> Result[Str, Error] {
  let fields = read(home)?
  guard let found = fields else { fail "no subscription sign-in" }
  guard let account = active_account(found) else { fail "no subscription sign-in" }
  let tokens = tokens_of(account)
  let access = tokens.get("access_token")?.require(Str) ?? ""
  let expires_at = tokens.get("expires_at")?.require(Int) ?? 0
  let refresh = tokens.get("refresh_token")?.require(Str) ?? ""
  return Ok(access) when !access.is_empty() and expires_at - time.now() >= REFRESH_SKEW_MS
  fail "subscription refresh token unavailable" if refresh.is_empty()
  let dir = state_dir(home)
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let reloaded = read(home)?
  guard let latest = reloaded else { fail "no subscription sign-in" }
  guard let current = active_account(latest) else { fail "no subscription sign-in" }
  let latest_tokens = tokens_of(current)
  let latest_access = latest_tokens.get("access_token")?.require(Str) ?? ""
  let latest_expires = latest_tokens.get("expires_at")?.require(Int) ?? 0
  return Ok(latest_access) when !latest_access.is_empty() and latest_expires - time.now() >= REFRESH_SKEW_MS
  let attempt = refresh_tokens(auth_base, current, 30000, time.now())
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
  save_tokens(home, fresh)
  Ok(fresh.access_token)
}

## Fetch or reuse the account model catalog from GET /v1/models.
export proc catalog(home: Path, auth_base: Str, api_base: Str, timeout_ms: Int, refresh: Bool) -> Result[Map[Any], Error] {
  let fields = read(home)?
  guard let found = fields else { fail "no subscription sign-in" }
  guard let account = active_account(found) else { fail "no subscription sign-in" }
  fail "ChatGPT plan usage is not enabled for this sign-in" unless PLAN_SCOPE in scopes_of(account.get("scopes") ?? null)
  let now = time.now()
  if let entry = cache_of(found, account) {
    return Ok(catalog_view(entry, found, now)) when !refresh and entry.expires_at > now
  }
  let token = access_token(home, auth_base)?
  let headers = [{name: "Authorization", value: "Bearer " + token}, {name: "Accept", value: "application/json"}]
  let response = net.request({method: "GET", url: api_base + "/models", headers: headers, body: b"", redirects: 0, timeout: time.millis(timeout_ms), max_body_bytes: 262144})?
  let body_text = response.body.utf8() ?? ""
  if response.status != 200 {
    let code = error_code(body_text)
    record_stop_event(home, code, response.status)
    fail f"subscription discovery rejected ({response.status}): {code}" unless code.is_empty()
    fail f"subscription discovery rejected ({response.status})"
  }
  let decoded = json.decode(body_text) ?? { |_| fail "model catalog is not JSON" }
  let parsed = entitlement.parse_catalog(decoded)?
  let models: List[Any] = [{slug: m.slug, display_name: m.display_name} for m in parsed]
  let entry = CatalogEntry(subject: text_of(account.get("subject") ?? null) ?? "", client_id: text_of(account.get("client_id") ?? null) ?? "", fetched_at: now, expires_at: now + CATALOG_TTL_MS, models:)
  let dir = state_dir(home)
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let latest = read(home)?
  guard let current = latest else { fail "no subscription sign-in" }
  guard let latest_account = active_account(current) else { fail "no subscription sign-in" }
  fail "subscription account changed during discovery" unless text_of(latest_account.get("subject") ?? null) == entry.subject and text_of(latest_account.get("client_id") ?? null) == entry.client_id
  var next = current
  next["entitlement"] = {subject: entry.subject, client_id: entry.client_id, fetched_at: entry.fetched_at, expires_at: entry.expires_at, models: entry.models}
  write_fields(home, next)
  Ok(catalog_view(entry, next, now))
}

proc catalog_view(entry: CatalogEntry, fields: Map[Any], now_ms: Int) -> Map[Any] {
  {
    fetched_at: entry.fetched_at,
    expires_at: entry.expires_at,
    expired: entry.expires_at <= now_ms,
    models: entry.models,
    limits: {known: false, last_event: last_stop_of(fields)},
  }
}

## True when a catalog view lists the exact model slug.
export proc entitled(view: Map[Any], model: Str) -> Bool {
  for item in list_of(view.get("models") ?? null) {
    let fields = map_of(item)
    if let slug = text_of(fields.get("slug") ?? null) {
      return true when slug == model
    }
  }
  false
}

## Clear the stored account and tokens; the host id stays.
export proc logout(home: Path) -> Result[Bool, Error] {
  let fields = read(home)?
  guard let found = fields else { return Ok(false) }
  guard active_account(found) != null else { return Ok(false) }
  let dir = state_dir(home)
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  var latest = read(home)?
  guard let current = latest else { return Ok(false) }
  var next = current
  next["accounts"] = []
  next["active"] = 0
  next["entitlement"] = null
  next["last_stop"] = null
  write_fields(home, next)
  Ok(true)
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

## Extract the provider error code from a JSON error body; "" when absent.
export proc error_code(text: Str) -> Str {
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
  let id_token = text_of(fields.get("id_token") ?? null) ?? ""
  let token_type = text_of(fields.get("token_type") ?? null) ?? "Bearer"
  guard let expires_in = int_of(fields.get("expires_in") ?? null) else { fail "token response has no expiry" }
  fail "token response expiry out of range" when expires_in <= 0 or expires_in > 86400
  let earliest = int_of(fields.get("earliest_refresh_at") ?? null)
  let scope = text_of(fields.get("scope") ?? null) ?? ""
  let expires_at = expires_base_ms + expires_in * 1000
  Ok(TokenReply(access_token: access, refresh_token: refresh, id_token:, token_type:, expires_in:, earliest_refresh_at: earliest, scope:, expires_at:))
}

## Exchange an authorization code at the token endpoint.
export proc exchange_code(auth_base: Str, client_id: Str, code: Str, verifier: Str, redirect_uri: Str, timeout_ms: Int, now_ms: Int) -> Result[TokenReply, Error] {
  let pairs = [
    {name: "grant_type", value: "authorization_code"},
    {name: "client_id", value: client_id},
    {name: "code", value: code},
    {name: "code_verifier", value: verifier},
    {name: "redirect_uri", value: redirect_uri},
    {name: "resource", value: RESOURCE},
  ]
  let reply = post_form(auth_base + TOKEN_PATH, pairs, timeout_ms)?
  let code_text = error_code(reply.body)
  fail f"token exchange rejected ({reply.status}): {code_text}" unless reply.status == 200
  parse_token_reply(reply.body, now_ms)
}

## Refresh the access token with the stored refresh token, returning rotated tokens.
export proc refresh_tokens(auth_base: Str, account: Map[Any], timeout_ms: Int, now_ms: Int) -> Result[TokenReply, Error] {
  let tokens = tokens_of(account)
  let refresh = text_of(tokens.get("refresh_token") ?? null) ?? ""
  fail "no refresh token stored" if refresh.is_empty()
  let client_id = text_of(account.get("client_id") ?? null) ?? ""
  let pairs = [
    {name: "grant_type", value: "refresh_token"},
    {name: "refresh_token", value: refresh},
    {name: "client_id", value: client_id},
    {name: "resource", value: RESOURCE},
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


proc http_get(url: Str, timeout_ms: Int, max_bytes: Int) -> Result[HttpResult, Error] {
  let headers = [{name: "Accept", value: "application/json"}]
  let response = net.request({method: "GET", url: url, headers: headers, body: b"", redirects: 0, timeout: time.millis(timeout_ms), max_body_bytes: max_bytes})?
  Ok({status: response.status, body: response.body.utf8() ?? ""})
}

## Fetch the provider discovery document and JWKS keyset for an auth base URL.
export proc fetch_jwks(auth_base: Str, timeout_ms: Int) -> Result[rs256.KeySet, Error] {
  let discovery = http_get(auth_base + "/.well-known/openid-configuration", timeout_ms, 131072)?
  fail f"discovery rejected ({discovery.status})" unless discovery.status == 200
  let document = json.decode(discovery.body) ?? { |_| fail "discovery is not JSON" }
  let fields = document.require(Map[Any]) ?? { |_| fail "discovery is not an object" }
  let jwks_uri = text_of(fields.get("jwks_uri") ?? null) ?? ""
  fail "discovery has no jwks_uri" if jwks_uri.is_empty()
  fail "jwks_uri must be https or loopback http" unless jwks_uri.starts_with("https://") or rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/[^ ]*$".matches(jwks_uri)
  let response = http_get(jwks_uri, timeout_ms, 262144)?
  fail f"JWKS rejected ({response.status})" unless response.status == 200
  let keys = json.decode(response.body) ?? { |_| fail "JWKS is not JSON" }
  rs256.parse_jwks(keys)
}

## Validate ID token claims (issuer, audience, expiry, nonce, subject) on verified payload bytes.
export proc validate_id_token_claims(payload_bytes: Bytes, expected_audience: Str, expected_nonce: Str?, now_ms: Int, expected_issuer: Str? = null) -> Result[Identity, Error] {
  let payload_text = payload_bytes.utf8() ?? { |_| fail "ID token payload is not UTF-8" }
  let decoded = json.decode(payload_text) ?? { |_| fail "ID token payload is not JSON" }
  let claims = decoded.require(Map[Any]) ?? { |_| fail "ID token payload is not an object" }
  fail "ID token audience required" if expected_audience.is_empty()
  let issuer = text_of(claims.get("iss") ?? null) ?? ""
  if let wanted_issuer = expected_issuer {
    fail "ID token issuer mismatch" unless issuer == wanted_issuer
  } else {
    fail "ID token issuer invalid" unless issuer == DEFAULT_AUTH_BASE or rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}$".matches(issuer)
  }
  let audience = text_of(claims.get("aud") ?? null) ?? ""
  fail "ID token audience mismatch" unless audience == expected_audience
  let subject = text_of(claims.get("sub") ?? null) ?? ""
  fail "ID token subject missing" if subject.is_empty()
  guard let exp = int_of(claims.get("exp") ?? null) else { fail "ID token expiry missing" }
  fail "ID token expired" unless exp * 1000 > now_ms
  let nonce = text_of(claims.get("nonce") ?? null)
  if let wanted = expected_nonce {
    fail "ID token nonce mismatch" unless nonce == wanted
  }
  Ok(Identity(issuer:, subject:, email: text_of(claims.get("email") ?? null), audience:, exp:))
}

## Verify the ID token RS256 signature against JWKS and validate its claims.
export proc validate_id_token(id_token: Str, jwks: rs256.KeySet, expected_audience: Str, expected_nonce: Str?, now_ms: Int, expected_issuer: Str? = null) -> Result[Identity, Error] {
  let payload_bytes = rs256.verify(id_token, jwks)?
  validate_id_token_claims(payload_bytes, expected_audience, expected_nonce, now_ms, expected_issuer:)
}

## Build the authorize URL for initial dynamic registration or a saved client.
export proc authorize_url(auth_base: Str, client_id: Str, host_id: Str, redirect_uri: Str, state: Str, nonce: Str, challenge: Str, id_token_hint: Str?, login_hint: Str?) -> Result[Str, Error] {
  var pairs = [
    {name: "client_id", value: client_id},
    {name: "response_type", value: "code"},
    {name: "redirect_uri", value: redirect_uri},
    {name: "scope", value: REQUESTED_SCOPE},
    {name: "resource", value: RESOURCE},
    {name: "state", value: state},
    {name: "nonce", value: nonce},
    {name: "code_challenge_method", value: "S256"},
    {name: "code_challenge", value: challenge},
    {name: "ext_agent_host_id", value: host_id},
  ]
  if client_id == REGISTRATION_CLIENT {
    pairs += [{name: "agent_name_hint", value: AGENT_NAME}]
  }
  if let hint = id_token_hint {
    if !hint.is_empty() { pairs += [{name: "id_token_hint", value: hint}] }
  }
  if let hint = login_hint {
    if !hint.is_empty() { pairs += [{name: "login_hint", value: hint}] }
  }
  Ok(auth_base + AUTHORIZE_PATH + "?" + encode_pairs(pairs))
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

proc account_index(fields: Map[Any]) -> Int {
  int_of(fields.get("active") ?? null) ?? 0
}

proc with_account_tokens(fields: Map[Any], replacement: Map[Any]) -> Map[Any] {
  let items = accounts(fields)
  let index = account_index(fields)
  let updated = collect {
    for k in range(items.len()) {
      if k == index {
        var row: Map[Any] = if let Ok(found) = items[k].require(Map[Any]) { found } else { {} }
        row["tokens"] = replacement
        yield row
      } else {
        yield items[k]
      }
    }
  }
  var next = fields
  next["accounts"] = updated
  next
}

## Replace the active account's tokens with a fresh token reply and persist them.
export proc save_tokens(home: Path, reply: TokenReply) -> Result[Unit, Error] {
  let fields = read(home)?
  guard let found = fields else { fail "no subscription sign-in" }
  guard let account = active_account(found) else { fail "no subscription sign-in" }
  let old = tokens_of(account)
  let id_token = if reply.id_token.is_empty() { text_of(old.get("id_token") ?? null) ?? "" } else { reply.id_token }
  let replacement: Map[Any] = {access_token: reply.access_token, refresh_token: reply.refresh_token, id_token: id_token, token_type: reply.token_type, expires_at: reply.expires_at, earliest_refresh_at: reply.earliest_refresh_at}
  write_fields(home, with_account_tokens(found, replacement))
  Ok(())
}

## Clear the active account's tokens after a terminal refresh failure.
export proc clear_tokens(home: Path) -> Result[Unit, Error] {
  let fields = read(home)?
  guard let found = fields else { return Ok(()) }
  guard active_account(found) != null else { return Ok(()) }
  let replacement: Map[Any] = {access_token: "", refresh_token: "", id_token: "", token_type: "Bearer", expires_at: 0, earliest_refresh_at: null}
  write_fields(home, with_account_tokens(found, replacement))
  Ok(())
}

proc store_account(home: Path, identity: Identity, client_id: Str, host: Str, scopes: List[Str], reply: TokenReply) {
  let dir = state_dir(home)
  if !(dir.exists() ?? { |_| false }) { home.mkdir() ?? { |problem| return Err(problem) } }
  let lock = fs.lock(dir / "refresh.lock", mode: 0o600)?
  let _held = lock
  let fields = read(home)?
  let base: Map[Any] = if let found = fields { found } else { {v: 1, accounts: [], active: 0} }
  var next = base
  next["host_id"] = host
  next["entitlement"] = null
  next["last_stop"] = null
  let existing = accounts(base)
  var kept: List[Any] = []
  var active_index = 0
  for row in existing {
    let entry = map_of(row)
    if text_of(entry.get("subject") ?? null) == identity.subject and text_of(entry.get("client_id") ?? null) == client_id {
      continue
    }
    kept += [row]
  }
  active_index = kept.len()
  let stored: Map[Any] = {
    issuer: identity.issuer,
    subject: identity.subject,
    email: identity.email,
    client_id: client_id,
    ext_agent_host_id: host,
    scopes: scopes,
    tokens: {access_token: reply.access_token, refresh_token: reply.refresh_token, id_token: reply.id_token, token_type: reply.token_type, expires_at: reply.expires_at, earliest_refresh_at: reply.earliest_refresh_at},
  }
  kept += [stored]
  next["accounts"] = kept
  next["active"] = active_index
  write_fields(home, next)
  Ok(())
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
export type LoginStart = {url: Str, state: Str, nonce: Str, verifier: Str, redirect_uri: Str, auth_base: Str, client: Str, listener: TcpListener, port: Int}

## Start a Sign in with ChatGPT attempt: prepare the host id, PKCE values and callback listener.
export proc begin_login(home: Path, auth_base: Str, port: Int) -> Result[LoginStart, Error] {
  let host = host_id(home, true)?
  guard let host_value = host else { fail "host identity unavailable" }
  let fields = read(home)?
  var client = REGISTRATION_CLIENT
  var login_hint = null
  if let found = fields {
    if let existing = active_account(found) {
      let saved = text_of(existing.get("client_id") ?? null) ?? ""
      if !saved.is_empty() { client = saved }
      login_hint = text_of(existing.get("email") ?? null)
    }
  }
  let pkce = pkce_pair()?
  let state_value = fresh_state()?
  let nonce = fresh_state()?
  let listener = net.listen("127.0.0.1", port)?
  let callback_port = listener.port
  let redirect_uri = f"http://127.0.0.1:{callback_port}/auth/callback"
  let url = authorize_url(auth_base, client, host_value, redirect_uri, state_value, nonce, pkce.challenge, null, login_hint)?
  Ok(LoginStart(url:, state: state_value, nonce:, verifier: pkce.verifier, redirect_uri:, auth_base:, client:, listener:, port: callback_port))
}

## Complete an authorization attempt from its loopback callback and store the credentials.
export proc finish_login(home: Path, start: LoginStart, timeout_ms: Int) -> Result[Map[Any], Error] {
  let conn = start.listener.accept(timeout: time.millis(timeout_ms))?
  let callback = read_callback(conn, timeout_ms)?
  let path = if let q = callback.target.find("?") { callback.target[0..q] } else { callback.target }
  var declined = ""
  var code = ""
  var returned_state = ""
  var returned_client = ""
  for pair in callback.query {
    if pair.name == "error" { declined = pair.value }
    if pair.name == "code" { code = pair.value }
    if pair.name == "state" { returned_state = pair.value }
    if pair.name == "client_id" { returned_client = pair.value }
  }
  fail "not a callback request" unless path == "/auth/callback"
  fail f"sign-in declined: {declined}" if declined == "access_denied"
  fail f"sign-in failed: {declined}" if !declined.is_empty()
  fail "callback state mismatch" unless returned_state == start.state
  fail "callback omitted the authorization code" if code.is_empty()
  var issued_client = start.client
  if !returned_client.is_empty() {
    fail "callback client mismatch" when start.client != REGISTRATION_CLIENT and returned_client != start.client
    issued_client = returned_client
  }
  fail "registration incomplete: no issued client id" when issued_client == REGISTRATION_CLIENT
  let reply = exchange_code(start.auth_base, issued_client, code, start.verifier, start.redirect_uri, 30000, time.now())?
  let issuer_check: Str? = if start.auth_base == DEFAULT_AUTH_BASE { DEFAULT_AUTH_BASE } else { null }
  let verified = match fetch_jwks(start.auth_base, 15000) {
    Ok(jwks) => validate_id_token(reply.id_token, jwks, issued_client, start.nonce, time.now(), expected_issuer: issuer_check)
    Err(problem) => Err(problem)
  }
  if let Err(problem) = verified {
    let html = "<html><body><p>Sign-in failed. You can close this window.</p></body></html>"
    let _ = conn.send(bytes.from_text(f"HTTP/1.1 400 Bad Request\r\nContent-Type: text/html\r\nContent-Length: {html.byte_len()}\r\nConnection: close\r\n\r\n"))
    let _ = conn.send(bytes.from_text(html))
    let _ = conn.close()
    return Err(problem)
  }
  let identity = verified?
  let scopes = collect {
    for piece in reply.scope.split(separator: " ") {
      yield piece when !piece.is_empty()
    }
  }
  let host = host_id(home, false)? ?? ""
  store_account(home, identity, issued_client, host, scopes, reply)
  let html = "<html><body><p>Signed in. You can close this window.</p></body></html>"
  let _ = conn.send(bytes.from_text(f"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: {html.byte_len()}\r\nConnection: close\r\n\r\n"))
  let _ = conn.send(bytes.from_text(html))
  let _ = conn.close()
  Ok({subject: identity.subject, email: identity.email, client_id: issued_client, plan_usage: PLAN_SCOPE in scopes})
}

## Interactive Sign in with ChatGPT: print the authorize URL, accept the loopback callback, store tokens.
export proc login(home: Path, auth_base: Str, port: Int, timeout_ms: Int) -> Result[Map[Any], Error] {
  let start = begin_login(home, auth_base, port)?
  print "Open this URL in a browser to sign in:"
  print $start.url
  io.flush_stdout()
  finish_login(home, start, timeout_ms)
}
