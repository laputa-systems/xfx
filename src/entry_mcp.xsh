#!/usr/bin/env -S xsh --
##! Exec target for the mcp bridge command.
use cli.mcp_cmd
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
mcp_cmd.dispatch(args)
