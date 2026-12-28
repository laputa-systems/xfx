##! Supervised XMCP stdio and Streamable HTTP child transport with bounded lifetime.

use composition.environment
use composition.trust
use json
use mcp.client

## One configured child server: a stdio command or a Streamable HTTP endpoint.
export type Server = {name: Str, command: List[Str], url: Str, headers: Map[Str]}

## One exposed child tool.
export type Tool = {name: Str, exposed: Str, schema: Map[Any]}

## One started child connection and its listed tools.
export type Child = {server: Str, connection: client.Connection, tools: List[Tool]}

## The children started for one request or session prompt.
export type Host = {children: List[Child]}

## The model-visible outcome of one child tool call.
export type ToolResult = {success: Bool, text: Str}

proc server_name(value: Any) -> Result[Str, Error] {
  guard let name = value.require(Str) else { fail "invalid mcp server name" }
  fail "invalid mcp server name" unless rx"^[A-Za-z0-9_-]{1,64}$".matches(name)
  Ok(name)
}

proc command_list(raw: Map[Any]) -> Result[List[Str], Error] {
  let command_value = raw.get("command") ?? null
  var command = []
  if command_value is Str {
    command = [command_value]
  } else if command_value is List[Any] {
    for item in command_value.require(List[Any])? {
      command += [item.require(Str)?]
    }
  } else {
    fail "invalid mcp command"
  }
  if "args" in raw {
    let args_value = raw.get("args") ?? null
    if args_value != null {
      for item in args_value.require(List[Any])? {
        command += [item.require(Str)?]
      }
    }
  }
  fail "empty mcp command" if command.is_empty() or command[0].is_empty()
  Ok(command)
}

proc env_empty(raw: Map[Any], acp: Bool) {
  return Ok(()) when "env" not in raw
  let value = raw.get("env") ?? null
  return Ok(()) when value == null
  if acp {
    let entries = value.require(List[Any])?
    fail "mcp server env is not supported" unless entries.is_empty()
    return Ok(())
  }
  let entries = value.require(Map[Any])?
  fail "mcp server env is not supported" unless entries.is_empty()
  Ok(())
}

pure http_address(value: Any) -> Result[Str, Error] {
  guard let address = value.require(Str) else { fail "invalid mcp url" }
  fail "invalid mcp url" unless rx"^https://[^ ]+$".matches(address) or rx"^http://127\.0\.0\.1:[1-9][0-9]{0,4}/[^ ]*$".matches(address)
  Ok(address)
}

proc header_map(raw: Map[Any]) -> Result[Map[Str], Error] {
  return Ok({}) when "headers" not in raw
  let value = raw.get("headers") ?? null
  return Ok({}) when value == null
  let entries = value.require(Map[Any])?
  var out: Map[Str] = {}
  for {key, value: item} in entries {
    guard let text = item.require(Str) else { fail "invalid mcp header value" }
    out[key] = text
  }
  Ok(out)
}

proc server_entry(name: Str, raw: Map[Any]) -> Result[Server, Error] {
  let has_command = "command" in raw and (raw.get("command") ?? null) != null
  let has_url = "url" in raw and (raw.get("url") ?? null) != null
  fail "invalid mcp server configuration" when has_command and has_url
  fail "invalid mcp server configuration" unless has_command or has_url
  return Ok(Server(name:, command: [], url: http_address(raw.get("url") ?? null)?, headers: header_map(raw)?)) when has_url
  Ok(Server(name:, command: command_list(raw)?, url: "", headers: {}))
}

proc profile_servers(home: Path) -> Result[List[Server], Error] {
  let root = fs.open_root(home)?
  return Ok([]) unless root.exists(p"mcp.json")
  let file = root.read_regular(p"mcp.json", max_bytes: 65536) ?? { |problem|
    if problem is NotFound { return Ok([]) } else { return Err(problem) }
  }
  let decoded = json.decode(file.data as Str)?.require(Map[Any])?
  guard let section = decoded.get("mcp") else { return Ok([]) }
  return Ok([]) when section == null
  let entries = section.require(Map[Any])?
  var servers: List[Server] = []
  var seen = []
  for {key, value} in entries {
    let name = server_name(key)?
    fail "duplicate mcp server" if name in seen
    seen += [name]
    let raw = value.require(Map[Any])?
    env_empty(raw, false)
    servers += [server_entry(name, raw)?]
  }
  Ok(servers)
}

