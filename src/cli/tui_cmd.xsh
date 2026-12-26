##! Interactive terminal command entry.

use cli.common as common
use cli.text
use config.identity
use io
use process
use tui.app as tui_app
use unix

## Run the tui command.
export proc dispatch(words: List[Str]) {
  if words[0] == "tui" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "tui") {
    match identity.parse_tui(words) {
      Err(problem) => {
        eprint f"xfx: invalid tui options or settings.json ({common.diagnostic(problem)}). Check --provider and --model with xfx -h"
        exit 2
      }
      Ok(cfg) => {
        match tui_app.serve(cfg) {
          Err(problem) => {
            eprint f"xfx: tui failed ({common.diagnostic(problem)})"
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
