##! Parse trusted profile settings and the explicit headless or ACP commands.

use config.secrets as secrets
use permission.mode as pmode
use permission.rules as permission
use session.store

## Local keyless proxies plus the loopback broker route for the ChatGPT subscription provider.
export enum Route { Local, Go, Router, Gateway, Configured, Responses, Stencil }
## Accepted effort levels: `Auto` (the model's own default, which sends no effort), the
## named levels XFX's CLI accepts, and any level name a provider catalog declares (`Named`).
export enum Effort { Auto, Low, Medium, High, ExtraHigh, Maximum, Named(Str) }
## Safe descriptions for rejected command arguments.
export error InputError = Invalid(message: Str)

## Harness version reported by `--version`, `agentInfo.version` and observation records.
export const VERSION = "0.0.21"
## Every built-in tool name; full-access interactive turns offer all of them.
export const TOOLS = ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent", "ask_user_question"]

## Render the effort at the provider boundary.
export pure effort_name(effort: Effort) -> Str {
  match effort {
    Auto => "auto"
    Low => "low"
    Medium => "medium"
    High => "high"
    ExtraHigh => "xhigh"
    Maximum => "max"
    Named(name) => name
  }
}

## Parse one supported effort name; `auto`, `adaptive` and `default` are FX's
## names for the model's own default.
export proc effort_of(name: Str) -> Result[Effort, Error] {
  match name {
    "auto" => Ok(Auto)
    "adaptive" => Ok(Auto)
    "default" => Ok(Auto)
    "low" => Ok(Low)
    "medium" => Ok(Medium)
    "high" => Ok(High)
    "xhigh" => Ok(ExtraHigh)
    "max" => Ok(Maximum)
    else => Err(InputError.Invalid("unknown --effort"))
  }
}

## Parse an effort name saved in settings or a turn config: the names `effort_of` takes,
## plus any level name a provider catalog may declare (FX's `ReasoningEffort.Name`:
## letters, digits, `-`, `_` and `.`, at most 64 bytes).
export proc effort_of_any(name: Str) -> Result[Effort, Error] {
  if let Ok(known) = effort_of(name) { return Ok(known) }
  return Err(InputError.Invalid("invalid effort")) unless rx"^[A-Za-z0-9._-]{1,64}$".matches(name)
  Ok(Named(name))
}

## Projection of a completed turn.
export enum Mode { Text, Json, Events, Acp, Interactive }
## Automatic compaction settings: enabled by default with token and journal-size thresholds.
## `threshold_tokens` is an estimate (history, system and prompt bytes divided by four); when
## omitted it is three quarters of the selected model's `model_metadata.context_window` when
## that metadata is present. `threshold_bytes` bounds the projected journal after the next
## submission; the default is three quarters of the 524288-byte session log limit.
export type Compaction = {auto: Bool, threshold_tokens: Int?, threshold_bytes: Int?}
const DEFAULT_COMPACTION = Compaction(auto: true, threshold_tokens: null, threshold_bytes: 393216)
## Validated command with provider identity and finite resource bounds.
export type Ask = {
  home: Path,
  provider: Str,
  route: Route,
  url: Str,
  model: Str,
  effort: Effort,
  prompt: Str,
  mode: Mode,
  resume: Str?,
  save: Bool,
  steps: Int,
  timeout: Duration,
  timeout_ms: Int,
  rules: permission.Scope,
  policy: Map[Any],
  permission_mode: pmode.Mode,
  workspace: Str,
  mcp_limit: Int,
  system: Str,
  tools: List[Str],
  auth_path: Str? = null,
  subagent: Subagent? = null,
  compaction: Compaction = DEFAULT_COMPACTION,
  # FX's Fast and Ultrafast speed modes, sent on the route that carries them
  # (the AI Gateway route: `providerOptions.gateway.speed` / `serviceTier`).
  fast_mode: Bool = false,
  ultrafast_mode: Bool = false,
}

## One pinned child route target: provider, its route and connection, and the pinned model and effort.
export type SubagentRoute = {provider: Str, route: Str, url: Str, model: Str, effort: Str, auth_path: Str? = null}

## Pinned child model and effort with step and time budget and optional ordered fallback routes.
export type Subagent = {model: Str, effort: Effort, steps: Int, timeout_ms: Int, routes: List[SubagentRoute] = []}

## One model a connection's `model_metadata` declares.
export type ModelMetadata = {id: Str, levels: List[Str], context_window: Int?}

## Validated ACP server settings.
export type AcpConfig = {
  home: Path,
  # Where the profile's settings.json and themes folder live (the profile home; the
  # stencil broker's session home differs from it).
  settings_home: Path,
  provider: Str,
  route: Route,
  url: Str,
  model: Str,
  effort: Effort,
  steps: Int,
  deadline_ms: Int,
  permission: Map[Any],
  permission_mode: pmode.Mode,
  log_file: Str?,
  mcp_limit: Int,
  tools: List[Str],
  auth_path: Str? = null,
  subagent: Subagent? = null,
  resume: Str? = null,
  compaction: Compaction = DEFAULT_COMPACTION,
  context_window: Int? = null,
  # The reasoning effort levels the current model declares, in settings order.
  effort_levels: List[Str] = [],
  # The effort the session chose: the `effort` setting (null when absent or `auto`),
  # else the explicit `--effort` level.
  effort_setting: Str? = null,
  # Whether the run's own `--model`, `--provider` or `FX_MODEL` chose the model
  # (FX's `runsProcessModel`): `/fast` and `/ultrafast` then apply, but do not save.
  model_override: Bool = false,
  # The saved `fast_mode` and `ultrafast_mode` settings.
  fast_mode: Bool = false,
  ultrafast_mode: Bool = false,
  # The selected connection's endpoint and its `fetch_models` switch.
  provider_endpoint: Str = "",
  fetch_models: Bool = false,
  # Every model the connection's `model_metadata` declares, in settings order, with
  # the reasoning levels and context window each declares.
  # (The TUI's provider catalog starts from these and merges the provider's own list.)
  model_metadata: List[ModelMetadata] = [],
  continue_session: Bool = false,
}

