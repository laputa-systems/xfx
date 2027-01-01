##! Ordered child-route selection, pre-edit fallback and remembered provider exhaustion.
##!
##! Each child attempt has an ordered list of pinned route targets (provider, model,
##! effort). `choose` picks the first target that is not in a remembered cooldown; a
##! recognized provider refusal (401/403/429, usage/quota/rate-limit text such as OpenCode's
##! `GoUsageLimitError`, or an explicit unavailable-provider error) records a cooldown entry
##! in `<workspace>/.work/xfx/exhaustion.json` and, before any tool effect is committed in
##! the attempt, the turn loop switches to the next eligible route. Entries are keyed by
##! `provider/model`, reset from a provider hint (`resets in 1d 14h`, `retry_after_s: 45`) or
##! after a 60-minute default, and expired entries are ignored and pruned.

use bytes
use config.identity
use fs
use json
use session.child
use time

const STORE_VERSION = 1
const DEFAULT_COOLDOWN_MS = 3600000
const MIN_COOLDOWN_MS = 1000
const MAX_COOLDOWN_MS = 2592000000
const MAX_SOURCE_BYTES = 500
const MAX_DETAIL_BYTES = 2000
const STORE_FILE = "exhaustion.json"
const STORE_LOCK = "exhaustion.json.lock"
const UNITS: Map[Int] = {d: 86400000, h: 3600000, m: 60000, s: 1000}
const USAGE_LIMIT = rx"(?i)(GoUsageLimitError|usage[\s_-]?limit|quota|insufficient credits|credits? exhausted|buy extra usage|plan limit|subscription_sharing_usage_limit_exceeded|billing)"
const RATE_LIMIT = rx"(?i)(rate[\s_-]?limit|too many requests|resource exhausted)"
const UNAVAILABLE = rx"(?i)(provider[\s_-]?(?:is\s+)?unavailable|model[\s_-]?(?:is\s+)?unavailable|no (?:available )?provider|service unavailable|provider\.go-access|opencode-go subscription unavailable|an active opencode go subscription is required|subscription_(?:lapsed|ended|paused))"
const STATUS_REFUSAL = rx"(?i)\b(?:rejected|failed|error|status|http(?:\s*/\s*[0-9.]+)?)\b[^\n]{0,24}\b(401|403|429)\b"
const RETRY_FIELD = rx"(?i)retry[\s_-]?after(?:_s)?\s*[:=]?\s*(\d+)(?:\s*(days?|hours?|minutes?|mins?|seconds?|secs?|d|h|m|s)\b)?"
const RESET_PHRASE = rx"(?i)(?:resets?|try again|retry[\s_-]?after)\s*(?:in|after|:)?\s*(?:about\s+)?((?:\d+\s*(?:days?|hours?|minutes?|mins?|seconds?|secs?|d|h|m|s)\b[\s,]*){1,4})"
const PART = rx"(?i)(\d+)\s*(days?|hours?|minutes?|mins?|seconds?|secs?|d|h|m|s)\b"

## A remembered provider cooldown for one provider and model.
export type ExhaustionEntry = {reason: Str, recorded_at: Int, reset_at: Int, source: Str}
## The exhaustion store file (`v: 1`); `routes` is keyed by `provider/model`.
export type ExhaustionStore = {v: Int, routes: Map[ExhaustionEntry]}
## A recognized provider refusal with its remembered cooldown.
export type Refusal = {reason: Str, reset_at: Int, source: Str}
## Selection over an ordered route list; a null route means every route is blocked.
export type Choice = {route: identity.SubagentRoute?, index: Int, skipped: List[Str], detail: Str?}
## Route progress of one child attempt, handed to the turn loop for pre-edit fallback.
export type Run = {workspace: Str, home: Path, child: Str, remaining: List[identity.SubagentRoute], tried: List[Str], trail: List[Str] = []}
## Route fields written to one child record.
export type RouteFields = {route: child.RouteTarget?, status: child.RouteStatus, tried: List[Str], detail: Str?}

