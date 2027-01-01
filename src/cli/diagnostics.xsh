##! Read-only status and doctor reports over the configured profile; no model or network calls.

use composition.trust
use config.identity
use config.secrets as secrets
use fs
use json
use mcp.children

## One doctor check.
export type Check = {name: Str, ok: Bool, detail: Str}

type Profile = {
  present: Bool,
  valid: Bool,
  provider: Str,
  models: Map[Any],
  providers: List[Str],
  tools: List[Str],
  tools_valid: Bool,
  permission: Map[Any],
  permission_ok: Bool,
  mcp_max_children: Int,
  provider_known: Bool,
  endpoint: Str,
  protocol: Str,
  auth: Str,
  route: Str,
  connection_ok: Bool,
  error: Str,
}

const KNOWN_TOOLS = ["read_file", "write_file", "edit_file", "shell", "toolbox"]

proc empty_profile(error: Str, present: Bool) -> Profile {
  Profile(present:, valid: false, provider: "", models: {}, providers: [], tools: ["read_file"], tools_valid: true, permission: {}, permission_ok: true, mcp_max_children: 8, provider_known: false, endpoint: "", protocol: "", auth: "", route: "configured", connection_ok: false, error:)
}

proc read_settings(home: Path) -> Result[Map[Any], Error] {
  let root = fs.open_root(home)?
  let file = root.read_regular(p"settings.json", max_bytes: 65536)?
  json.decode(file.data as Str)?.require()?
}

proc load_profile(home: Path) -> Profile {
  var configured: Map[Any] = {}
  match read_settings(home) {
    Ok(found) => { configured = found }
    Err(problem) => {
      return empty_profile(problem.message, !(problem is NotFound))
    }
  }
  let provider_value = configured.get("provider") ?? null
  let provider_text = if provider_value is Str { provider_value.require(Str) ?? "" } else { "" }
  var models: Map[Any] = {}
  if let Ok(found) = (configured.get("models") ?? null).require(Map[Any]) { models = found }
  var providers = []
  if let Ok(found) = (configured.get("providers") ?? null).require(Map[Any]) {
    for key in found.keys() { providers += [key] }
  }
  var tools_valid = true
  var tools: List[Str] = ["read_file"]
  if "tools" in configured {
    tools_valid = false
    let raw_tools = configured.get("tools") ?? null
    if raw_tools is List[Any] {
      let listed = raw_tools.require(List[Any]) ?? []
      var parsed = []
      var good = !listed.is_empty()
      for item in listed {
        let name = item.require(Str) ?? ""
        if name.is_empty() or name not in KNOWN_TOOLS or name in parsed { good = false }
        parsed += [name]
      }
      tools = parsed
      tools_valid = good
    }
  }
  var permission_ok = true
  var permission: Map[Any] = {}
  if "permission" in configured {
    let raw_permission = configured.get("permission") ?? null
    if raw_permission is Map[Any] {
      permission = raw_permission.require(Map[Any]) ?? {}
      for key in permission.keys() {
        let value = permission.get(key) ?? null
        if value is Str {
          let rule = value.require(Str) ?? ""
          if rule not in ["allow", "deny", "ask"] { permission_ok = false }
        } else if !(value is Map[Any]) {
          permission_ok = false
        }
      }
    } else {
      permission_ok = false
    }
  }
  var mcp_limit = 8
  if "mcp_max_children" in configured {
    let raw_limit = configured.get("mcp_max_children") ?? null
    if raw_limit is Int {
      let limit = raw_limit
      if limit >= 1 and limit <= 16 { mcp_limit = limit }
    }
  }
  let provider_known = provider_text != "" and provider_text in providers
  var endpoint = ""
  var protocol = ""
  var auth_kind = ""
  var auth_path = ""
  if provider_known {
    if let Ok(entry) = (configured.get("providers") ?? null).require(Map[Any])?.get(provider_text)?.require(Map[Any]) {
      endpoint = (entry.get("base_url") ?? null).require(Str) ?? ""
      protocol = (entry.get("protocol") ?? null).require(Str) ?? ""
      if let Ok(auth) = (entry.get("auth") ?? null).require(Map[Any]) {
        auth_kind = (auth.get("type") ?? null).require(Str) ?? ""
        auth_path = (auth.get("path") ?? null).require(Str) ?? ""
      }
    }
  }
  let loopback = rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(endpoint)
  let route = if provider_text == "omlx" { "local" } else if provider_text == "subscription" { "responses" } else if provider_text == "stencil" { "stencil" } else if provider_text == "opencode-go" { "go" } else if provider_text == "openrouter" { "router" } else if provider_text == "gateway" { "gateway" } else { "configured" }
  let expected = if route == "gateway" { "vercel-ai-gateway" } else { "openai-chat-completions" }
  let trusted = if route == "gateway" { "https://ai-gateway.vercel.sh/v1" } else if route == "router" { "https://openrouter.ai/api/v1" } else { "" }
  var connection_ok = provider_known and loopback
  if connection_ok {
    if route == "responses" {
      connection_ok = protocol == "openai-responses" and auth_kind == "broker"
    } else if route == "stencil" {
      connection_ok = protocol == "openai-chat-completions" and auth_kind == "broker"
    } else {
      connection_ok = protocol == expected and auth_kind == "none"
    }
  }
  if provider_known and !connection_ok and auth_kind == "file" and !trusted.is_empty() and (endpoint == trusted or loopback) {
    connection_ok = protocol == expected and !auth_path.is_empty() and secrets.usable(auth_path)
  }
  Profile(present: true, valid: provider_known and connection_ok and tools_valid and permission_ok, provider: provider_text, models:, providers:, tools:, tools_valid:, permission:, permission_ok:, mcp_max_children: mcp_limit, provider_known:, endpoint:, protocol:, auth: auth_kind, route:, connection_ok:, error: "")
}

