#!/usr/bin/env -S xsh --
##! Exec target for the acp server command.
use cli.acp_cmd
use unix

unix.signal_setup(["HUP", "INT", "QUIT", "TERM"])
acp_cmd.dispatch(args)

