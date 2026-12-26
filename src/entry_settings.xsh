#!/usr/bin/env -S xsh --
##! Exec target for settings generation commands.
use cli.settings_cmd
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
settings_cmd.dispatch(args)
