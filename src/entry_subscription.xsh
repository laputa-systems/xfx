#!/usr/bin/env -S xsh --
##! Exec target for subscription commands.
use cli.sub_cmd
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
sub_cmd.dispatch(args)