type Auth = {type: Str, path: Str? = null}
type Connection = {protocol: Str, base_url: Str, auth: Auth}
type Settings = {provider: Str, providers: Map[Connection], models: Map[Str]}

## A blank operand denotes a switch.
export type OptionSpec = {operand: Str, description: Str}

## Command-independent options accepted before ask or acp.
export proc global_options_schema() -> Map[OptionSpec] {
  {
    "--profile": OptionSpec(operand: "NAME", description: "select settings under profiles/NAME"),
  }
}

## Options shared by ask and acp.
export proc command_options_schema() -> Map[OptionSpec] {
  {
    "--provider": OptionSpec(operand: "NAME", description: "omlx, opencode-go, openrouter, gateway, subscription, stencil or an approved configured name"),
    "--model": OptionSpec(operand: "ID", description: "configured model for the selected provider"),
    "--effort": OptionSpec(operand: "LEVEL", description: "low (default), medium, high, xhigh or max"),
    "--timeout": OptionSpec(operand: "SECONDS", description: "deadline 1 to 300 seconds; ask default 10, acp default one hour"),
  }
}

## Ask-only options.
export proc ask_options_schema() -> Map[OptionSpec] {
  {
    "--resume": OptionSpec(operand: "ID", description: "resume a committed session in this workspace"),
    "--config": OptionSpec(operand: "max_agent_steps=N", description: "default 8, limited by FX_MAX_AGENT_STEPS (default 2000)"),
    "--no-save": OptionSpec(operand: "", description: "skip persistence, incompatible with --resume"),
    "--json": OptionSpec(operand: "", description: "emit one receipt instead of text"),
    "--stream-events": OptionSpec(operand: "", description: "emit JSON lines, takes precedence over --json"),
    "--no-color": OptionSpec(operand: "", description: "plain output (already the default)"),
    "--quiet": OptionSpec(operand: "", description: "suppress progress (already the default)"),
  }
}

## Every option accepted by ask, shared by parsing and help.
export proc options_schema() -> Map[OptionSpec] {
  let global = global_options_schema()
  let command = command_options_schema()
  let ask = ask_options_schema()
  {
    "--profile": global["--profile"],
    "--provider": command["--provider"],
    "--model": command["--model"],
    "--effort": command["--effort"],
    "--resume": ask["--resume"],
    "--config": ask["--config"],
    "--timeout": command["--timeout"],
    "--no-save": ask["--no-save"],
    "--json": ask["--json"],
    "--stream-events": ask["--stream-events"],
    "--no-color": ask["--no-color"],
    "--quiet": ask["--quiet"],
  }
}

## Session permission mode selected by an ACP client.
export enum SessionMode { AskSession, DenySession }

## Render a session mode for the ACP wire.
export pure session_mode_name(mode: SessionMode) -> Str {
  match mode {
    AskSession => "ask"
    DenySession => "deny"
  }
}

## Parse a session mode from the ACP wire once at the boundary.
export proc session_mode_of(text: Str) -> Result[SessionMode, Error] {
  match text {
    "ask" => Ok(AskSession)
    "deny" => Ok(DenySession)
    else => Err(InputError.Invalid("unsupported session mode"))
  }
}

## Options specific to the ACP command.
export proc acp_options_schema() -> Map[OptionSpec] {
  {
    "--log-file": OptionSpec(operand: "PATH", description: "write bounded ACP lifecycle diagnostics"),
  }
}

## Options specific to the terminal command.
export proc tui_options_schema() -> Map[OptionSpec] {
  {
    "--resume": OptionSpec(operand: "ID", description: "resume a committed session in this workspace"),
    "-c": OptionSpec(operand: "", description: "continue the workspace's remembered or latest committed session"),
    "--continue": OptionSpec(operand: "", description: "continue the workspace's remembered or latest committed session"),
    "--log-file": OptionSpec(operand: "PATH", description: "write bounded lifecycle diagnostics"),
    "--ask": OptionSpec(operand: "", description: "ask mode: prompt for each tool action the settings permission map marks ask and deny the rest"),
    "--auto": OptionSpec(operand: "", description: "auto mode: allow unset reads and workspace edits; prompt for other unset tool actions"),
    "--full-access": OptionSpec(operand: "", description: "full-access mode (the default): allow every tool action without a prompt"),
    "--yolo": OptionSpec(operand: "", description: "older name for --full-access"),
    "--permission-mode": OptionSpec(operand: "MODE", description: "ask, auto or full-access"),
  }
}

## Render a route for serialization.
export pure route_name(route: Route) -> Str {
  match route {
    Local => "local"
    Go => "go"
    Router => "router"
    Gateway => "gateway"
    Configured => "configured"
    Responses => "responses"
    Stencil => "stencil"
  }
}

