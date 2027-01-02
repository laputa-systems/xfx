##! The provider model catalog the terminal UI lists and reads model capabilities from.
##!
##! FX reads a model's reasoning effort levels, Fast mode and Ultrafast mode from the
##! provider's catalog (`src/core/gateway/model_catalog.zig`,
##! `src/core/config/model_capabilities.zig`): the AI Gateway's
##! `/coding-agent/v1/models` for the gateway route, and for a configured connection the
##! profile's `model_metadata` plus, with `fetch_models`, the server's `/models` id list
##! (`src/gateway/chat_completions.zig` `load_models`). This module builds that catalog
##! for the TUI: the profile's declared models and their metadata merged with the
##! provider's own list, and the capability rules FX applies to them (`effectiveEffort`,
##! `fastAvailability`, `ultrafastSupported` and the gateway's built-in context windows).
use json

## One catalog model and the capabilities its entry declares.
export type Model = {
  id: Str,
  levels: List[Str],
  fast: Bool,
  ultrafast: Bool,
  context_window: Int?,
}

## A provider's catalog: its models in menu order (the profile's declared models, then any
## model only the provider lists) and the note the /model picker shows under them.
export type Catalog = {models: List[Model], note: Str}

## The note the /model picker shows under the catalog's models.
export const PROFILE_NOTE = "Provider catalog: models from profile settings."

const MAX_CATALOG_BYTES = 4194304
const MAX_LEVELS = 16
# FX's reasoning-effort ladder, least to most reasoning (`effort_ladder`), which places
# a saved level a model does not list next to the ones it does.
const LADDER = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

pure text_of(value: Any) -> Str {
  if let Ok(text) = value.require(Str) { text } else { "" }
}

pure text_at(fields: Map[Any], key: Str) -> Str {
  text_of(fields.get(key) ?? null)
}

pure int_at(fields: Map[Any], key: Str) -> Int? {
  if let Ok(number) = (fields.get(key) ?? null).require(Int) {
    if number > 0 { return number }
  }
  null
}

## Whether `name` is one of FX's names for the model's own default effort: the TUI's
## empty wish, or FX's `auto`/`adaptive`/`default`.
export pure is_default(name: Str) -> Bool {
  name in ["", "auto", "adaptive", "default"]
}

## Whether `name` is a level name a catalog or settings may carry (FX's
## `ReasoningEffort.Name`: letters, digits, `-`, `_`, `.`, at most 64 bytes).
export pure valid_level(name: Str) -> Bool {
  rx"^[A-Za-z0-9._-]{1,64}$".matches(name)
}

pure ladder_rank(name: Str) -> Int? {
  for index in range(LADDER.len()) {
    if LADDER[index] == name { return index }
  }
  null
}

## The effort a model with the levels `levels` runs at when the person asked for `wish`:
## FX's `effectiveEffortIn` — the wish when the model lists it, else the highest listed
## level at or below it on FX's ladder, else the lowest listed level, else "" (the
## model's own default, which sends no effort). The wish itself stays saved.
export pure effective_effort(levels: List[Str], wish: Str) -> Str {
  return "" when is_default(wish)
  return wish when wish in levels
  let wish_rank = ladder_rank(wish)
  guard let wanted = wish_rank else { return "" }
  var below = ""
  var below_rank = 0
  var lowest = ""
  var lowest_rank = 0
  for option in levels {
    let found = ladder_rank(option)
    if let rank = found {
      if rank <= wanted and (below.is_empty() or rank > below_rank) {
        below = option
        below_rank = rank
      }
      if lowest.is_empty() or rank < lowest_rank {
        lowest = option
        lowest_rank = rank
      }
    }
  }
  return below when !below.is_empty()
  lowest
}

## The rows the /effort menu and the /model picker's effort column list: `default`, then
## each level in the model's order.
export pure effort_rows(levels: List[Str]) -> List[Str] {
  ["default", @levels]
}

## The row of the effort in use (`effectiveEffort`'s level, or `default` as row 0).
export pure effort_row(levels: List[Str], wish: Str) -> Int {
  let effective = effective_effort(levels, wish)
  return 0 when effective.is_empty()
  for index in range(levels.len()) {
    if levels[index] == effective { return 1 + index }
  }
  0
}

## The label the statusline and the announcements show for `wish`: the level the model
## runs at, or `default`.
export pure effort_label(levels: List[Str], wish: Str) -> Str {
  let effective = effective_effort(levels, wish)
  return "default" when effective.is_empty()
  effective
}

