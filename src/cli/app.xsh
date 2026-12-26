##! Headless command entry.
use acp.server
use bytes
use cli.diagnostics
use composition.trust
use config.identity
use io
use json
use process
use session.observe
use subscription.auth as subauth
use subscription.broker as subbroker
use tui.app as tui_app
use turn.runtime
use unix

proc help() {
  print "xfx — headless coding agent"
  print "Usage: xfx [--profile NAME] ask [options] -- PROMPT"
  print "       xfx [--profile NAME] acp [options]"
  print "       xfx [--profile NAME] tui [options]"
  print "       xfx [--profile NAME] trust [--forget | --status]"
  print "       xfx [--profile NAME] observe [--json] [--session ID] [--store DIR] [--xd-store PATH]"
  print "       xfx subscription status [--json] | logout | login [--port N] | models [--json] [--refresh] | broker --key-file PATH [--port N]"
  print "       xfx mcp call TOOL [JSON]"
  print "       xfx [--profile NAME] status [--json]"
  print "       xfx [--profile NAME] doctor [--json]"
  print "       xfx --version | -h | --help"
  print "ask submits one required prompt to a configured keyless loopback provider."
  print "Each ask option may appear once. The default saves a new session."
  print "Common options:"
  for {key, value} in identity.global_options_schema() { print f"  {key} {value.operand}  {value.description}" }
  for {key, value} in identity.command_options_schema() { print f"  {key} {value.operand}  {value.description}" }
  print "ask options:"
  for {key, value} in identity.ask_options_schema() { print f"  {key} {value.operand}  {value.description}" }
  print "acp serves ACP JSON-RPC over stdio for one configured loopback provider."
  print "acp options:"
  for {key, value} in identity.acp_options_schema() { print f"  {key} {value.operand}  {value.description}" }
  print "tui runs the interactive terminal session for one configured loopback provider."
  print "tui options:"
  for {key, value} in identity.acp_options_schema() { print f"  {key} {value.operand}  {value.description}" }
  print "trust records the current folder in the profile trust file so its .mcp.json servers load."
  print "observe prints the read-only session.observe/v1 JSON document for one session."
  print "Use FX_HOME (default ~/.fx) for settings.json and sessions."
  print "Flags override FX_PROVIDER and FX_MODEL, then settings apply."
  print "Exit 0 on success, 1 on failure or unsupported command, 2 on invalid ask or acp."
  print "Ask stops immediately on Ctrl-C. ACP cancels active turns and discards pending writes on SIGHUP, SIGINT, SIGQUIT or SIGTERM, then dies by the signal (shell 128+signal, e.g. 130 or 143)."
  print "TUI restores the terminal modes on exit or signal and cancels an active turn on Ctrl-C."
  print "Example: xfx ask --no-save --json -- 'Explain the current task'"
  print "Example: xfx acp --provider omlx --model local-model --effort low --log-file acp.log"
}

proc provider_stop(problem: Error) -> Str? {
  if let runtime.TurnError.Provider {cause} = problem {
    return cause.message when rx"^(subscription route rejected \([0-9]{3}\)(: [A-Za-z0-9_.-]{1,64})?|provider response failed: [A-Za-z0-9_.-]{1,64}|provider stream error: [A-Za-z0-9_.-]{1,64})$".matches(cause.message)
  }
  null
}

proc diagnostic(problem: Error) -> Str {
  return problem.message when problem is identity.InputError.Invalid
  if let runtime.TurnError.Write {cause} = problem {
    return "session write denied" when cause is PermissionDenied
    return "session write failed"
  }
  if let runtime.TurnError.Session {cause} = problem {
    return "session not found" when cause is NotFound
    return "session access denied" when cause is PermissionDenied
    return "unavailable, invalid or interrupted session"
  }
  if problem is runtime.TurnError.Config {
    return "invalid model context protocol configuration"
  }
  return "turn hook failed" when problem is runtime.TurnError.Hook
  if let runtime.TurnError.Provider {cause} = problem {
    return "provider deadline exceeded" when cause is Timeout
    if let typed = provider_stop(problem) { return typed }
    return "provider exchange failed"
  }
  return "deadline exceeded" when problem is Timeout
  return "permission denied" when problem is PermissionDenied
  return "file missing" when problem is NotFound
  return "unsupported tool request" when problem is runtime.TurnError.Tool
  "invalid settings, session or turn limits"
}

