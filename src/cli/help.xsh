##! Usage text for the xfx command line.

use config.identity

proc option_line(key: Str, value: identity.OptionSpec) -> Str {
  return f"  {key}  {value.description}" when value.operand.is_empty()
  f"  {key} {value.operand}  {value.description}"
}

## Print the full usage text.
export proc print_help() {
  print "xfx — coding agent"
  print "Usage: xfx    (interactive Stencil Glimmer session after xfx stencil login)"
  print "       xfx [--profile NAME] ask [options] -- PROMPT"
  print "       xfx [--profile NAME] acp [options]"
  print "       xfx [--profile NAME] tui [options]"
  print "       xfx [--profile NAME] trust [--forget | --status]"
  print "       xfx settings generate --tier NAME --policy PATH [--endpoint URL] [--json] [--interactive]"
  print "       xfx [--profile NAME] observe [--json] [--session ID] [--store DIR] [--xd-store PATH]"
  print "       xfx subscription status [--json] | logout | login [--port N] | models [--json] [--refresh] | broker --key-file PATH [--port N]"
  print "       xfx stencil status [--json] | logout | login [--port N] | models [--json] | broker --key-file PATH [--port N]"
  print "       xfx stencil [options] ask [ask options] -- PROMPT | tui | acp"
  print "       xfx mcp call TOOL [JSON]"
  print "       xfx [--profile NAME] status [--json]"
  print "       xfx [--profile NAME] doctor [--json]"
  print "       xfx --version | -h | --help"
  print "ask submits one required prompt to a configured keyless loopback provider."
  print "Each ask option may appear once. The default saves a new session."
  print "Common options:"
  for {key, value} in identity.global_options_schema() { print (option_line(key, value)) }
  for {key, value} in identity.command_options_schema() { print (option_line(key, value)) }
  print "ask options:"
  for {key, value} in identity.ask_options_schema() { print (option_line(key, value)) }
  print "acp serves ACP JSON-RPC over stdio for one configured loopback provider."
  print "acp options:"
  for {key, value} in identity.acp_options_schema() { print (option_line(key, value)) }
  print "tui runs the interactive terminal session for one configured loopback provider."
  print "tui options:"
  for {key, value} in identity.tui_options_schema() { print (option_line(key, value)) }
  print "tui commands: /sessions lists committed sessions in this workspace; /resume <number|id> switches; /new starts a fresh session; /permissions [ask|auto|full-access|reset] shows or sets the permission mode."
  print "tui starts in full access; --ask and --auto select the other permission modes, Shift+Tab cycles them, and the footer shows the active mode."
  print "trust records the current folder in the profile trust file so its .mcp.json servers load."
  print "observe prints the read-only session.observe/v1 JSON document for one session."
  print "Use FX_HOME (default ~/.fx) for settings.json and sessions."
  print "Flags override FX_PROVIDER and FX_MODEL, then settings apply."
  print "Exit 0 on success, 1 on failure or unsupported command, 2 on invalid ask, acp or tui."
  print "Ask stops immediately on Ctrl-C. ACP cancels active turns and discards pending writes on SIGHUP, SIGINT, SIGQUIT or SIGTERM, then dies by the signal (shell 128+signal, e.g. 130 or 143)."
  print "TUI restores the terminal modes on exit or signal and cancels an active turn on Ctrl-C."
  print "Example: xfx ask --no-save --json -- 'Explain the current task'"
  print "Example: xfx acp --provider omlx --model local-model --effort low --log-file acp.log"
  print "Example: xfx tui --provider omlx --model local-model --effort low"
}