pure clip(text: Str, limit: Int) -> Str {
  return text when bytes.from_text(text).len() <= limit
  let kept = bytes.from_text(text).slice(0, limit - 3)
  (kept.utf8() ?? "") + "..."
}

## Bound one fallback detail text for the child record.
export pure clip_detail(text: Str) -> Str {
  clip(text.trim(), MAX_DETAIL_BYTES)
}

pure bounded_source(text: Str) -> Str {
  let flat = text.replace("\n", with: " ").replace("\r", with: " ").replace("\t", with: " ").trim()
  clip(flat, MAX_SOURCE_BYTES)
}

proc iso(ms: Int) -> Str {
  time.format_ms(ms, "%Y-%m-%dT%H:%M:%SZ", utc: true) ?? f"{ms}"
}

## The store key of one provider and model.
export pure key_of(provider: Str, model: Str) -> Str {
  f"{provider}/{model}"
}

## Route label `provider/model@effort` used in `routes_tried` and details.
export pure label_parts(provider: Str, model: Str, effort: Str) -> Str {
  f"{provider}/{model}@{effort}"
}

## Route label of one route target.
export pure label_of(route: identity.SubagentRoute) -> Str {
  label_parts(route.provider, route.model, route.effort)
}

## The record target of one route.
export pure target_of(route: identity.SubagentRoute) -> child.RouteTarget {
  child.RouteTarget(provider: route.provider, model: route.model, effort: route.effort)
}

## The route targets a child attempt may use: the configured routes, or the single pinned
## default of the parent route with the child model and effort.
export proc candidates(settings: identity.Subagent, provider: Str, route: identity.Route, url: Str, auth_path: Str?) -> List[identity.SubagentRoute] {
  return settings.routes unless settings.routes.is_empty()
  [identity.SubagentRoute(provider:, route: identity.route_name(route), url:, model: settings.model, effort: identity.effort_name(settings.effort), auth_path:)]
}

## Targets after the selected index; empty when it is the last route.
export pure remaining_after(routes: List[identity.SubagentRoute], index: Int) -> List[identity.SubagentRoute] {
  if index < 0 or index + 1 >= routes.len() { return [] }
  routes[index + 1..routes.len()]
}

# The exhaustion store directory of one workspace.
pure store_dir(workspace: Str) -> Result[Path, Error] {
  fail "child route workspace is empty" if workspace.is_empty()
  Ok(fp"{workspace}" / ".work" / "xfx")
}

## Read the workspace exhaustion store; an absent file is empty, a malformed one fails closed.
export proc read_store(workspace: Str) -> Result[ExhaustionStore, Error] {
  let dir = store_dir(workspace)?
  let path = dir / STORE_FILE
  let empty = ExhaustionStore(v: STORE_VERSION, routes: {})
  return Ok(empty) unless path.exists() ?? false
  let root = fs.open_root(dir)?
  let file = match root.read_regular(p"exhaustion.json", max_bytes: 262144) {
    Ok(found) => found
    Err(_) => { return Err(error.failure("exhaustion store cannot be read")) }
  }
  let decoded = json.decode(file.data as Str) ?? { |_| return Err(error.failure("invalid exhaustion store")) }
  let store = match decoded.require(ExhaustionStore) {
    Ok(found) => found
    Err(_) => { return Err(error.failure("invalid exhaustion store")) }
  }
  return Err(error.failure("invalid exhaustion store")) unless store.v == STORE_VERSION
  Ok(store)
}

proc write_store(workspace: Str, store: ExhaustionStore) -> Result[Unit, Error] {
  let dir = store_dir(workspace)?
  dir.mkdir()
  let root = fs.open_root(dir)?
  root.write_atomic(p"exhaustion.json", json.encode(store)? + "\n", mode: 0o600, replace: "regular_or_absent")
  Ok(())
}