## Parse a serialized route name once at the boundary.
export proc route_of_name(name: Str) -> Result[Route, Error] {
  match name {
    "local" => Ok(Local)
    "go" => Ok(Go)
    "router" => Ok(Router)
    "gateway" => Ok(Gateway)
    "configured" => Ok(Configured)
    "responses" => Ok(Responses)
    "stencil" => Ok(Stencil)
    else => Err(InputError.Invalid("unknown route"))
  }
}

proc route_of(provider: Str) -> Route {
  match provider {
    "omlx" => Local
    "opencode-go" => Go
    "openrouter" => Router
    "gateway" => Gateway
    "subscription" => Responses
    "stencil" => Stencil
    else => Configured
  }
}

## One admitted provider connection: the endpoint and an optional dedicated credential file.
export type Target = {endpoint: Str, auth_path: Str?}

## The two pinned upstream origins that may take a dedicated credential file.
export proc trusted_endpoint(route: Route) -> Str? {
  return "https://ai-gateway.vercel.sh/v1" when route == Gateway
  return "https://openrouter.ai/api/v1" when route == Router
  null
}

proc loopback_endpoint(endpoint: Str) -> Bool {
  rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(endpoint)
}

proc protocol_for(route: Route) -> Str {
  if route == Gateway { "vercel-ai-gateway" } else if route == Responses { "openai-responses" } else { "openai-chat-completions" }
}

proc connection_ok(route: Route, protocol: Str, auth: Str, endpoint: Str) -> Bool {
  let loopback = loopback_endpoint(endpoint)
  if route == Responses {
    return protocol == "openai-responses" and auth == "broker" and loopback
  }
  if route == Stencil {
    return protocol == "openai-chat-completions" and auth == "broker" and loopback
  }
  protocol == protocol_for(route) and auth == "none" and loopback
}

proc url_for(route: Route, endpoint: Str) -> Str {
  if route == Gateway { endpoint.byte_slice(0, length: endpoint.byte_len() - 3) + "/v4/ai/language-model" } else if route == Responses { endpoint + "/responses" } else { endpoint + "/chat/completions" }
}

proc number(raw: Str, bound: Int) -> Result[Int] {
  return Err(InputError.Invalid("invalid --timeout or step limit")) unless rx"^[1-9][0-9]{0,3}$".matches(raw)
  let value = raw as Int
  return Err(InputError.Invalid("--timeout or step limit too high")) when value > bound
  Ok(value)
}

proc session_home(profile: Str, profile_home: Path) -> Path {
  if profile == "stencil" and (e"XFX_BROKER_KEY" ?? "") != "" {
    return fp"{e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"}"
  }
  profile_home
}

proc load_text(home: Path) -> Result[Str, Error] {
  let root = fs.open_root(home)?
  let file = root.read_regular(p"settings.json", max_bytes: 65536)?
  Ok(file.data as Str)
}

proc load_raw(home: Path) -> Result[Map[Any], Error] {
  json.decode(load_text(home)?)?.require()
}

proc flag_of(raw: Map[Any], key: Str) -> Bool {
  if let Ok(flag) = (raw.get(key) ?? null).require(Bool) { flag } else { false }
}

proc raw_map(raw: Map[Any], key: Str) -> Result[Map[Any], Error] {
  let value = raw.get(key)?.require(Map[Any])?
  Ok(value)
}

proc permission_of(raw: Map[Any]) -> Result[Map[Any], Error] {
  return raw_map(raw, "permission") when "permission" in raw
  Ok({})
}

proc mcp_limit_of(raw: Map[Any]) -> Result[Int, Error] {
  if "mcp_max_children" in raw {
    let value = raw.get("mcp_max_children") ?? null
    if value is Int {
      let limit = value
      return Ok(limit) when limit >= 1 and limit <= 16
    }
    return Err(InputError.Invalid("invalid mcp_max_children"))
  }
  Ok(8)
}

proc tools_of(raw: Map[Any]) -> Result[List[Str], Error] {
  return Ok(["read_file"]) when "tools" not in raw
  let value = raw.get("tools") ?? null
  var items: List[Any] = []
  if let Ok(found) = value.require(List[Any]) { items = found } else { return Err(InputError.Invalid("invalid tools list")) }
  var tools: List[Str] = []
  for item in items {
    var name = ""
    if let Ok(tool_name) = item.require(Str) { name = tool_name } else { return Err(InputError.Invalid("invalid tools list")) }
    return Err(InputError.Invalid("unknown tool in tools list")) unless name in TOOLS
    return Err(InputError.Invalid("duplicate tool in tools list")) if name in tools
    tools += [name]
  }
  return Err(InputError.Invalid("empty tools list")) if tools.is_empty()
  Ok(tools)
}

# An environment variable FX reads as an override: its text trimmed, or null when it is
# unset or blank (`io_mod.envOverrideText`, so `FX_MODEL=` leaves the setting in force).
proc env_override(name: Str) -> Str? {
  let value = match name {
    "FX_HOME" => (e"FX_HOME" ?? "")
    "FX_MODEL" => (e"FX_MODEL" ?? "")
    "FX_PROVIDER" => (e"FX_PROVIDER" ?? "")
    "FX_MAX_AGENT_STEPS" => (e"FX_MAX_AGENT_STEPS" ?? "")
    else => ""
  }
  let trimmed = value.trim()
  return null when trimmed.is_empty()
  trimmed
}