proc project_servers(workspace: Str) -> Result[List[Server], Error] {
  return Ok([]) when workspace.is_empty()
  let base = fp"{workspace}"
  return Ok([]) unless base.exists() ?? { |_| false }
  let root = fs.open_root(base)?
  let present = root.exists(p".mcp.json", follow_symlinks: false) ?? { return Err(error.failure(f"invalid .mcp.json: {.message}")) }
  return Ok([]) unless present
  let file = root.read_regular(p".mcp.json", max_bytes: 1048576) ?? { return Err(error.failure(f"invalid .mcp.json: {.message}")) }
  let decoded = json.decode(file.data as Str) ?? { |_| return Err(error.failure("invalid .mcp.json: not JSON")) }
  let fields = decoded.require(Map[Any]) ?? { |_| return Err(error.failure("invalid .mcp.json: not an object")) }
  return Ok([]) unless "mcpServers" in fields
  let section = fields.get("mcpServers") ?? null
  return Ok([]) when section == null
  let entries = section.require(Map[Any]) ?? { |_| return Err(error.failure("invalid .mcp.json: mcpServers is not an object")) }
  let servers = collect {
    for {key, value} in entries {
      let name = server_name(key)?
      let raw = value.require(Map[Any]) ?? { |_| return Err(error.failure(f"invalid .mcp.json server {name}")) }
      env_empty(raw, false)
      yield server_entry(name, raw)?
    }
  }
  Ok(servers)
}

## Whether an untrusted workspace has a .mcp.json whose servers are being ignored.
export proc awaits_trust(home: Path, workspace: Str) -> Bool {
  let base = fp"{workspace}"
  return false when workspace.is_empty() or trust.trusted(home, workspace)
  (base / ".mcp.json").exists() ?? { |_| false }
}

## Read the profile servers and, when the folder is trusted, its project servers.
export proc configured(home: Path, workspace: Str) -> Result[List[Server], Error] {
  let servers = profile_servers(home)?
  return Ok(servers) unless trust.trusted(home, workspace)
  let extra = project_servers(workspace)?
  var seen = [server.name for server in servers]
  var combined = servers
  for server in extra {
    fail f"mcp server {server.name} is defined in both profile and project configuration" when server.name in seen
    seen += [server.name]
    combined += [server]
  }
  Ok(combined)
}

## Combine the servers a configuration layer provides with those a client supplied for a session.
export proc merge(base: List[Server], extra: List[Server]) -> Result[List[Server], Error] {
  var names = [server.name for server in base]
  var combined = base
  for server in extra {
    fail f"mcp server {server.name} is defined in both configuration and session" when server.name in names
    names += [server.name]
    combined += [server]
  }
  Ok(combined)
}

## Parse the ACP session mcpServers list: stdio commands and `type: "http"` entries.
export proc from_acp(value: Any) -> Result[List[Server], Error] {
  let entries = value.require(List[Any])?
  var servers: List[Server] = []
  var seen = []
  for item in entries {
    let raw = item.require(Map[Any])?
    let name = server_name(raw.get("name") ?? null)?
    fail "duplicate mcp server" if name in seen
    seen += [name]
    env_empty(raw, true)
    let kind = if "type" in raw { raw.get("type")?.require(Str) ?? "stdio" } else { "stdio" }
    if kind == "http" or kind == "sse" {
      guard let url_value = raw.get("url") else { fail "invalid mcp url" }
      fail "invalid mcp url" unless url_value is Str
      servers += [Server(name:, command: [], url: http_address(url_value)?, headers: header_map(raw)?)]
    } else if kind == "stdio" {
      guard let command = raw.get("command") else { fail "invalid mcp command" }
      fail "invalid mcp command" unless command is Str
      servers += [Server(name:, command: command_list(raw)?, url: "", headers: {})]
    } else {
      fail f"unsupported mcp server type: {kind}"
    }
  }
  Ok(servers)
}

## Refuse configured children beyond the admitted limit.
export proc bounded(servers: List[Server], limit: Int) -> Result[Unit, Error] {
  fail "mcp child limit exceeded" when servers.len() > limit
  Ok(())
}

proc open_connection(server: Server) -> Result[client.Connection, Error] {
  let options = client.options("xfx", "0.0.21", quiet: 5s, longest: 60s, max_message: 1048576, headers: server.headers)
  return client.connect(server.url, options) when !server.url.is_empty()
  client.start(environment.wrapped_command(server.command), options)
}

