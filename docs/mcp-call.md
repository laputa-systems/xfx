# `xfx mcp call` shell bridge

A shell command started by a turn's `shell` tool (or the toolbox's nested
`shell` run) can call the session's MCP tools through `xfx mcp call TOOL
'<JSON arguments>'` while the command is running, so a large MCP result can be
filtered in the shell and only the filtered bytes reach the model.

The turn opens a private Unix socket in a fresh `0700` directory under the
runtime temporary root for the duration of one tool call, when MCP children
are configured. The socket path and a per-call random token are passed to the
command in `FX_MCP_CALL_SOCKET` and `FX_MCP_CALL_TOKEN`; both are scrubbed
from every other child process. The shell tool serves pending bridge
connections between its 25 ms pipe polls, in the same loop that reads the
command's output, so the bridge never blocks the command's pipes.

Each request is one JSON line `{v: 1, token, op: "call", tool, arguments}`
and the reply is one JSON line: `{status: "ok", success, text}` when the tool
ran (the tool's own `isError` is `success: false`), or
`{status: "refused" | "error", error: {...}}`. The writer waits while the
socket buffer is full and the reader keeps reading until the reply's newline,
so a reply larger than the socket buffer (tens of kilobytes) arrives whole and
a tool that takes seconds to answer is waited for; only the shell tool's own
output limits apply afterwards. A request is refused before
any MCP call when the token does not match or the tool's permission rule is
not `allow` under the turn's policy; the refused error uses the same
`tool_permission_denied` shape as a direct denied call. Unknown tools,
malformed arguments and transport failures return an error object.

The CLI prints the MCP tool's text on success (exit 0, or exit 1 when the tool
reported `isError`), prints the refusal or error to stderr with exit 1, and
outside a running shell command says `xfx mcp call runs only in a command
that xfx's shell tool runs` and exits 1. `xfx mcp call --help` prints usage
and exits 0.

`tests/mcp-call.xsh` covers the outside-a-turn refusal and help, a loopback
turn whose shell command reaches an allowed MCP tool through the bridge while
a denied tool is refused before the server sees it, and a turn whose bridge
call returns a 40 KB reply and one whose tool answers after 2.5 seconds.
