##! Headless command entry.
use config.identity
use turn.runtime

const VERSION = "0.0.21"

## Run one command, restricting failure output to public protocol data.
export proc dispatch(words: List[Str]) {
  if words == ["--version"] {
    print $VERSION
    return
  }
  if words == ["--help"] {
    print "xfx — headless coding agent\nUsage:\n  xfx [--profile NAME] ask [options] -- PROMPT\n  xfx ask --help\n  xfx --version"
    return
  }
  if words == ["ask", "--help"] {
    print "xfx ask\nRun one noninteractive request\nUsage:\n  xfx ask [--profile NAME] [--provider NAME] [--model ID] [--effort LEVEL] [--json] [--stream-events] [--no-save | --resume ID] [--timeout SECONDS] [--config max_agent_steps=N] [--no-color] [--quiet] -- PROMPT"
    return
  }
  if words.is_empty() or words[0] not in ["ask", "--profile"] {
    eprint "xfx: expected ask"
    exit 1
  }
  match identity.parse(words) {
    Err(_) => {
      if "--json" in words { print r"""{"exit_code":2,"error":"InvalidRequest","final_output":"","session_id":"","tool_calls":[]}""" }
      eprint "xfx: invalid command or connection settings"
      exit 2
    }
    Ok(cmd) => {
      if runtime.run_turn(cmd) is Err(_) {
        if "--json" in words { print r"""{"exit_code":1,"error":"TurnFailed","final_output":"","session_id":"","tool_calls":[]}""" }
        eprint "xfx: turn failed"
        exit 1
      }
    }
  }
}
