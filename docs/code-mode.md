# Native structured Code Mode

`xfx` offers one `toolbox` tool when `"toolbox"` is in the settings `tools`
list and the `toolbox` permission rule resolves to anything but `deny`. It is
a single structured control surface over the same MCP children and built-in
tools the run already has; it does not add a second interpreter or a second
turn loop.

## Menu

When the toolbox is offered, the request system prompt starts with the
toolbox menu rendered from the prepared MCP host:

```
Tools you can search, open or run through the toolbox tool are listed below.
Use toolbox with search to find tools by name or words, with open to see a tool's arguments or list an MCP server's tools, and with run to run a tool by its name with its arguments.
<toolbox>
MCP servers
- fixture (2 tools): mcp_fixture_echo, mcp_fixture_touch
</toolbox>
```

The menu is empty when no MCP server is configured, so a toolbox-only profile
without MCP adds nothing to the system prompt. The MCP tool schemas stay in the
request tool list as before; the menu does not replace them.

## Actions

`toolbox` takes exactly one of `search`, `open` or `run`, and rejects unknown
fields and fields that belong to another action.

- `search` matches words, case-insensitively, against the server name, MCP
  tool name, exposed name and description. `server` restricts to one MCP
  server; `limit` caps the rows (default 10, clamped to 1..20). The result is
  `{query, total, tools: [{name, server, tool, description}]}`.
- `open` lists an MCP server's tools (`{server, tools}`) or one tool's
  description and JSON Schema (`{tool: {name, server, tool, description,
  parameters}}`), found by exposed or raw tool name. An unknown name returns
  `No tool named <name>`.
- `run` calls an MCP tool or a built-in `read_file`, `write_file`, `edit_file`
  or `shell` with `arguments`. The real tool name is checked against the same
  permission policy as a direct call: a rule other than `allow` returns
  `tool_permission_denied` before any server call, and the built-in must also
  be in the settings `tools` list. Runs are considered through the same ACP
  permission request when the policy asks; direct tool calls keep their own
  path. MCP results are bounded to 24576 bytes.

The toolbox tool call itself uses the `toolbox` permission key like any other
tool: the permission request (ACP) and the PreToolUse hooks see
`tool_name: "toolbox"` and its arguments before the call runs. During a turn
the toolbox reaches the configured children only; a tool a server did not list
is never called.

Unknown or malformed arguments return a `tool_argument_error` object; an MCP
transport failure returns `{error: {type: "tool_error", reason: "mcp_error"}}`.

`tests/code-mode.xsh` covers the menu, every action, permission denial before
the server call, hidden tool names, the schema and the full loopback turn with
the toolbox offered and denied calls unexecuted.
