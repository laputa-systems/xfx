#!/usr/bin/env -S xsh --
use cli.app

on INT [process] { exit 130 }
on TERM [process] { exit 143 }
app.dispatch(args)
