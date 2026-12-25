#!/usr/bin/env -S xsh --
use cli.app
use process
use unix

let is_acp = (args.len() >= 1 and args[0] == "acp") or (args.len() >= 3 and args[0] == "--profile" and args[2] == "acp")
let is_tui = (args.len() >= 1 and args[0] == "tui") or (args.len() >= 3 and args[0] == "--profile" and args[2] == "tui")
if is_acp {
  unix.signal_setup(["HUP", "INT", "QUIT", "TERM"])
} else if is_tui {
  unix.signal_setup(["HUP", "INT", "QUIT", "TERM", "WINCH"])
} else {
  process.set_signal_action("INT", "default")
  process.set_signal_action("TERM", "default")
}
app.dispatch(args)