## What `/effort <level>` and an effort row accept: `default` (the model's own default),
## else a level the model lists.
export pure effort_choice(levels: List[Str], row: Str) -> Str {
  return "" when row == "default" or is_default(row)
  return row when row in levels
  ""
}

## Whether the model id is a `-fast` model that always runs fast (FX's `intrinsic_fast`).
export pure intrinsic_fast(id: Str) -> Bool {
  id.ends_with("-fast")
}

## Whether FX may turn on, offer or send Ultrafast for `model` on `route`: the AI Gateway
## route, an OpenAI model, and a catalog entry priced for the ultrafast tier
## (`model_capabilities.ultrafastSupported`).
export pure ultra_supported(route: Str, model: Model) -> Bool {
  route == "gateway" and model.id.starts_with("openai/") and model.ultrafast
}

## Whether the model's Fast mode can be turned on (`model_capabilities.fastAvailability`:
## the catalog decides, and a listed model without fast mode has none).
export pure fast_available(model: Model) -> Bool {
  model.fast
}

## Whether the statusline shows the Fast mark: a `-fast` model always, or Fast mode on for
## a model that offers it (`model_capabilities.fastMarkShown`).
export pure fast_mark(model: Model, fast_mode: Bool) -> Bool {
  intrinsic_fast(model.id) or (model.fast and fast_mode)
}

## Whether the statusline shows the Ultrafast mark.
export pure ultrafast_mark(route: Str, model: Model, ultrafast_mode: Bool) -> Bool {
  ultrafast_mode and ultra_supported(route, model)
}

## The speed a pick sets and the announcement names: `ultrafast`, `fast` or `normal`.
export pure speed_label(route: Str, model: Model, fast_mode: Bool, ultrafast_mode: Bool) -> Str {
  return "ultrafast" when ultrafast_mark(route, model, ultrafast_mode)
  return "fast" when fast_mode or intrinsic_fast(model.id)
  "normal"
}

## The rows of the /model picker's speed column (`picker_state.model_picker_speed_options`).
export pure speed_rows(route: Str, model: Model) -> List[Str] {
  var out = ["normal"]
  if model.fast { out += ["fast"] }
  if ultra_supported(route, model) { out += ["ultrafast"] }
  out
}

## The level a pick saves: an effort row the person moved to or typed is their own; an
## untouched `default` row keeps the model's default (`picker_state.untouched_effort`).
export pure picked_effort(levels: List[Str], current_wish: Str, row: Str, untouched: Bool) -> Str {
  return effective_effort(levels, current_wish) when untouched and row == "default"
  effort_choice(levels, row)
}

## The context window FX's gateway policy gives a model (`vercel_model_policy.contextWindowSize`):
## Anthropic models 1M (4.6 and later; 200K otherwise), OpenAI GPT-5 and later 256K,
## o-series 200K, other OpenAI models 128K, xAI 131072, Google 1M; null for other ids.
export pure gateway_context_window(id: Str) -> Int? {
  if id.starts_with("anthropic/") {
    # Claude Opus, Sonnet and Fable 4.6 and later take a million tokens; older and
    # Haiku models take 200K.
    return 1000000 when rx"(opus|sonnet|fable)-(4[-.]6|4[-.]7|4[-.]8|4[-.]9|5|1[0-9])".matches(id)
    return 200000
  }
  if id.starts_with("openai/") {
    return 256000 when rx"gpt-([5-9]|[1-9][0-9])".matches(id)
    return 200000 when has_word(id, "o1") or has_word(id, "o3") or has_word(id, "o4")
    return 128000
  }
  return 131072 when id.starts_with("xai/")
  return 1000000 when id.starts_with("google/")
  null
}

# Whether `word` appears in `text` as a whole word: not next to a letter or digit.
pure has_word(text: Str, word: Str) -> Bool {
  let lowered = text.lower()
  let total = lowered.count_chars()
  let size = word.count_chars()
  if size == 0 or size > total { return false }
  for index in range(total - size + 1) {
    continue unless lowered[index..index + size] == word
    let before_ok = if index == 0 { true } else { !is_word_char(lowered[index - 1..index]) }
    let after_ok = if index + size == total { true } else { !is_word_char(lowered[index + size..index + size + 1]) }
    return true when before_ok and after_ok
  }
  false
}

pure is_word_char(ch: Str) -> Bool {
  rx"^[a-z0-9]$".matches(ch)
}

