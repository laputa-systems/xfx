#!/usr/bin/env -S xsh --
##! Exec target for version, help, status, doctor and trust.
use cli.info
use process

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
info.dispatch(args)