## The profile settings and legacy session home for an optional profile name.
export proc home_of(profile: Str) -> Result[Path, Error] {
  let base = env_override("FX_HOME") ?? f"{e"HOME"?}/.fx"
  var home = fp"{base}"
  if !profile.is_empty() {
    return Err(InputError.Invalid("invalid profile")) unless rx"^[A-Za-z0-9_-]{1,64}$".matches(profile)
    home = home / "profiles" / profile
  }
  Ok(home)
}

# The effort a command runs at: the explicit flag's level, else the profile's `effort`
# setting (FX's model default `auto` when it has none), parsed as a saved name.
proc effort_of_settings(raw: Map[Any], explicit: Str?) -> Result[Effort, Error] {
  if let requested = explicit { return effort_of(requested) }
  return Ok(Auto) when "effort" not in raw
  guard let configured = (raw.get("effort") ?? null).require(Str) else { return Err(InputError.Invalid("invalid effort")) }
  effort_of_any(configured)
}

# The `effort` setting as the TUI names the session's wish: null when absent or FX's
# `auto` (which shows as `default`), else the saved level name.
proc effort_wish_of(raw: Map[Any]) -> Str? {
  guard "effort" in raw else { return null }
  guard let text = (raw.get("effort") ?? null).require(Str) else { return null }
  return null when text in ["auto", "adaptive", "default"]
  text
}

proc connection_of(raw: Map[Any], provider: Str, route: Route) -> Result[Target, Error] {
  let providers = raw_map(raw, "providers")?
  guard let connection = providers.get(provider) else { return Err(InputError.Invalid("invalid proxy")) }
  guard let fields = connection.require(Map[Any]) else { return Err(InputError.Invalid("invalid proxy")) }
  guard let protocol = fields.get("protocol")?.require(Str) else { return Err(InputError.Invalid("invalid proxy")) }
  guard let endpoint = fields.get("base_url")?.require(Str) else { return Err(InputError.Invalid("invalid proxy")) }
  guard let auth = fields.get("auth")?.require(Map[Any]) else { return Err(InputError.Invalid("invalid proxy")) }
  guard let kind = auth.get("type")?.require(Str) else { return Err(InputError.Invalid("invalid proxy")) }
  return Ok(Target(endpoint: endpoint, auth_path: null)) when connection_ok(route, protocol, kind, endpoint)
  return Err(InputError.Invalid("loopback proxy required")) unless kind == "file"
  guard let trusted = trusted_endpoint(route) else { return Err(InputError.Invalid("loopback proxy required")) }
  return Err(InputError.Invalid("loopback proxy required")) unless protocol == protocol_for(route) and (endpoint == trusted or loopback_endpoint(endpoint))
  guard let path = auth.get("path")?.require(Str) else { return Err(InputError.Invalid("credential key path required")) }
  match secrets.check(path) {
    Ok(_) => ()
    Err(message) => { return Err(InputError.Invalid(message)) }
  }
  Ok(Target(endpoint: endpoint, auth_path: path))
}

# The model for `provider`: `requested` from the `--model` flag must equal the profile's
# configured model; `FX_MODEL` is FX's process override and wins over the profile's choice
# (`override`), as FX's own settings precedence resolves it.
proc model_of(raw: Map[Any], provider: Str, requested: Str?, override: Bool = false) -> Result[Str, Error] {
  let models = raw_map(raw, "models")?
  guard let configured = models.get(provider)?.require(Str) else { return Err(InputError.Invalid("unconfigured --model")) }
  if override {
    guard let wanted = requested else { return Err(InputError.Invalid("unconfigured --model")) }
    return Err(InputError.Invalid("unconfigured --model")) if wanted.is_empty()
    return Ok(wanted)
  }
  let model = requested ?? configured
  return Err(InputError.Invalid("unconfigured --model")) if model.is_empty() or model != configured
  Ok(model)
}

proc approval(model: Str, effort: Effort, route: Route, credential_file: Bool) -> Result[Unit, Error] {
  let pinned = route == Router or (route == Gateway and credential_file)
  # The pin constrains a named effort; FX's default `auto` (no effort sent) is allowed.
  let effort_ok = effort in [Low, High, Maximum] or effort is Auto
  return Err(InputError.Invalid("unapproved --model or --effort")) when pinned and (model != "deepseek/deepseek-v4.1-flash-1214" or !effort_ok)
  Ok(())
}