pure has_model(models: List[Model], id: Str) -> Bool {
  for model in models {
    if model.id == id { return true }
  }
  false
}

pure positive_price(value: Any) -> Bool {
  if let Ok(number) = value.require(Float) { return number > 0.0 }
  if let Ok(number) = value.require(Int) { return number > 0 }
  if let Ok(text) = value.require(Str) {
    return text.delete("0.+-eE ") != ""
  }
  false
}

pure has_toggle(options: Any) -> Bool {
  if let Ok(items) = options.require(List[Any]) {
    for item in items {
      if let Ok(entry) = item.require(Map[Any]) {
        if text_at(entry, "type") == "toggle" { return true }
      }
    }
  }
  false
}

pure has_fast_pricing(fields: Map[Any]) -> Bool {
  if let Ok(pricing) = (fields.get("pricing") ?? null).require(Map[Any]) {
    if (pricing.get("fast") ?? null) != null { return true }
    if text_at(fields, "owned_by").lower() == "openai" {
      if let Ok(tiers) = (pricing.get("service_tiers") ?? null).require(Map[Any]) {
        if (tiers.get("priority") ?? null) != null { return true }
      }
    }
  }
  false
}

# FX's `supportsUltrafastMode`: owned by openai and priced for the ultrafast tier.
pure ultrafast_pricing(fields: Map[Any]) -> Bool {
  return false unless text_at(fields, "owned_by").lower() == "openai"
  guard let pricing = (fields.get("pricing") ?? null).require(Map[Any]) else { return false }
  guard let tiers = (pricing.get("service_tiers") ?? null).require(Map[Any]) else { return false }
  guard let tier = (tiers.get("ultrafast") ?? null).require(Map[Any]) else { return false }
  return false unless positive_price(tier.get("input") ?? null) and positive_price(tier.get("output") ?? null)
  if (pricing.get("input_cache_read") ?? null) != null and !positive_price(tier.get("input_cache_read") ?? null) { return false }
  true
}

# The effort levels of a catalog entry's `reasoning_options` (`parseReasoningEfforts`):
# the first `effort` option's `values`, in the catalog's order.
pure entry_levels(fields: Map[Any]) -> List[Str] {
  var out: List[Str] = []
  guard let options = (fields.get("reasoning_options") ?? null).require(List[Any]) else { return out }
  for item in options {
    guard let entry = item.require(Map[Any]) else { continue }
    continue unless text_at(entry, "type") == "effort"
    if let Ok(values) = (entry.get("values") ?? null).require(List[Any]) {
      for raw in values {
        if out.len() >= MAX_LEVELS { break }
        let name = text_of(raw)
        continue unless valid_level(name) and !is_default(name)
        out += [name]
      }
    }
    break
  }
  out
}

## The models an AI Gateway catalog body lists (`/coding-agent/v1/models`): each entry
## with its reasoning effort levels, Fast and Ultrafast support and context window, in
## the body's order. A body that is not `{data: [...]}` yields no models.
export pure parse_gateway(text: Str) -> List[Model] {
  var out: List[Model] = []
  guard let value = json.decode(text) else { return out }
  guard let root = value.require(Map[Any]) else { return out }
  guard let data = (root.get("data") ?? null).require(List[Any]) else { return out }
  for item in data {
    guard let fields = item.require(Map[Any]) else { continue }
    let id = text_at(fields, "id")
    continue when id.is_empty()
    let kind = text_at(fields, "type").lower()
    continue when !kind.is_empty() and kind not in ["language", "router", "virtual"]
    let fast = has_toggle(fields.get("fast_options") ?? null) or has_fast_pricing(fields)
    out += [Model(id:, levels: entry_levels(fields), fast:, ultrafast: ultrafast_pricing(fields), context_window: int_at(fields, "context_window"))]
  }
  out
}

## The model ids an OpenAI-style `/models` body lists (`{data: [{id}]}` or a bare array),
## deduplicated in the body's order (`configured_transport.parseModelIds`).
export pure parse_model_ids(text: Str) -> List[Str] {
  var out: List[Str] = []
  guard let value = json.decode(text) else { return out }
  var items: List[Any] = []
  if let Ok(list) = value.require(List[Any]) {
    items = list
  } else if let Ok(root) = value.require(Map[Any]) {
    guard let data = (root.get("data") ?? null).require(List[Any]) else { return out }
    items = data
  }
  for item in items {
    guard let fields = item.require(Map[Any]) else { continue }
    let id = text_at(fields, "id")
    continue when id.is_empty() or id in out
    out += [id]
  }
  out
}

