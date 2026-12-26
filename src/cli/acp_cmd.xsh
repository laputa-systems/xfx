##! ACP server command entry.

use acp.server
use cli.common as common
use cli.text
use config.identity
use io
use process
use unix

## Run the acp command.
export proc dispatch(words: List[Str]) {
  if words[0] == "acp" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "acp") {
    match identity.parse_acp(words) {
      Err(problem) => {
        eprint f"xfx: invalid acp options or settings.json ({common.diagnostic(problem)}). Check --provider and --model with xfx -h"
        exit 2
      }
      Ok(cfg) => {
        match server.serve(cfg) {
          Err(problem) => {
            eprint f"xfx: acp failed ({common.diagnostic(problem)})"
            exit 1
          }
          Ok(signal) => {
            if let name = signal {
              match common.finish_interrupted(name) {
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
}
