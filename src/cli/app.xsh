##! Headless command entry.
use config.identity
use turn.runtime

const VERSION = "0.0.21"

proc help() {
  print "xfx — headless coding agent"
  print "Usage: xfx [--profile NAME] ask [options] -- PROMPT"
  print "       xfx --version | -h | --help"
  print "ask submits one required prompt to a configured keyless loopback provider."
  print "Each option may appear once. The default saves a new session."
  for {key, value} in identity.options_schema() { print f"  {key} {value.operand}  {value.description}" }
  print "Use FX_HOME (default ~/.fx) for settings.json and sessions."
  print "Flags override FX_PROVIDER and FX_MODEL, then settings apply."
  print "Exit 0 on success, 1 on failure or unsupported command, 2 on invalid ask."
  print "Ctrl-C stops immediately (130). Pending turns cannot be replayed."
  print "Example: xfx ask --no-save --json -- 'Explain the current task'"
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

## Run one command, restricting failure output to public protocol data.
export proc dispatch(words: List[Str]) {
  if words == ["--version"] {
    print $VERSION
    return
  }
  if words.is_empty() or words in [["--help"], ["-h"], ["ask", "--help"], ["ask", "-h"]] {
    help()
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