proc subagent_of(raw: Map[Any], provider: Str, route: Route, parent_model: Str, parent_effort: Effort, target: Target) -> Result[Subagent, Error] {
  var model = parent_model
  var effort = parent_effort
  var steps = 8
  var timeout_ms = 600000
  var routes: List[SubagentRoute] = []
  if "subagent" in raw {
    guard let fields = (raw.get("subagent") ?? null).require(Map[Any]) else { return Err(InputError.Invalid("invalid subagent settings")) }
    for {key, value} in fields {
      let _ = value
      return Err(InputError.Invalid("unknown subagent setting")) unless key in ["model", "effort", "max_steps", "timeout_seconds", "routes"]
    }
    if "model" in fields {
      guard let text = (fields.get("model") ?? null).require(Str) else { return Err(InputError.Invalid("invalid subagent model")) }
      return Err(InputError.Invalid("empty subagent model")) if text.trim().is_empty()
      model = text.trim()
    }
    if "effort" in fields {
      guard let text = (fields.get("effort") ?? null).require(Str) else { return Err(InputError.Invalid("invalid subagent effort")) }
      effort = effort_of(text)?
    }
    if "max_steps" in fields {
      guard let value = (fields.get("max_steps") ?? null).require(Int) else { return Err(InputError.Invalid("invalid subagent max_steps")) }
      return Err(InputError.Invalid("invalid subagent max_steps")) unless value >= 1 and value <= 200
      steps = value
    }
    if "timeout_seconds" in fields {
      guard let value = (fields.get("timeout_seconds") ?? null).require(Int) else { return Err(InputError.Invalid("invalid subagent timeout_seconds")) }
      return Err(InputError.Invalid("invalid subagent timeout_seconds")) unless value >= 1 and value <= 3600
      timeout_ms = value * 1000
    }
    if "routes" in fields {
      guard let items = (fields.get("routes") ?? null).require(List[Any]) else { return Err(InputError.Invalid("invalid subagent routes")) }
      return Err(InputError.Invalid("invalid subagent routes")) if items.is_empty() or items.len() > 8
      guard let providers = (raw.get("providers") ?? null).require(Map[Any]) else { return Err(InputError.Invalid("invalid proxy")) }
      for item in items {
        guard let entry = item.require(Map[Any]) else { return Err(InputError.Invalid("invalid subagent route")) }
        for {key, value} in entry {
          let _ = value
          return Err(InputError.Invalid("unknown subagent route setting")) unless key in ["provider", "model", "effort"]
        }
        guard let name = (entry.get("provider") ?? null).require(Str) else { return Err(InputError.Invalid("invalid subagent route provider")) }
        return Err(InputError.Invalid("unknown subagent route provider")) unless name in providers
        guard let raw_model = (entry.get("model") ?? null).require(Str) else { return Err(InputError.Invalid("invalid subagent route model")) }
        let route_model = raw_model.trim()
        return Err(InputError.Invalid("empty subagent route model")) if route_model.is_empty()
        return Err(InputError.Invalid("invalid subagent route model")) if route_model.byte_len() > 200
        guard let raw_effort = (entry.get("effort") ?? null).require(Str) else { return Err(InputError.Invalid("invalid subagent route effort")) }
        let route_effort = effort_of(raw_effort)?
        let route_chosen = route_of(name)
        let route_target = connection_of(raw, name, route_chosen)?
        approval(route_model, route_effort, route_chosen, route_target.auth_path != null)?
        routes += [SubagentRoute(provider: name, route: route_name(route_chosen), url: url_for(route_chosen, route_target.endpoint), model: route_model, effort: effort_name(route_effort), auth_path: route_target.auth_path)]
      }
    }
  }
  approval(model, effort, route, target.auth_path != null)?
  Ok(Subagent(model:, effort:, steps:, timeout_ms:, routes:))
}

# The reasoning effort levels one `model_metadata` entry declares, as the object keys of
# `reasoning_efforts` in the settings file's order (FX's `reasoning_efforts` order).
# An absent or malformed entry declares none, as FX's configured provider validates the
# same shape only on its own parse path.
proc levels_at(text: Str, path: List[Union[Str, Int]]) -> List[Str] {
  match json.declared_keys(text, path) {
    Ok(keys) => keys
    Err(_) => []
  }
}

# The declared reasoning levels of `model` on `provider`, in settings order.
proc effort_levels_of(text: Str, provider: Str, model: Str) -> List[Str] {
  levels_at(text, ["providers", provider, "model_metadata", model, "reasoning_efforts"])
}

# Every `model_metadata` entry `provider` declares, in settings order, with its reasoning
# levels and context window: the declared half of the TUI's provider catalog.
proc model_metadata_of(raw: Map[Any], text: Str, provider: Str) -> Result[List[ModelMetadata], Error] {
  var out: List[ModelMetadata] = []
  for id in levels_at(text, ["providers", provider, "model_metadata"]) {
    let levels = levels_at(text, ["providers", provider, "model_metadata", id, "reasoning_efforts"])
    let window = context_window_of(raw, provider, id)?
    out += [ModelMetadata(id:, levels:, context_window: window)]
  }
  Ok(out)
}

proc context_window_of(raw: Map[Any], provider: Str, model: Str) -> Result[Int?, Error] {
  guard let providers = (raw.get("providers") ?? null).require(Map[Any]) else { return Ok(null) }
  guard let connection = (providers.get(provider) ?? null).require(Map[Any]) else { return Ok(null) }
  guard let metadata = (connection.get("model_metadata") ?? null).require(Map[Any]) else { return Ok(null) }
  return Ok(null) unless model in metadata
  guard let fields = (metadata.get(model) ?? null).require(Map[Any]) else { return Err(InputError.Invalid("invalid model_metadata context_window")) }
  return Ok(null) unless "context_window" in fields
  guard let window = (fields.get("context_window") ?? null).require(Int) else { return Err(InputError.Invalid("invalid model_metadata context_window")) }
  return Err(InputError.Invalid("invalid model_metadata context_window")) unless window >= 1
  Ok(window)
}

