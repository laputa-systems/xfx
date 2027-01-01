#!/usr/bin/env -S xsh --
##! Exec target for one detached child runner.
use process
use session.child_runner

process.set_signal_action("INT", "default")
process.set_signal_action("TERM", "default")
child_runner.perform(args)
