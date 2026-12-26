##! Headless command entry.
use acp.server
use composition.trust
use config.identity
use io
use process
use session.observe
use tui.app as tui_app
use turn.runtime

proc help() {
  print "xfx — headless coding agent"
  print "Usage: xfx [--profile NAME] ask [options] -- PROMPT"
  print "       xfx [--profile NAME] acp [options]"
  print "       xfx [--profile NAME] tui [options]"
  print "       xfx [--profile NAME] trust [--forget | --status]"
  print "       xfx [--profile NAME] observe [--json] [--session ID] [--store DIR] [--xd-store PATH]"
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

## Run one command, restricting failure output to public protocol data.
export proc dispatch(words: List[Str]) {
  if words == ["--version"] {
    print $identity.VERSION
    return
  }
  let wants_help = words.is_empty() or words in [["--help"], ["-h"], ["ask", "--help"], ["ask", "-h"], ["acp", "--help"], ["acp", "-h"], ["tui", "--help"], ["tui", "-h"]]
    or words in [["trust", "--help"], ["trust", "-h"], ["observe", "--help"], ["observe", "-h"]]
    or (words.len() == 4 and words[0] == "--profile" and words[2] in ["ask", "acp", "tui", "trust", "observe"] and words[3] in ["-h", "--help"])
  if wants_help {
    help()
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
        if "--json" in words { print r"""{"exit_code":1,"error":"TurnFailed","final_output":"","session_id":"","tool_calls":[]}""" }
        eprint f"xfx: turn failed ({diagnostic(problem)}). Check session state and the loopback provider before retrying"
        exit 1
      }
    }
  }
}
