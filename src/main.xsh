#!/usr/bin/env -S xsh --
use cli.app

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
app.dispatch(args)
