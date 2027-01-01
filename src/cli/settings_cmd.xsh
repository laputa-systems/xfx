##! Generate profile settings.json from a shared typed policy document.

use fs
use json
use process

const GENERATOR_SCHEMA = "xfx.settings.generate/v1"

const TIERS = ["scout", "mechanic", "worker", "expert"]
const ROUTE_PROTOCOLS: Map[Str] = {
  omlx: "openai-chat-completions",
  opencode_go: "openai-chat-completions",
  openrouter: "openai-chat-completions",
  gateway: "vercel-ai-gateway",
}
const KNOWN_TOOLS = ["read_file", "write_file", "edit_file", "shell", "toolbox"]
const READ_ONLY_TOOLS = ["read_file"]
const WRITER_TOOLS = ["read_file", "write_file", "edit_file", "shell"]
const EFFORTS = ["low", "medium", "high", "xhigh", "max"]

proc usage() {
  print "Usage: xfx settings generate --tier NAME --policy PATH [--endpoint URL] [--json] [--interactive]"
  print "Generate profile settings.json for one policy tier."
  print "  --tier NAME     scout, mechanic, worker or expert"
  print "  --policy PATH   JSON policy file with xfxWorker.tiers.<tier>"
  print "  --endpoint URL  loopback provider endpoint, e.g. http://127.0.0.1:4100/v1"
  print "  --json          print the settings object on one line"
  print "  --interactive   interactive profile: add the toolbox tool and interactive permissions"
}

pure loopback_endpoint(endpoint: Str) -> Bool {
  rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/v1$".matches(endpoint)
}

pure protocol_for(provider: Str) -> Str? {
  return "openai-chat-completions" when provider == "opencode-go"
  ROUTE_PROTOCOLS.get(provider) ?? null
}

pure default_tools(tier: Str) -> List[Str] {
  if tier == "scout" { READ_ONLY_TOOLS } else { WRITER_TOOLS }
}

pure permission_map(tier: Str, interactive: Bool) -> Map[Any] {
  if interactive {
    return {
      "*": "deny", read: "allow", edit: "ask", bash: "ask", shell: "ask", terminal: "ask",
      subagent: "deny", toolbox: "allow", web_fetch: "deny", web_search: "deny",
    }
  }
  if tier == "scout" {
    return {
      "*": "deny", read: "allow", edit: "deny", bash: "deny", shell: "deny", terminal: "deny",
      subagent: "deny", toolbox: "deny", web_fetch: "deny", web_search: "deny",
    }
  }
  {
    "*": "deny", read: "allow", edit: "allow", bash: "ask", shell: "ask", terminal: "ask",
    subagent: "deny", toolbox: "deny", web_fetch: "deny", web_search: "deny",
  }
}

pure tools_for(tier: Str, declared: Any, interactive: Bool) -> Result[List[Str], Error] {
  var tools = default_tools(tier)
  if declared != null {
    guard let items = declared.require(List[Any]) else { return Err(error.failure("tier tools must be a list of names")) }
    var found = []
    for item in items {
      guard let name = item.require(Str) else { return Err(error.failure("tier tools must be a list of names")) }
      guard name in KNOWN_TOOLS else { return Err(error.failure(f"unknown tool in tier tools: {name}")) }
      return Err(error.failure(f"duplicate tool in tier tools: {name}")) if name in found
      found += [name]
    }
    return Err(error.failure("empty tier tools list")) if found.is_empty()
    tools = found
  }
  if interactive and "toolbox" not in tools { tools += ["toolbox"] }
  Ok(tools)
}

