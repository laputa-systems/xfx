##! Parse trusted profile settings and the explicit headless command.

use permission.rules as permission

## Only local keyless proxy connections are admitted.
export enum Route { Local, Go, Router, Gateway }
## Projection of a completed turn.
export enum Mode { Text, Json, Events }
## Validated command with provider identity and finite resource bounds.
export type Ask = {home: Path, provider: Str, route: Route, url: Str, model: Str, effort: Str, prompt: Str, mode: Mode, resume: Str?, save: Bool, steps: Int, timeout: Duration, rules: permission.Scope}
type Auth = {type: Str}
type Connection = {protocol: Str, base_url: Str, auth: Auth}
type Settings = {provider: Str, providers: Map[Connection], models: Map[Str], permission: Map[Any]}

## A blank operand denotes a switch.
export type OptionSpec = {operand: Str, description: Str}

## Argument values and descriptions shared by parsing and help.
export proc options_schema() -> Map[OptionSpec] {
  {
    "--profile": OptionSpec(operand: "NAME", description: "select settings under profiles/NAME"),
    "--provider": OptionSpec(operand: "NAME", description: "omlx, opencode-go, openrouter or gateway"),
    "--model": OptionSpec(operand: "ID", description: "configured model for the selected provider"),
    "--effort": OptionSpec(operand: "LEVEL", description: "low (default), medium, high, xhigh or max"),
    "--resume": OptionSpec(operand: "ID", description: "resume a committed session in this workspace"),
    "--config": OptionSpec(operand: "max_agent_steps=N", description: "default 8, limited by FX_MAX_AGENT_STEPS (default 2000)"),
    "--timeout": OptionSpec(operand: "SECONDS", description: "deadline 1 to 300, default 10"),
    "--no-save": OptionSpec(operand: "", description: "skip persistence, incompatible with --resume"),
    "--json": OptionSpec(operand: "", description: "emit one receipt instead of text"),
    "--stream-events": OptionSpec(operand: "", description: "emit JSON lines, takes precedence over --json"),
    "--no-color": OptionSpec(operand: "", description: "plain output (already the default)"),
    "--quiet": OptionSpec(operand: "", description: "suppress progress (already the default)"),
  }
}

proc number(raw: Str, bound: Int) -> Result[Int] {
  fail "invalid limit" unless rx"^[1-9][0-9]{0,3}$".matches(raw)
  let value = raw as Int
  fail "limit too high" when value > bound
  Ok(value)
}

## Reject unknown options, ambiguous selection and any credential-bearing configuration.
export proc parse(words: List[Str]) -> Result[Ask, Error] {
  var i = 0
  var profile = ""
  if words[0] == "--profile" {
    fail "missing profile" unless words.len() >= 3
    fail "empty profile" if words[1].is_empty()
    profile = words[1]
    i = 2
  }
  fail "expected ask" unless words[i] == "ask"
  i += 1
  let schema = options_schema()
  var options: Map[Str] = {}
  while i < words.len() and words[i].starts_with("--") {
    let key = words[i]
    i += 1
    break when key == "--"
    fail "duplicate flag" if key in options
    fail "unknown ask option" unless key in schema
    if schema[key].operand.is_empty() {
      options[key] = ""
    } else {
      fail "expected a value for the ask option" unless i < words.len()
      options[key] = words[i]
      i += 1
    }
  }
  fail "expected one prompt" unless i + 1 == words.len() and !words[i].trim().is_empty()
  let save = "--no-save" not in options
  fail "resume requires saving" if !save and "--resume" in options
  fail "duplicate profile" if !profile.is_empty() and "--profile" in options
  fail "empty profile" if "--profile" in options and options["--profile"].is_empty()
  profile = options.get("--profile") ?? profile
  let base = e"FX_HOME" ?? f"{e"HOME"?}/.fx"
  var home = fp"{base}"
  if !profile.is_empty() {
    fail "invalid profile" unless rx"^[A-Za-z0-9_-]{1,64}$".matches(profile)
    home = home / "profiles" / profile
  }
  let root = fs.open_root(home)?
  let file = root.read_regular(p"settings.json", max_bytes: 65536)?
  let cfg = json.decode(file.data as Str)?.require(Settings)?
  let provider = options.get("--provider") ?? e"FX_PROVIDER" ?? cfg.provider
  let route = match provider {
    "omlx" => Local
    "opencode-go" => Go
    "openrouter" => Router
    "gateway" => Gateway
    else => { fail "unknown provider" }
  }
  fail "Gateway requires explicit selection" if route == Gateway and "--provider" not in options
  let connection = cfg.providers.get(provider)?
  let protocol = if route == Gateway { "vercel-ai-gateway" } else { "openai-chat-completions" }
  fail "invalid proxy" unless connection.protocol == protocol and connection.auth.type == "none"
  let endpoint = connection.base_url
  fail "loopback proxy required" unless rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(endpoint)
  let url = if route == Gateway { endpoint.byte_slice(0, length: endpoint.byte_len() - 3) + "/v4/ai/language-model" } else { endpoint + "/chat/completions" }
  let model = options.get("--model") ?? e"FX_MODEL" ?? cfg.models.get(provider)?
  fail "unconfigured model" unless !model.is_empty() and cfg.models.get(provider)? == model
  let effort = options.get("--effort") ?? "low"
  fail "unknown effort" unless effort in ["low", "medium", "high", "xhigh", "max"]
  fail "unapproved route" if route == Router and (model != "deepseek/deepseek-v4.1-flash-1214" or effort not in ["low", "high", "max"])
  let mode = if "--stream-events" in options { Events } else if "--json" in options { Json } else { Text }
  let limit = number(e"FX_MAX_AGENT_STEPS" ?? "2000", 2000)?
  var steps = if limit < 8 { limit } else { 8 }
  if let Ok(spec) = options.get("--config") {
    let pair = spec.split("=")
    fail "unsupported config" unless pair.len() == 2 and pair[0] == "max_agent_steps"
    steps = number(pair[1], limit)?
  }
  let seconds = number(options.get("--timeout") ?? "10", 300)?
  let resume = if "--resume" in options { options["--resume"] } else { null }
  let rules = permission.decode(cfg.permission.get("read") ?? "deny")
  Ok(Ask(home:, provider:, route:, url:, model:, effort:, prompt: words[i], mode:, resume:, save:, steps:, timeout: seconds * 1s, rules:))
}