proc start_server(server: Server) -> Result[Child, Error] {
  let connection = open_connection(server)?
  let listed = match client.tools(connection) {
    Ok(tools) => tools
    Err(problem) => {
      let _ = close_one(connection)
      return Err(problem)
    }
  }
  var tools: List[Tool] = []
  var seen = []
  for tool in listed {
    let tool_name = tool.get("name")?.require(Str)?
    fail "invalid mcp tool name" if tool_name.is_empty() or tool_name.byte_len() > 128
    fail "invalid mcp tool name" if tool_name in seen
    seen += [tool_name]
    let exposed = f"mcp_{server.name}_{tool_name}"
    let description = tool.get("description")?.require(Str) ?? ""
    var input_schema: Map[Any] = {type: "object"}
    if "inputSchema" in tool {
      let raw_schema = tool.get("inputSchema") ?? null
      fail "invalid mcp tool schema" unless raw_schema is Map[Any]
      input_schema = raw_schema.require(Map[Any])?
    }
    let schema: Map[Any] = {type: "function", function: {name: exposed, description: description, parameters: input_schema}}
    tools += [Tool(name: tool_name, exposed:, schema:)]
  }
  Ok(Child(server: server.name, connection:, tools:))
}

proc close_one(connection: client.Connection) {
  match client.close(connection) {
    Ok(_) => ()
    Err(problem) => eprint f"xfx: mcp child close failed ({short_message(problem)})"
  }
}

## Start every configured child, closing earlier ones if a later start fails.
export proc prepare(servers: List[Server], limit: Int) -> Result[Host, Error] {
  bounded(servers, limit)
  var children: List[Child] = []
  for server in servers {
    match start_server(server) {
      Ok(child) => { children += [child] }
      Err(problem) => {
        for child in children {
          close_one(child.connection)
        }
        return Err(problem)
      }
    }
  }
  Ok(Host(children:))
}

## Model-visible OpenAI function schemas for every child tool.
export pure schemas(host: Host) -> List[Any] {
  var rows: List[Any] = [
    tool.schema
    for child in host.children
    for tool in child.tools
  ]
  rows
}

proc short_message(problem: Error) -> Str {
  let raw = problem.message
  return raw when raw.byte_len() <= 512
  raw.byte_slice(0, length: 512)
}

proc text_of(result: Map[Any]) -> Str {
  return "" when "content" not in result
  let content = result.get("content") ?? null
  if content is List[Any] {
    let parts: List[Str] = collect {
      for item in content.require(List[Any])? {
        let block = if let Ok(found) = item.require(Map[Any]) { found } else { continue }
        let kind = block.get("type")?.require(Str) ?? ""
        if kind == "text" {
          if "text" in block {
            let value = block.get("text") ?? null
            yield value when value is Str
          }
        }
      }
    }
    return parts.join("")
  }
  ""
}

proc cancel_notice(note: Map[Any]) [fs, net, process, env, time, error, io] -> Result[Bool, Error] {
  let _ = note
  let path = e"XFX_MCP_CANCEL_FILE" ?? ""
  return Ok(true) when path.is_empty()
  Ok(!(fp"{path}".exists() ?? false))
}

proc call_one(child: Child, tool: Tool, arguments: Map[Any], cancel: Path?) -> Result[ToolResult, Error] {
  var outcome: Result[Map[Any], Error] = Ok({})
  if cancel != null {
    outcome = env ({XFX_MCP_CANCEL_FILE: f"{cancel}"}) { client.call(child.connection, tool.name, arguments, notice: cancel_notice) } ?? { |problem| Err(problem) }
  } else {
    outcome = client.call(child.connection, tool.name, arguments)
  }
  match outcome {
    Ok(result) => {
      let is_error = if "isError" in result {
        let raw = result.get("isError") ?? false
        raw == true
      } else { false }
      Ok(ToolResult(!is_error, text_of(result)))
    }
    Err(problem) => {
      let reason = if problem is client.Fault.Canceled { "cancelled" } else { "mcp_error" }
      let failure = json.encode({error: {type: "tool_error", reason: reason, message: short_message(problem), denied: false, tool_name: tool.exposed}}) ?
      Ok(ToolResult(false, failure))
    }
  }
}

## Call one exposed child tool and return a model-visible text result.
export proc call(host: Host, exposed: Str, arguments: Map[Any], cancel: Path? = null) -> Result[ToolResult, Error] {
  for child in host.children {
    for tool in child.tools {
      return call_one(child, tool, arguments, cancel) when tool.exposed == exposed
    }
  }
  fail "unknown mcp tool"
}

## End every child connection and reap its process.
export proc close(host: Host) {
  for child in host.children {
    close_one(child.connection)
  }
}

