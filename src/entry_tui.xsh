#!/usr/bin/env -S xsh --
##! Exec target for the interactive terminal command.
use cli.tui_cmd
use unix

unix.signal_setup(["HUP", "INT", "QUIT", "TERM", "WINCH"])
tui_cmd.dispatch(args)