proc generate(words: List[Str]) -> Result[Map[Any], Error] {
  var tier = ""
  var policy_path = ""
  var endpoint = ""
  var interactive = false
  var i = 0
  while i < words.len() {
    let word = words[i]
    if word == "--json" {
      i += 1
    } else if word == "--interactive" {
      interactive = true
      i += 1
    } else if word in ["--tier", "--policy", "--endpoint"] {
      guard i + 1 < words.len() else { return Err(error.failure(f"missing value for {word}")) }
      let value = words[i + 1]
      guard !value.is_empty() else { return Err(error.failure(f"empty value for {word}")) }
      if word == "--tier" { tier = value } else if word == "--policy" { policy_path = value } else { endpoint = value }
      i += 2
    } else {
      return Err(error.failure(f"unknown settings option: {word}"))
    }
  }
  guard !tier.is_empty() else { return Err(error.failure("missing --tier")) }
  guard tier in TIERS else { return Err(error.failure(f"unknown tier: {tier}")) }
  guard !policy_path.is_empty() else { return Err(error.failure("missing --policy")) }
  let resolved = fp"{policy_path}".resolve()?
  let root = fs.open_root(resolved.parent())?
  guard let relative = fp"{resolved.name()}".require(RelPath) else { return Err(error.failure("invalid policy file name")) }
  let file = root.read_regular(relative, max_bytes: 1048576)?
  let document = json.decode(file.data as Str)?.require(Map[Any])?
  guard let worker = (document.get("xfxWorker") ?? null).require(Map[Any]) else { return Err(error.failure("policy has no xfxWorker object")) }
  guard let tiers = worker.get("tiers")?.require(Map[Any]) else { return Err(error.failure("policy xfxWorker has no tiers object")) }
  return Err(error.failure(f"policy has no tier {tier}")) unless tier in tiers
  guard let spec = tiers.get(tier)?.require(Map[Any]) else { return Err(error.failure(f"invalid tier {tier}")) }
  guard let provider = spec.get("provider")?.require(Str) else { return Err(error.failure(f"tier {tier} has no provider")) }
  guard let model = spec.get("model")?.require(Str) else { return Err(error.failure(f"tier {tier} has no model")) }
  guard let effort = spec.get("effort")?.require(Str) else { return Err(error.failure(f"tier {tier} has no effort")) }
  return Err(error.failure(f"empty model for tier {tier}")) if model.is_empty()
  return Err(error.failure(f"unknown effort for tier {tier}: {effort}")) unless effort in EFFORTS
  let tools = tools_for(tier, spec.get("tools") ?? null, interactive)?
  let permission = permission_map(tier, interactive)
  var connection: Map[Any] = {}
  if provider == "subscription" {
    return Err(error.failure("subscription route takes no --endpoint")) if !endpoint.is_empty() and !loopback_endpoint(endpoint)
    let base = if endpoint.is_empty() { "http://127.0.0.1:0/v1" } else { endpoint }
    connection = {protocol: "openai-responses", base_url: base, auth: {type: "broker"}}
  } else if provider == "stencil" {
    return Err(error.failure("stencil route takes no --endpoint")) if !endpoint.is_empty() and !loopback_endpoint(endpoint)
    let base = if endpoint.is_empty() { "http://127.0.0.1:0/v1" } else { endpoint }
    connection = {protocol: "openai-chat-completions", base_url: base, auth: {type: "broker"}}
  } else {
    guard let protocol = protocol_for(provider) else { return Err(error.failure(f"unsupported provider route for settings generation: {provider}")) }
    return Err(error.failure(f"missing --endpoint for provider {provider}")) if endpoint.is_empty()
    return Err(error.failure(f"non-loopback endpoint: {endpoint}")) unless loopback_endpoint(endpoint)
    connection = {protocol: protocol, base_url: endpoint, auth: {type: "none"}}
  }
  Ok({
    schema: GENERATOR_SCHEMA,
    provider: provider,
    models: {[provider]: model},
    providers: {[provider]: connection},
    effort: effort,
    tools: tools,
    permission: permission,
    interactive: interactive,
  })
}

## Run one settings command.
export proc dispatch(words: List[Str]) {
  var rest = if !words.is_empty() and words[0] == "settings" { words[1..] } else if words.len() >= 3 and words[0] == "--profile" and words[2] == "settings" { words[2..] } else { words }
  if !rest.is_empty() and rest[0] == "settings" { rest = rest[1..] }
  if rest.is_empty() or rest[0] in ["-h", "--help"] {
    usage()
    return
  }
  if rest[0] != "generate" {
    eprint f"xfx settings: expected generate. Check xfx settings --help"
    exit 2
  }
  let options = rest[1..]
  if "-h" in options or "--help" in options {
    usage()
    return
  }
  match generate(options) {
    Err(problem) => {
      eprint f"xfx settings generate: {problem.message}"
      exit 2
    }
    Ok(settings) => {
      let pretty = "--json" not in options
      let text = if pretty { json.encode(settings, pretty: true)? } else { json.encode(settings)? }
      print $text
    }
  }
}
