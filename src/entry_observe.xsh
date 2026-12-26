#!/usr/bin/env -S xsh --
##! Exec target for the observe command.
use cli.observe_cmd
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
observe_cmd.dispatch(args)