proc compaction_of(raw: Map[Any], provider: Str, model: Str) -> Result[Compaction, Error] {
  var auto = true
  var threshold_tokens = null
  var threshold_bytes: Int? = store.MAX_LOG * 3 / 4
  if "compaction" in raw {
    guard let fields = (raw.get("compaction") ?? null).require(Map[Any]) else { return Err(InputError.Invalid("invalid compaction settings")) }
    for {key, value} in fields {
      let _ = value
      return Err(InputError.Invalid("unknown compaction setting")) unless key in ["auto", "threshold_tokens", "threshold_bytes"]
    }
    if "auto" in fields {
      guard let flag = (fields.get("auto") ?? null).require(Bool) else { return Err(InputError.Invalid("invalid compaction auto")) }
      auto = flag
    }
    if "threshold_tokens" in fields {
      guard let tokens = (fields.get("threshold_tokens") ?? null).require(Int) else { return Err(InputError.Invalid("invalid compaction threshold_tokens")) }
      return Err(InputError.Invalid("invalid compaction threshold_tokens")) unless tokens >= 1 and tokens <= 10000000
      threshold_tokens = tokens
    }
    if "threshold_bytes" in fields {
      guard let count = (fields.get("threshold_bytes") ?? null).require(Int) else { return Err(InputError.Invalid("invalid compaction threshold_bytes")) }
      return Err(InputError.Invalid("invalid compaction threshold_bytes")) unless count >= 1 and count <= store.MAX_LOG
      threshold_bytes = count
    }
  }
  if threshold_tokens == null {
    if let window = context_window_of(raw, provider, model)? {
      threshold_tokens = window * 3 / 4
      if threshold_tokens == 0 { threshold_tokens = 1 }
    }
  }
  Ok(Compaction(auto:, threshold_tokens:, threshold_bytes:))
}

## Reject unknown options, ambiguous selection and any credential-bearing configuration.
export proc parse(words: List[Str]) -> Result[Ask, Error] {
  return Err(InputError.Invalid("missing ask command")) if words.is_empty()
  var i = 0
  var profile = ""
  if words[0] == "--profile" {
    return Err(InputError.Invalid("missing profile")) unless words.len() >= 3
    return Err(InputError.Invalid("empty profile")) if words[1].is_empty()
    profile = words[1]
    i = 2
  }
  return Err(InputError.Invalid("expected ask")) unless words[i] == "ask"
  i += 1
  let schema = options_schema()
  var options: Map[Str] = {}
  while i < words.len() and words[i].starts_with("--") {
    let key = words[i]
    i += 1
    break when key == "--"
    return Err(InputError.Invalid("duplicate flag")) if key in options
    return Err(InputError.Invalid("unknown ask option")) unless key in schema
    if schema[key].operand.is_empty() {
      options[key] = ""
    } else {
      return Err(InputError.Invalid("expected a value for the ask option")) unless i < words.len()
      options[key] = words[i]
      i += 1
    }
  }
  return Err(InputError.Invalid("expected one prompt")) unless i + 1 == words.len() and !words[i].trim().is_empty()
  let save = "--no-save" not in options
  return Err(InputError.Invalid("--resume conflicts with --no-save")) if !save and "--resume" in options
  return Err(InputError.Invalid("duplicate profile")) if !profile.is_empty() and "--profile" in options
  return Err(InputError.Invalid("empty profile")) if "--profile" in options and options["--profile"].is_empty()
  profile = options.get("--profile") ?? profile
  let profile_home = home_of(profile)?
  let raw = load_raw(profile_home)?
  let home = session_home(profile, profile_home)
  let settings = raw.require(Settings)?
  var provider = settings.provider
  if "--provider" in options {
    provider = options["--provider"]
  } else if let value = env_override("FX_PROVIDER") {
    provider = value
  }
  return Err(InputError.Invalid("unknown --provider")) unless provider in settings.providers
  let route = route_of(provider)
  return Err(InputError.Invalid("Gateway requires explicit selection")) if route == Gateway and "--provider" not in options
  let target = connection_of(raw, provider, route)?
  var requested = null
  var from_env = false
  if "--model" in options {
    requested = options["--model"]
  } else if let value = env_override("FX_MODEL") {
    requested = value
    from_env = true
  }
  let model = model_of(raw, provider, requested, from_env)?
  let explicit_effort: Str? = if "--effort" in options { options["--effort"] } else { null }
  let effort = effort_of_settings(raw, explicit_effort)?
  approval(model, effort, route, target.auth_path != null)?
  let mode = if "--stream-events" in options { Events } else if "--json" in options { Json } else { Text }
  var limit_text = "2000"
  if let Ok(value) = e"FX_MAX_AGENT_STEPS" { limit_text = value }
  let limit = number(limit_text, 2000)?
  var steps = if limit < 8 { limit } else { 8 }
  if "--config" in options {
    let spec = options["--config"]
    let pair = spec.split("=")
    return Err(InputError.Invalid("unsupported --config")) unless pair.len() == 2 and pair[0] == "max_agent_steps"
    steps = number(pair[1], limit)?
  }
  let timeout_text = if "--timeout" in options { options["--timeout"] } else { "10" }
  let seconds = number(timeout_text, 300)?
  let resume: Str? = if "--resume" in options { options["--resume"] } else { null }
  let policy = permission_of(raw)?
  let rules = permission.decode(policy.get("read") ?? "deny")
  let mcp_limit = mcp_limit_of(raw)?
  let tools = tools_of(raw)?
  let subagent = subagent_of(raw, provider, route, model, effort, target)?
  let compaction = compaction_of(raw, provider, model)?
  Ok(Ask(home:, provider:, route:, url: url_for(route, target.endpoint), model:, effort:, prompt: words[i], mode:, resume:, save:, steps:, timeout: seconds * 1s, timeout_ms: seconds * 1000, rules:, policy:, permission_mode: pmode.Ask, workspace: "", mcp_limit:, system: "", tools:, auth_path: target.auth_path, subagent: subagent, compaction:))
}