proc finish_interrupted(name: Str) {
  eprint "xfx: interrupted; saved session kept, re-run to resume\n"
  io.flush_stderr()
  process.set_signal_action(name, "default")
  let pid = process.current_pid()?
  process.kill(pid, signal: name)
  Ok(())
}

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

proc observe_homes(cmd: identity.ObserveCommand) -> List[Path] {
  var homes = []
  if let dir = cmd.store { return [fp"{dir}"] }
  let state = e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"
  homes += [fp"{state}"]
  let legacy = identity.home_of(cmd.profile) ?? { |_| fp"{e"HOME"?}/.fx" }
  if f"{legacy}" != f"{fp"{state}"}" { homes += [legacy] }
  homes
}

proc run_observe(cmd: identity.ObserveCommand) {
  for home in observe_homes(cmd) {
    match observe.render(home, cmd.session, cmd.xd_store) {
      Ok(text) => { print $text; return }
      Err(problem) => {
        if "session not found" in problem.message or "no session to observe" in problem.message { continue }
        eprint f"xfx: observe failed ({problem.message})"
        exit 1
      }
    }
  }
  eprint "xfx: session not found"
  exit 1
}


proc subscription_home() -> Path {
  let state = e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"
  fp"{state}"
}

proc mcp_bridge_read(fd: Int) -> Str {
  var raw = b""
  loop {
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 1000) ?? { |_| return raw.utf8() ?? "" }
    return raw.utf8() ?? "" when ready.is_empty()
    let chunk = unix.read_fd(fd, 65536) ?? { |_| return raw.utf8() ?? "" }
    return raw.utf8() ?? "" when chunk.is_empty()
    raw = bytes.concat([raw, chunk])
    let text = raw.utf8() ?? ""
    return text when text.find("\n") != null
  }
}

proc bridge_connect_failure(problem: Error) -> Str {
  f"xfx mcp call: cannot reach the running turn ({problem.message})"
}

proc run_mcp_call(words: List[Str]) {
  if words.is_empty() or words[0] in ["-h", "--help"] or (words.len() >= 2 and words[0] == "call" and words[1] in ["-h", "--help"]) {
    print "Usage: xfx mcp call TOOL [JSON]"
    print "Call one configured MCP tool through the running turn's bridge."
    return
  }
  if words[0] != "call" or words.len() < 2 or words.len() > 3 {
    eprint "xfx mcp call: expected: xfx mcp call TOOL [JSON]"
    exit 2
  }
  let tool_name = words[1]
  let args_text = if words.len() == 3 { words[2] } else { "{}" }
  var arguments: Map[Any] = {}
  if let Ok(decoded) = json.decode(args_text) {
    if let Ok(found) = decoded.require(Map[Any]) {
      arguments = found
    } else {
      eprint "xfx mcp call: arguments must be a JSON object"
      exit 2
    }
  } else {
    eprint "xfx mcp call: arguments must be a JSON object"
    exit 2
  }
  guard let socket_text = e"FX_MCP_CALL_SOCKET" else {
    eprint "xfx mcp call runs only in a command that xfx's shell tool runs: xfx mcp call TOOL [JSON]"
    exit 1
  }
  guard let token = e"FX_MCP_CALL_TOKEN" else {
    eprint "xfx mcp call runs only in a command that xfx's shell tool runs: xfx mcp call TOOL [JSON]"
    exit 1
  }
  let socket_path = fp"{socket_text}"
  let fd = unix.connect_stream(socket_path, timeout: 2s) ?? { |problem|
    eprint bridge_connect_failure(problem)
    exit 1
  }
  let request = json.encode({v: 1, token: token, op: "call", tool: tool_name, arguments: arguments}) ?? "{}"
  if let Err(problem) = unix.write_all_fd(fd, bytes.from_text(request + "\n")) {
    let _ = unix.close_fd(fd)
    eprint f"xfx mcp call: write failed ({problem.message})"
    exit 1
  }
  let line = mcp_bridge_read(fd).trim()
  let _ = unix.close_fd(fd)
  var reply: Map[Any] = {}
  if let Ok(decoded) = json.decode(line) {
    if let Ok(found) = decoded.require(Map[Any]) { reply = found; } else {
      eprint "xfx mcp call: invalid bridge reply"
      exit 1
    }
  } else {
    eprint "xfx mcp call: invalid bridge reply"
    exit 1
  }
  let status = (reply.get("status") ?? null).require(Str) ?? ""
  if status == "ok" {
    let text = (reply.get("text") ?? null).require(Str) ?? ""
    print $text
    return when (reply.get("success") ?? false) == true
    exit 1
  }
  var error_value: Map[Any] = {}
  if let Ok(found) = (reply.get("error") ?? null).require(Map[Any]) { error_value = found }
  if status == "refused" {
    let error_text = json.encode({error: error_value}) ?? "{}"
    eprint f"xfx mcp call: {tool_name} did not run ({error_text})"
    exit 1
  }
  let message = (error_value.get("message") ?? null).require(Str) ?? "bridge call failed"
  eprint f"xfx mcp call: {tool_name} failed ({message})"
  exit 1
}

