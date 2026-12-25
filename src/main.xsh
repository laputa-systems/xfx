#!/usr/bin/env -S xsh --
use cli.app
use process
use unix

let is_acp = if args.len() >= 1 and args[0] == "acp" {
  true
} else {
  args.len() >= 3 and args[0] == "--profile" and args[2] == "acp"
}
if is_acp {
  unix.signal_setup(["HUP", "INT", "QUIT", "TERM"])
} else {
  process.set_signal_action("INT", "default")
  process.set_signal_action("TERM", "default")
}
app.dispatch(args)
