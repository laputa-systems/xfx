#!/usr/bin/env -S xsh --
##! Exec target for stencil commands.
use cli.stencil_cmd
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
stencil_cmd.dispatch(args)
