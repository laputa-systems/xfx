##! Read-only commands: version, help, status, doctor and trust.

use cli.diagnostics
use cli.help
use cli.text
use composition.trust
use config.identity
use fs
use io
use json
use process

type StatusCommand = {profile: Str, action: Str, json: Bool}

proc run_trust(cmd: identity.TrustCommand) {
  match cmd.action {
    identity.Trust => {
      let changed = trust.trust(cmd.home, cmd.workspace) ?? { eprint f"xfx: trust failed ({.message})"; exit 1 }
      if changed { print f"xfx: trusted {cmd.workspace}" } else { print f"xfx: already trusted {cmd.workspace}" }
    }
    identity.Forget => {
      let changed = trust.forget(cmd.home, cmd.workspace) ?? { eprint f"xfx: trust failed ({.message})"; exit 1 }
      if changed { print f"xfx: untrusted {cmd.workspace}" } else { print f"xfx: not trusted {cmd.workspace}" }
    }
    identity.Check => {
      if trust.trusted(cmd.home, cmd.workspace) { print "trusted" } else { print "untrusted" }
    }
  }
}

proc status_command(words: List[Str]) -> Result[StatusCommand, Error] {
  var i = 0
  var profile = ""
  if !words.is_empty() and words[0] == "--profile" {
    return Err(error.failure("missing profile")) unless words.len() >= 2 and !words[1].is_empty()
    profile = words[1]
    i = 2
  }
  return Err(error.failure("expected status or doctor")) unless i < words.len() and words[i] in ["status", "doctor"]
  let action = words[i]
  i += 1
  var json_flag = false
  while i < words.len() {
    return Err(error.failure("unknown status option")) unless words[i] == "--json"
    json_flag = true
    i += 1
  }
  Ok({profile: profile, action: action, json: json_flag})
}

proc run_status_like(words: List[Str]) {
  match status_command(words) {
    Err(problem) => { eprint f"xfx: {problem.message}. Check xfx -h"; exit 2 }
    Ok(cmd) => {
      let home = identity.home_of(cmd.profile) ?? { |problem| eprint f"xfx: invalid profile ({text.diagnostic_plain(problem)})"; exit 2 }
      let workspace = f"{fs.cwd()?.resolve()?}"
      if cmd.action == "status" {
        let view = diagnostics.status(home, workspace)
        if cmd.json {
          print (json.encode(view)?)
        } else {
          let provider = view.get("provider")?.require(Str) ?? ""
          let model = if let Ok(models) = view.get("models")?.require(Map[Any]) { models.get(provider)?.require(Str) ?? "" } else { "" }
          let tools = [item.require(Str) ?? "" for item in view.get("tools")?.require(List[Any])?]
          let servers = [item.require(Str) ?? "" for item in view.get("mcp_servers")?.require(List[Any])?]
          let settings_text = if (view.get("valid") ?? false) == true { "valid" } else { "invalid" }
          let trust_text = if (view.get("trusted") ?? false) == true { "trusted" } else { "untrusted" }
          let servers_text = if servers.is_empty() { "none" } else { servers.join(", ") }
          let version = view.get("version")?.require(Str) ?? ""
          let home_text = view.get("home")?.require(Str) ?? ""
          print f"xfx {version} profile {home_text}"
          print f"settings: {settings_text}"
          if provider.is_empty() { print "provider: none" } else { print f"provider: {provider} model {model}" }
          print f"tools: {tools.join(", ")}"
          print f"mcp servers: {servers_text}"
          print f"workspace: {trust_text}"
        }
      } else {
        let checks = diagnostics.doctor(home, workspace)
        var ok = true
        for item in checks {
          if !item.ok { ok = false }
        }
        if cmd.json {
          let rows: List[Any] = collect {
            for item in checks {
              yield {name: item.name, ok: item.ok, detail: item.detail}
            }
          }
          print (json.encode({ok: ok, version: identity.VERSION, home: f"{home}", checks: rows})?)
        } else {
          for item in checks {
            let label = if item.ok { "ok" } else { "FAIL" }
            print f"{label}   {item.name}: {item.detail}"
          }
        }
        if !ok { exit 1 }
      }
    }
  }
}

## Run one read-only command.
export proc dispatch(words: List[Str]) {
  if words == ["--version"] {
    print $identity.VERSION
    return
  }
  let wants_help = words.is_empty() or words in [["--help"], ["-h"], ["ask", "--help"], ["ask", "-h"], ["acp", "--help"], ["acp", "-h"], ["tui", "--help"], ["tui", "-h"]]
    or words in [["trust", "--help"], ["trust", "-h"], ["observe", "--help"], ["observe", "-h"], ["subscription", "--help"], ["subscription", "-h"], ["status", "--help"], ["status", "-h"], ["doctor", "--help"], ["doctor", "-h"]]
    or (words.len() == 4 and words[0] == "--profile" and words[2] in ["ask", "acp", "tui", "trust", "observe", "status", "doctor"] and words[3] in ["-h", "--help"])
  if wants_help {
    help.print_help()
    return
  }
  if words[0] in ["status", "doctor"] or (words[0] == "--profile" and words.len() >= 3 and words[2] in ["status", "doctor"]) {
    run_status_like(words)
    return
  }
  if words[0] == "trust" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "trust") {
    match identity.parse_trust(words) {
      Err(problem) => {
        eprint f"xfx: invalid trust options ({text.diagnostic_plain(problem)}). Check xfx -h"
        exit 2
      }
      Ok(cmd) => run_trust(cmd)
    }
    return
  }
}