## Drop expired entries under the store lock and return the remaining active store.
export proc prune_expired(workspace: Str, now: Int) -> Result[ExhaustionStore, Error] {
  let dir = store_dir(workspace)?
  dir.mkdir()
  let _lock = fs.lock(dir / STORE_LOCK, mode: 0o600)?
  let store = read_store(workspace)?
  var kept: Map[ExhaustionEntry] = {}
  var changed = false
  for {key, value: entry} in store.routes {
    if entry.reset_at > now {
      kept[key] = entry
    } else {
      changed = true
    }
  }
  return Ok(store) unless changed
  let next = ExhaustionStore(v: STORE_VERSION, routes: kept)
  write_store(workspace, next)?
  Ok(next)
}

proc current_store(workspace: Str, now: Int) -> Result[ExhaustionStore, Error] {
  let store = read_store(workspace)?
  var expired = false
  for {key, value: entry} in store.routes {
    let _ = key
    if entry.reset_at <= now { expired = true }
  }
  if !expired { return Ok(store) }
  prune_expired(workspace, now)
}

## The active cooldown entry of one provider and model, or null when none holds.
export proc active_entry(workspace: Str, provider: Str, model: Str, now: Int) -> Result[ExhaustionEntry?, Error] {
  let store = current_store(workspace, now)?
  let key = key_of(provider, model)
  if key in store.routes {
    let entry = store.routes[key]
    if entry.reset_at > now { return Ok(entry) }
  }
  Ok(null)
}

## Pick the first route not in a remembered cooldown; skipped routes are named in `skipped`/`detail`.
export proc choose(workspace: Str, routes: List[identity.SubagentRoute], now: Int) -> Result[Choice, Error] {
  return Ok(Choice(route: null, index: -1, skipped: [], detail: null)) if routes.is_empty()
  let store = current_store(workspace, now)?
  var skipped: List[Str] = []
  var index = 0
  for route in routes {
    var blocked = false
    let key = key_of(route.provider, route.model)
    if key in store.routes {
      let entry = store.routes[key]
      if entry.reset_at > now {
        blocked = true
        skipped += [f"{label_of(route)} (exhausted until {iso(entry.reset_at)}: {entry.reason})"]
      }
    }
    if !blocked {
      let detail: Str? = if skipped.is_empty() { null } else { clip(skipped.join("; "), MAX_DETAIL_BYTES) }
      return Ok(Choice(route:, index:, skipped:, detail:))
    }
    index += 1
  }
  let detail: Str? = if skipped.is_empty() { null } else { clip(skipped.join("; "), MAX_DETAIL_BYTES) }
  Ok(Choice(route: null, index: -1, skipped:, detail:))
}

## Remember a recognized refusal for one provider and model; an active entry is kept unchanged.
export proc record_refusal(workspace: Str, provider: Str, model: Str, refusal: Refusal, now: Int) -> Result[Unit, Error] {
  let dir = store_dir(workspace)?
  dir.mkdir()
  let _lock = fs.lock(dir / STORE_LOCK, mode: 0o600)?
  let store = read_store(workspace)?
  var routes: Map[ExhaustionEntry] = {}
  for {key, value: entry} in store.routes {
    if entry.reset_at > now { routes[key] = entry }
  }
  let key = key_of(provider, model)
  if key not in routes {
    routes[key] = ExhaustionEntry(reason: refusal.reason, recorded_at: now, reset_at: refusal.reset_at, source: refusal.source)
  }
  write_store(workspace, ExhaustionStore(v: STORE_VERSION, routes: routes))
}

pure span_ms(amount: Str, unit: Str) -> Int {
  let count = match amount.parse_int() {
    Ok(found) => found
    Err(_) => { return MAX_COOLDOWN_MS }
  }
  let key = unit.byte_slice(0, length: 1).lower()
  let size = if key in UNITS { UNITS[key] } else { 1000 }
  if count > MAX_COOLDOWN_MS / size { return MAX_COOLDOWN_MS }
  count * size
}