## Read-only profile summary: settings shape, MCP configuration and trust state. No inference or network.
export proc status(home: Path, workspace: Str) -> Map[Any] {
  let profile = load_profile(home)
  var servers: List[Any] = []
  var mcp_error = ""
  match children.configured(home, workspace) {
    Ok(found) => { servers = [server.name for server in found] }
    Err(problem) => { mcp_error = problem.message }
  }
  var approved = 0
  if let Ok(found) = trust.read(home) {
    if let file = found {
      if let Ok(items) = (file.fields.get("approved") ?? null).require(List[Any]) { approved = items.len() }
    }
  }
  var result: Map[Any] = {
    version: identity.VERSION,
    home: f"{home}",
    present: profile.present,
    valid: profile.valid,
    provider: profile.provider,
    models: profile.models,
    providers: profile.providers,
    tools: profile.tools,
    tools_valid: profile.tools_valid,
    permission: profile.permission,
    permission_ok: profile.permission_ok,
    mcp_max_children: profile.mcp_max_children,
    provider_known: profile.provider_known,
    endpoint: profile.endpoint,
    protocol: profile.protocol,
    auth: profile.auth,
    route: profile.route,
    connection_ok: profile.connection_ok,
    error: profile.error,
    mcp_servers: servers,
    mcp_awaits_trust: children.awaits_trust(home, workspace),
    trusted: trust.trusted(home, workspace),
    hooks_approved: approved,
  }
  if !mcp_error.is_empty() { result["mcp_error"] = mcp_error }
  result
}

proc settings_detail(profile: Profile) -> Str {
  return "settings.json loads and validates" when profile.present and profile.valid
  return f"missing {profile.error}" when !profile.present
  return profile.error when !profile.error.is_empty()
  "settings.json does not match the accepted provider, tools and permission shape"
}

## Model-free consistency checks over settings, tools, permission, MCP configuration and trust files.
export proc doctor(home: Path, workspace: Str) -> List[Check] {
  let profile = load_profile(home)
  var checks: List[Check] = []
  checks += [Check(name: "settings", ok: profile.present and profile.valid, detail: settings_detail(profile))]
  let provider_detail = if profile.provider_known { f"provider {profile.provider} is configured" } else if profile.provider.is_empty() { "no provider selected" } else { f"provider {profile.provider} is not in providers" }
  checks += [Check(name: "provider", ok: profile.provider_known, detail: provider_detail)]
  let connection_detail = if profile.connection_ok { f"{profile.route} endpoint {profile.endpoint}" } else { f"endpoint {profile.endpoint} does not match the route protocol and loopback/auth rules" }
  checks += [Check(name: "connection", ok: profile.connection_ok, detail: connection_detail)]
  let tools_detail = if profile.tools_valid { "tools list is known and unique" } else { "tools list is empty, duplicated or names an unknown tool" }
  checks += [Check(name: "tools", ok: profile.tools_valid, detail: tools_detail)]
  let permission_detail = if profile.permission_ok { "permission rules are allow, deny, ask or path maps" } else { "permission map has an invalid rule" }
  checks += [Check(name: "permission", ok: profile.permission_ok, detail: permission_detail)]
  match children.configured(home, workspace) {
    Ok(servers) => {
      let detail = if children.awaits_trust(home, workspace) { f"{servers.len()} profile MCP servers; project .mcp.json waits for folder trust" } else { f"{servers.len()} configured MCP servers" }
      checks += [Check(name: "mcp", ok: true, detail:)]
    }
    Err(problem) => { checks += [Check(name: "mcp", ok: false, detail: problem.message)] }
  }
  match trust.read(home) {
    Ok(_) => { checks += [Check(name: "trust", ok: true, detail: if trust.trusted(home, workspace) { "workspace is trusted" } else { "workspace is not trusted" })] }
    Err(problem) => { checks += [Check(name: "trust", ok: false, detail: problem.message)] }
  }
  checks
}
