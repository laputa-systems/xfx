##! Headless ask command.

use cli.common
use config.identity
use io
use json
use process
use turn.runtime

## Run one ask command.
export proc dispatch(words: List[Str]) {
  if words[0] not in ["ask", "--profile"] {
    eprint "xfx: expected ask. See xfx -h"
    exit 1
  }
  match identity.parse(words) {
    Err(problem) => {
      if "--json" in words { print r"""{"exit_code":2,"error":"InvalidRequest","final_output":"","session_id":"","tool_calls":[]}""" }
      eprint f"xfx: invalid ask options or settings.json ({common.diagnostic(problem)}). Check --provider and --model with xfx -h"
      exit 2
    }
    Ok(cmd) => {
      if let Err(problem) = runtime.run_turn(cmd) {
        let reason = common.diagnostic(problem)
        if "--json" in words {
          var receipt: Map[Any] = {exit_code: 1, error: "TurnFailed", final_output: "", session_id: "", tool_calls: []}
          if let typed = common.provider_stop(problem) { receipt["stop_code"] = typed }
          print (json.encode(receipt)?)
        }
        eprint f"xfx: turn failed ({reason}). Check session state and the loopback provider before retrying"
        exit 1
      }
    }
  }
}