type StatusCommand = {profile: Str, action: Str, json: Bool}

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
      let home = identity.home_of(cmd.profile) ?? { |problem| eprint f"xfx: invalid profile ({diagnostic(problem)})"; exit 2 }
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

proc run_subscription(opts: subauth.Options) {
  let home = subscription_home()
  if opts.action == "status" {
    match subauth.status(home) {
      Err(problem) => { eprint f"xfx: subscription status failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else if found.get("configured")? == true {
          let account = found.get("account")?.require(Map[Any])?
          let subject = account.get("subject")?.require(Str) ?? ""
          let email = account.get("email")?.require(Str) ?? ""
          let plan = found.get("plan_usage")? == true
          let scope_state = if plan { "granted" } else { "missing" }
          print f"subscription: configured ({subauth.PLAN_SCOPE} {scope_state})"
          print f"account: {subject}"
          if !email.is_empty() { print f"email: {email}" }
        } else {
          print "subscription: not configured"
        }
      }
    }
    return
  }
  if opts.action == "logout" {
    match subauth.logout(home) {
      Err(problem) => { eprint f"xfx: subscription logout failed ({problem.message})"; exit 1 }
      Ok(changed) => { if changed { print "signed out" } else { print "no sign-in" } }
    }
    return
  }
  if opts.action == "models" {
    match subauth.catalog(home, opts.auth_base, opts.api_base, 30000, opts.refresh) {
      Err(problem) => { eprint f"xfx: subscription models failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else {
          for item in found.get("models")?.require(List[Any])? {
            let model = item.require(Map[Any])?
            let slug = model.get("slug")?.require(Str) ?? ""
            let label = model.get("display_name")?.require(Str) ?? ""
            print f"{slug}\t{label}"
          }
        }
      }
    }
    return
  }
  if opts.action == "login" {
    match subauth.login(home, opts.auth_base, opts.port, opts.callback_timeout_ms) {
      Err(problem) => { eprint f"xfx: subscription login failed ({problem.message})"; exit 1 }
      Ok(found) => {
        let subject = found.get("subject")?.require(Str)?
        print f"signed in as {subject}"
      }
    }
    return
  }
  let key_file = fp"{opts.key_file ?? ""}"
  if let Err(problem) = subbroker.serve(home, key_file, opts.port, opts.auth_base, opts.api_base) {
    eprint f"xfx: subscription broker failed ({problem.message})"
    exit 1
  }
}

