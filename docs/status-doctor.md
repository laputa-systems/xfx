# Status and doctor (model-free diagnostics)

`xfx status [--json]` and `xfx doctor [--json]` are read-only, model-free
commands for usr sync/doctor probes and operators (FX-22 equivalents of
`fx status --json` / `fx doctor`). They never send a model request or open a
network connection; they only read the selected profile home.

Both accept `--profile NAME` before the command and read `FX_HOME` (default
`~/.fx`) or `FX_HOME/profiles/NAME`.

## `xfx status`

Prints the profile summary; `--json` prints one JSON object with:

- `version` (`0.0.21`), `home`, `present`, `valid`, `error`
- `provider`, `models`, `providers`, `route`, `endpoint`, `protocol`, `auth`,
  `provider_known`, `connection_ok`
- `tools`, `tools_valid`, `permission`, `permission_ok`, `mcp_max_children`
- `mcp_servers` (names), `mcp_awaits_trust`, `trusted`, `hooks_approved`

`valid` is true only when the provider is configured, its endpoint and auth
match the route rules (loopback Chat Completions/Gateway, or loopback broker
Responses), the tools list names known unique tools, and permission rules are
`allow`/`deny`/`ask` or path maps. A missing or malformed settings file is
reported in the object (`present: false` or `error`) and `valid: false`; the
command still exits 0 so callers can read the JSON. `mcp_servers` includes
project `.mcp.json` servers only when the workspace is trusted, and
`mcp_awaits_trust` reports an untrusted project file.

## `xfx doctor`

Prints `ok`/`FAIL` lines and exits 1 when any hard check fails; `--json`
prints `{ok, version, home, checks: [{name, ok, detail}]}` with checks:
`settings`, `provider`, `connection`, `tools`, `permission`, `mcp`, `trust`.
`trust` is informational (trusted vs not trusted is not a failure); a
malformed `hooks-trust.json` or MCP configuration is a failure.

Unknown options exit 2. Both commands are implemented in
`src/cli/diagnostics.xsh` and wired in `src/cli/app.xsh`; `tests/status.xsh`
covers a valid profile, invalid settings/connection, `--profile`, unknown
options, MCP server reporting with and without folder trust, and the JSON
shapes.
