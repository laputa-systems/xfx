#!/usr/bin/env -S xsh --
##! Exec target for ask, observe and mcp bridge commands.
use cli.app
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
app.dispatch(args)

