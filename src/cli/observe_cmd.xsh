##! Read-only session observation command.

use cli.common
use cli.text
use config.identity
use process
use session.observe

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

## Run one observe command.
export proc dispatch(words: List[Str]) {
  match identity.parse_observe(words) {
    Err(problem) => {
      eprint f"xfx: invalid observe options ({common.diagnostic(problem)}). Check xfx -h"
      exit 2
    }
    Ok(cmd) => run_observe(cmd)
  }
}