pure clamped(ms: Int) -> Int {
  if ms < MIN_COOLDOWN_MS { return MIN_COOLDOWN_MS }
  if ms > MAX_COOLDOWN_MS { return MAX_COOLDOWN_MS }
  ms
}

# The cooldown the provider hints in its refusal text, or null when it names none.
pure reset_delay(text: Str) -> Int? {
  var delay: Int? = null
  if RETRY_FIELD.matches(text) {
    let fields = RETRY_FIELD.captures(text)
    let amount = if fields.len() > 1 { fields[1] } else { "" }
    let unit = if fields.len() > 2 and fields[2] != "" { fields[2] } else { "s" }
    if amount != "" { delay = clamped(span_ms(amount, unit)) }
  }
  if RESET_PHRASE.matches(text) {
    let fields = RESET_PHRASE.captures(text)
    let phrase = if fields.len() > 1 { fields[1] } else { "" }
    var total = 0
    for found in PART.find(phrase) {
      let part = PART.captures(found.text)
      let amount = if part.len() > 1 { part[1] } else { "0" }
      let unit = if part.len() > 2 and part[2] != "" { part[2] } else { "s" }
      total += span_ms(amount, unit)
    }
    if total > 0 {
      let bounded = clamped(total)
      if let current = delay {
        if bounded > current { delay = bounded }
      } else {
        delay = bounded
      }
    }
  }
  delay
}

## Recognize a provider refusal from its error text; null when the error is not a refusal.
export proc refusal(message: Str, now: Int) -> Refusal? {
  let text = message.trim()
  if text.is_empty() { return null }
  let source = bounded_source(text)
  let delay = reset_delay(text) ?? DEFAULT_COOLDOWN_MS
  let cooldown = now + delay
  if USAGE_LIMIT.matches(text) { return Refusal(reason: "usage_limit", reset_at: cooldown, source:) }
  if RATE_LIMIT.matches(text) { return Refusal(reason: "rate_limit", reset_at: cooldown, source:) }
  if UNAVAILABLE.matches(text) { return Refusal(reason: "unavailable", reset_at: cooldown, source:) }
  if STATUS_REFUSAL.matches(text) {
    let fields = STATUS_REFUSAL.captures(text)
    let code = if fields.len() > 1 { fields[1] } else { "" }
    if code == "401" { return Refusal(reason: "unauthorized", reset_at: cooldown, source:) }
    if code == "403" { return Refusal(reason: "forbidden", reset_at: cooldown, source:) }
    if code == "429" { return Refusal(reason: "rate_limit", reset_at: cooldown, source:) }
  }
  null
}

## Bounded fallback detail text for a refusal on one route.
export pure refusal_detail(label: Str, message: Str) -> Str {
  clip_detail(f"{label}: {message.trim()}")
}

## Typed error text when every child route is exhausted or in cooldown.
export pure exhausted_text(detail: Str) -> Str {
  let clean = detail.trim()
  if clean.is_empty() { "all subagent routes are exhausted" } else { f"all subagent routes are exhausted: {clean}" }
}

## Write the route fields of one active child record under its record lock; terminal records are left alone.
export proc write_route(home: Path, id: Str, fields: RouteFields) -> Result[Unit, Error] {
  let dir = child.dir_of(home, id)
  dir.mkdir()
  let _lock = fs.lock(dir / "child.json.lock", mode: 0o600)?
  guard let found = child.load(home, id)? else { return Ok(()) }
  return Ok(()) unless child.is_active(found.state)
  var next = {...found, route: fields.route, route_status: fields.status, routes_tried: fields.tried, fallback_detail: fields.detail, updated_at: time.now()}
  if let chosen = fields.route { next = {...next, model: chosen.model, effort: chosen.effort} }
  child.save(home, id, next)
}