## Run one command, restricting failure output to public protocol data.
export proc dispatch(words: List[Str]) {
  if words == ["--version"] {
    print $identity.VERSION
    return
  }
  let wants_help = words.is_empty() or words in [["--help"], ["-h"], ["ask", "--help"], ["ask", "-h"], ["acp", "--help"], ["acp", "-h"], ["tui", "--help"], ["tui", "-h"]]
    or words in [["trust", "--help"], ["trust", "-h"], ["observe", "--help"], ["observe", "-h"], ["subscription", "--help"], ["subscription", "-h"], ["status", "--help"], ["status", "-h"], ["doctor", "--help"], ["doctor", "-h"]]
    or (words.len() == 4 and words[0] == "--profile" and words[2] in ["ask", "acp", "tui", "trust", "observe", "status", "doctor"] and words[3] in ["-h", "--help"])
  if wants_help {
    help()
    return
  }
  if words[0] == "subscription" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "subscription") {
    if words[0] == "subscription" and words.len() >= 2 and words[1] in ["-h", "--help"] {
      help()
      return
    }
    let rest = if words[0] == "--profile" { words[3..] } else { words[1..] }
    match subauth.options(subscription_home(), rest) {
      Err(problem) => {
        eprint f"xfx: invalid subscription options ({diagnostic(problem)}). Check xfx -h"
        exit 2
      }
      Ok(opts) => run_subscription(opts)
    }
    return
  }
  if words[0] == "mcp" {
    run_mcp_call(words[1..])
    return
  }
  if words[0] in ["status", "doctor"] or (words[0] == "--profile" and words.len() >= 3 and words[2] in ["status", "doctor"]) {
    run_status_like(words)
    return
  }
  if words[0] == "observe" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "observe") {
    match identity.parse_observe(words) {
      Err(problem) => {
        eprint f"xfx: invalid observe options ({diagnostic(problem)}). Check xfx -h"
        exit 2
      }
      Ok(cmd) => run_observe(cmd)
    }
    return
  }
  if words[0] == "trust" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "trust") {
    match identity.parse_trust(words) {
      Err(problem) => {
        eprint f"xfx: invalid trust options ({diagnostic(problem)}). Check xfx -h"
        exit 2
      }
      Ok(cmd) => run_trust(cmd)
    }
    return
  }
  if words[0] == "acp" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "acp") {
    match identity.parse_acp(words) {
      Err(problem) => {
        eprint f"xfx: invalid acp options or settings.json ({diagnostic(problem)}). Check --provider and --model with xfx -h"
        exit 2
      }
      Ok(cfg) => {
        match server.serve(cfg) {
          Err(problem) => {
            eprint f"xfx: acp failed ({diagnostic(problem)})"
            exit 1
          }
          Ok(signal) => {
            if let name = signal {
              match finish_interrupted(name) {
                Ok(_) => ()
                Err(_) => exit 1
              }
            }
          }
        }
      }
    }
    return
  }
  if words[0] == "tui" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "tui") {
    match identity.parse_tui(words) {
      Err(problem) => {
        eprint f"xfx: invalid tui options or settings.json ({diagnostic(problem)}). Check --provider and --model with xfx -h"
        exit 2
      }
      Ok(cfg) => {
        match tui_app.serve(cfg) {
          Err(problem) => {
            eprint f"xfx: tui failed ({diagnostic(problem)})"
            exit 1
          }
          Ok(signal) => {
            if let name = signal {
              match finish_interrupted(name) {
                Ok(_) => ()
                Err(_) => exit 1
              }
            }
          }
        }
      }
    }
    return
  }
  if words[0] not in ["ask", "--profile"] {
    eprint "xfx: expected ask. See xfx -h"
    exit 1
  }
  match identity.parse(words) {
    Err(problem) => {
      if "--json" in words { print r"""{"exit_code":2,"error":"InvalidRequest","final_output":"","session_id":"","tool_calls":[]}""" }
      eprint f"xfx: invalid ask options or settings.json ({diagnostic(problem)}). Check --provider and --model with xfx -h"
      exit 2
    }
    Ok(cmd) => {
      if let Err(problem) = runtime.run_turn(cmd) {
        let reason = diagnostic(problem)
        if "--json" in words {
          var receipt: Map[Any] = {exit_code: 1, error: "TurnFailed", final_output: "", session_id: "", tool_calls: []}
          if let typed = provider_stop(problem) { receipt["stop_code"] = typed }
          print (json.encode(receipt)?)
        }
        eprint f"xfx: turn failed ({reason}). Check session state and the loopback provider before retrying"
        exit 1
      }
    }
  }
}