proc get_text(url: Str) -> Result[Str, Error] {
  let response = net.open({method: "GET", url: url, headers: [], redirects: 0, timeout: 5s, max_body_bytes: MAX_CATALOG_BYTES})?
  defer { let _ = response.close() }
  fail f"model catalog rejected ({response.status})" unless response.status == 200
  var raw = b""
  loop {
    match response.read(65536) {
      Ok(part) => {
        break when part == null
        continue when part.is_empty()
        raw = bytes.concat([raw, part])
        fail "model catalog too large" if raw.len() > MAX_CATALOG_BYTES
      }
      Err(.Timeout {..}) => { continue }
      Err(problem) => { return Err(problem) }
    }
  }
  Ok(raw.utf8() ?? "")
}

## The gateway route's catalog origin: the connection's base URL without its `/v1` path.
export pure origin_of(endpoint: Str) -> Str {
  return endpoint[0..endpoint.byte_len() - 3] when endpoint.ends_with("/v1")
  endpoint
}

## Read the AI Gateway catalog at `origin` (`<origin>/coding-agent/v1/models`).
export proc fetch_gateway(origin: Str) -> Result[List[Model], Error] {
  Ok(parse_gateway(get_text(origin + "/coding-agent/v1/models")?))
}

## Read a configured provider's model id list (`<base_url>/models`).
export proc fetch_model_ids(base_url: Str) -> Result[List[Str], Error] {
  Ok(parse_model_ids(get_text(base_url + "/models")?))
}

## Merge the catalog's parts: every declared model in settings order (its profile metadata
## declared levels and context window, completed by the provider's catalog entry when it
## lists the model), then every model only the provider lists, in the provider's order,
## and then any id a configured connection's `fetch_models` list adds. On the gateway
## route a model no entry gives a context window takes FX's built-in size.
export pure merge(declared: List[Model], listed: List[Model], extra_ids: List[Str], gateway: Bool) -> List[Model] {
  var out: List[Model] = []
  for model in declared {
    var next = model
    for entry in listed {
      if entry.id == model.id {
        var levels = model.levels
        if !entry.levels.is_empty() { levels = entry.levels }
        var window = model.context_window
        if window == null { window = entry.context_window }
        next = Model(id: model.id, levels:, fast: entry.fast, ultrafast: entry.ultrafast, context_window: window)
      }
    }
    if gateway and next.context_window == null {
      next = {...next, context_window: gateway_context_window(next.id)}
    }
    out += [next]
  }
  for entry in listed {
    continue when has_model(out, entry.id)
    var next = entry
    if gateway and next.context_window == null {
      next = {...next, context_window: gateway_context_window(next.id)}
    }
    out += [next]
  }
  for id in extra_ids {
    continue when has_model(out, id)
    var window: Int? = null
    if gateway { window = gateway_context_window(id) }
    out += [Model(id:, levels: [], fast: false, ultrafast: false, context_window: window)]
  }
  out
}

## Build the catalog for a provider: its route and connection, the profile's declared
## models, and the provider's own list when the route or `fetch_models` asks for it. A
## failed request leaves the declared models (`ConfiguredCatalog.tla` FallbackIsDeclared),
## so the picker still opens; `note` names the catalog the rows came from.
export proc load(route: Str, endpoint: Str, fetch_models: Bool, declared: List[Model]) -> Catalog {
  var listed: List[Model] = []
  var ids: List[Str] = []
  if route == "gateway" {
    match fetch_gateway(origin_of(endpoint)) {
      Ok(found) => { listed = found }
      Err(_) => {}
    }
  } else if fetch_models {
    match fetch_model_ids(endpoint) {
      Ok(found) => { ids = found }
      Err(_) => {}
    }
  }
  Catalog(models: merge(declared, listed, ids, route == "gateway"), note: PROFILE_NOTE)
}

## The catalog model named `id`, or a bare model with no declared capabilities.
export pure model_for(catalog: Catalog, id: Str) -> Model {
  for model in catalog.models {
    if model.id == id { return model }
  }
  Model(id:, levels: [], fast: false, ultrafast: false, context_window: null)
}

## The catalog model ids in menu order.
export pure model_ids(catalog: Catalog) -> List[Str] {
  [model.id for model in catalog.models]
}
