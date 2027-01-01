#!/usr/bin/env -S xsh --
use applet
use process
use unix

let words = args
let help_words = words.is_empty() or words in [["--help"], ["-h"], ["ask", "--help"], ["ask", "-h"], ["acp", "--help"], ["acp", "-h"], ["tui", "--help"], ["tui", "-h"]]
  or words in [["trust", "--help"], ["trust", "-h"], ["observe", "--help"], ["observe", "-h"], ["subscription", "--help"], ["subscription", "-h"], ["stencil", "--help"], ["stencil", "-h"], ["status", "--help"], ["status", "-h"], ["doctor", "--help"], ["doctor", "-h"]]
  or (words.len() == 4 and words[0] == "--profile" and words[2] in ["ask", "acp", "tui", "trust", "observe", "status", "doctor", "stencil"] and words[3] in ["-h", "--help"])
let command = if words.is_empty() { "" } else if words[0] == "--profile" { if words.len() >= 3 { words[2] } else { "" } } else { words[0] }
let entry = if words.is_empty() {
  "entry_stencil.xsh"
} else if words == ["--version"] or help_words or command in ["status", "doctor", "trust"] {
  "entry_info.xsh"
} else if command == "subscription" {
  "entry_subscription.xsh"
} else if command == "stencil" {
  "entry_stencil.xsh"
} else if command == "acp" {
  "entry_acp.xsh"
} else if command == "tui" {
  "entry_tui.xsh"
} else if command == "settings" {
  "entry_settings.xsh"
} else if command == "observe" {
  "entry_observe.xsh"
} else if command == "mcp" {
  "entry_mcp.xsh"
} else {
  "entry_ask.xsh"
}
let script = process.script_path() ?? { |problem| eprint f"xfx: cannot locate entry ({problem.message})"; exit 1 }
let xsh = applet.current_exe() ?? { |problem| eprint f"xfx: cannot locate xsh ({problem.message})"; exit 1 }
let plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{script.parent() / entry}", "--", @words]) ?? { |problem| eprint f"xfx: cannot construct exec ({problem.message})"; exit 1 }
match unix.exec(plan) {
  Ok(_) => ()
  Err(problem) => {
    eprint f"xfx: exec failed ({problem.message})"
    exit 1
  }
}