proc choose_mode(selected: pmode.Mode?, mode: pmode.Mode) -> Result[pmode.Mode, Error] {
  return Err(InputError.Invalid("conflicting permission mode options")) when selected != null
  Ok(mode)
}

# The permission mode a service command's explicit flags pick, or null when none did.
proc explicit_permission_mode(command_name: Str, values: Map[Str]) -> Result[pmode.Mode?, Error] {
  return Ok(null) unless command_name == "tui"
  var selected: pmode.Mode? = null
  if "--ask" in values { selected = choose_mode(selected, pmode.Ask)? }
  if "--auto" in values { selected = choose_mode(selected, pmode.Auto)? }
  if "--full-access" in values { selected = choose_mode(selected, pmode.FullAccess)? }
  if "--yolo" in values { selected = choose_mode(selected, pmode.FullAccess)? }
  if "--permission-mode" in values {
    guard let found = pmode.mode_of(values["--permission-mode"]) else { return Err(InputError.Invalid("unknown permission mode")) }
    selected = choose_mode(selected, found)?
  }
  Ok(selected)
}

# The permission mode a service command starts in: acp stays settings-driven ask; tui starts
# in the saved `permission_mode` setting when the profile has one, and in FX's full access
# on a fresh profile or when an explicit flag picks another mode.
proc service_permission_mode(command_name: Str, explicit: pmode.Mode?, raw: Map[Any]) -> Result[pmode.Mode, Error] {
  return Ok(pmode.Ask) unless command_name == "tui"
  if let chosen = explicit { return Ok(chosen) }
  if "permission_mode" in raw {
    guard let configured = (raw.get("permission_mode") ?? null).require(Str) else { return Err(InputError.Invalid("invalid permission_mode")) }
    guard let saved = pmode.mode_of(configured) else { return Err(InputError.Invalid("invalid permission_mode")) }
    return Ok(saved)
  }
  Ok(pmode.FullAccess)
}

proc parse_service(words: List[Str], command_name: Str) -> Result[AcpConfig, Error] {
  return Err(InputError.Invalid(f"missing {command_name} command")) if words.is_empty()
  var i = 0
  var profile = ""
  if words[0] == "--profile" {
    return Err(InputError.Invalid("missing profile")) unless words.len() >= 3
    return Err(InputError.Invalid("empty profile")) if words[1].is_empty()
    profile = words[1]
    i = 2
  }
  return Err(InputError.Invalid(f"expected {command_name}")) unless i < words.len() and words[i] == command_name
  i += 1
  var values: Map[Str] = {}
  let command = command_options_schema()
  let service = if command_name == "tui" { tui_options_schema() } else { acp_options_schema() }
  while i < words.len() {
    let key = words[i]
    i += 1
    return Err(InputError.Invalid(f"unknown {command_name} option")) unless key in command or key in service
    return Err(InputError.Invalid(f"duplicate {command_name} option")) if key in values
    if key in service and service[key].operand.is_empty() {
      values[key] = ""
      continue
    }
    return Err(InputError.Invalid(f"expected a value for the {command_name} option")) unless i < words.len()
    values[key] = words[i]
    i += 1
  }
  let explicit_permission = explicit_permission_mode(command_name, values)?
  var resume = null
  if "--resume" in values {
    let wanted = values["--resume"]
    return Err(InputError.Invalid("invalid --resume session id")) unless rx"^[0-9a-f]{32}$".matches(wanted) or rx"^[A-Za-z0-9_-]{12}$".matches(wanted)
    resume = wanted
  }
  let continue_session = "-c" in values or "--continue" in values
  return Err(InputError.Invalid("--continue conflicts with --resume")) if continue_session and resume != null
  let profile_home = home_of(profile)?
  let raw = load_raw(profile_home)?
  let permission_mode = service_permission_mode(command_name, explicit_permission, raw)?
  let home = session_home(profile, profile_home)
  let settings = raw.require(Settings)?
  var provider = settings.provider
  if "--provider" in values {
    provider = values["--provider"]
  } else if let value = env_override("FX_PROVIDER") {
    provider = value
  }
  return Err(InputError.Invalid("unknown --provider")) unless provider in settings.providers
  let route = route_of(provider)
  let target = connection_of(raw, provider, route)?
  var requested_model = null
  var from_env_model = false
  if "--model" in values {
    requested_model = values["--model"]
  } else if let value = env_override("FX_MODEL") {
    requested_model = value
    from_env_model = true
  }
  let model = model_of(raw, provider, requested_model, from_env_model)?
  let explicit_effort: Str? = if "--effort" in values { values["--effort"] } else { null }
  let effort = effort_of_settings(raw, explicit_effort)?
  approval(model, effort, route, target.auth_path != null)?
  var limit = 2000
  if "max_agent_steps" in raw {
    let configured = raw.get("max_agent_steps") ?? null
    return Err(InputError.Invalid("invalid step limit")) unless configured is Int
    limit = configured
  }
  if let env_limit = env_override("FX_MAX_AGENT_STEPS") {
    let parsed = number(env_limit, 2000)?
    limit = if parsed < limit { parsed } else { limit }
  }
  return Err(InputError.Invalid("invalid step limit")) unless limit >= 1 and limit <= 2000
  var deadline = 3600000
  if "--timeout" in values {
    deadline = number(values["--timeout"], 300)? * 1000
  }
  let permission = permission_of(raw)?
  let mcp_limit = mcp_limit_of(raw)?
  let tools = tools_of(raw)?
  var log_file = null
  if "--log-file" in values { log_file = values["--log-file"] }
  if log_file != null and log_file.is_empty() { return Err(InputError.Invalid("empty log path")) }
  if log_file != null and log_file.byte_len() > 4096 { return Err(InputError.Invalid("invalid log path")) }
  let subagent = subagent_of(raw, provider, route, model, effort, target)?
  let compaction = compaction_of(raw, provider, model)?
  let context_window = context_window_of(raw, provider, model)?
  let text = load_text(profile_home)?
  let effort_levels = effort_levels_of(text, provider, model)
  let model_metadata = model_metadata_of(raw, text, provider)?
  let effort_setting = if explicit_effort != null and !(effort is Auto) { effort_name(effort) } else { effort_wish_of(raw) }
  let model_override = from_env_model or "--model" in values or "--provider" in values or env_override("FX_PROVIDER") != null
  let connection = (raw_map(raw, "providers")?.get(provider) ?? null).require(Map[Any])?
  let fetch_models = flag_of(connection, "fetch_models")
  Ok(AcpConfig(home:, settings_home: profile_home, provider:, route:, url: url_for(route, target.endpoint), model:, effort:, steps: limit, deadline_ms: deadline, permission:, permission_mode:, log_file:, resume:, mcp_limit:, tools:, auth_path: target.auth_path, subagent:, compaction:, context_window:, effort_levels:, effort_setting:, model_override:, fast_mode: flag_of(raw, "fast_mode"), ultrafast_mode: flag_of(raw, "ultrafast_mode"), provider_endpoint: target.endpoint, fetch_models:, model_metadata:, continue_session:))
}

## Parse the ACP command from trusted profile settings and explicit flags.
export proc parse_acp(words: List[Str]) -> Result[AcpConfig, Error] {
  parse_service(words, "acp")
}

## Parse the terminal command from trusted profile settings and explicit flags.
export proc parse_tui(words: List[Str]) -> Result[AcpConfig, Error] {
  parse_service(words, "tui")
}

## One observation request over the session stores.
export type ObserveCommand = {profile: Str, store: Str?, session: Str?, xd_store: Str?}

## Parse the read-only observe command and its optional store selectors.
export proc parse_observe(words: List[Str]) -> Result[ObserveCommand, Error] {
  return Err(InputError.Invalid("missing observe command")) if words.is_empty()
  var i = 0
  var profile = ""
  if words[0] == "--profile" {
    return Err(InputError.Invalid("missing profile")) unless words.len() >= 3
    return Err(InputError.Invalid("empty profile")) if words[1].is_empty()
    profile = words[1]
    i = 2
  }
  return Err(InputError.Invalid("expected observe")) unless i < words.len() and words[i] == "observe"
  i += 1
  var store: Str? = null
  var session: Str? = null
  var xd_store: Str? = null
  while i < words.len() {
    let flag = words[i]
    i += 1
    continue when flag == "--json"
    return Err(InputError.Invalid("unknown observe option")) unless flag in ["--store", "--session", "--xd-store"]
    return Err(InputError.Invalid("expected a value for the observe option")) unless i < words.len()
    let value = words[i]
    i += 1
    return Err(InputError.Invalid("empty observe option value")) when value.is_empty()
    if flag == "--store" { store = value } else if flag == "--session" { session = value } else { xd_store = value }
  }
  Ok(ObserveCommand(profile:, store:, session:, xd_store:))
}

## What `xfx trust` does with the current workspace.
export enum TrustAction: Str { Trust = "trust", Forget = "forget", Check = "status" }

## One trust command: the profile home and folder it concerns.
export type TrustCommand = {home: Path, workspace: Str, action: TrustAction}

## Parse the trust command from the optional profile and one verb.
export proc parse_trust(words: List[Str]) -> Result[TrustCommand, Error] {
  return Err(InputError.Invalid("missing trust command")) if words.is_empty()
  var i = 0
  var profile = ""
  if words[0] == "--profile" {
    return Err(InputError.Invalid("missing profile")) unless words.len() >= 3
    return Err(InputError.Invalid("empty profile")) if words[1].is_empty()
    profile = words[1]
    i = 2
  }
  return Err(InputError.Invalid("expected trust")) unless i < words.len() and words[i] == "trust"
  i += 1
  var action = Trust
  var seen = false
  while i < words.len() {
    let flag = words[i]
    i += 1
    return Err(InputError.Invalid("unknown trust option")) unless flag in ["--forget", "--status"]
    return Err(InputError.Invalid("duplicate trust option")) if seen
    seen = true
    action = if flag == "--forget" { Forget } else { Check }
  }
  Ok(TrustCommand(home: home_of(profile)?, workspace: f"{fs.cwd()?.resolve()?}", action:))
}
