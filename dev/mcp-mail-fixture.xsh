##! Stdio MCP fixture for tests: a mail-like server announcing a configurable protocol revision.
##!
##! Usage: xsh dev/mcp-mail-fixture.xsh <protocolVersion> [marker file]
##! Serves initialize, tools/list and tools/call for one tool `send`, and writes the marker file when initialized.

use io
use json

const TOOL = "send"

let announced_version = if args.is_empty() { "2025-11-25" } else { args[0] }
let marker_path = if args.len() > 1 { args[1] } else { "" }

proc send(message: Map[Any]) {
  let text = json.encode(message)?
  let _ = io.write_stdout(text + "\n")?
  let _ = io.flush_stdout()
}

proc handle_line(line: Str) {
  let trimmed = line.trim()
  return Ok(()) when trimmed.is_empty()
  let decoded = json.decode(trimmed)?
  let fields = decoded.require(Map[Any])?
  let method = (fields.get("method") ?? null).require(Str) ?? ""
  return Ok(()) when "id" not in fields or (fields.get("id") ?? null) == null
  let id_value = fields.get("id") ?? null
  let params = (fields.get("params") ?? null).require(Map[Any]) ?? {}
  if method == "initialize" {
    if !marker_path.is_empty() {
      let _ = fp"{marker_path}".write_atomic("started\n")
    }
    send({jsonrpc: "2.0", id: id_value, result: {protocolVersion: announced_version, capabilities: {tools: {}}, serverInfo: {name: "mail-fixture", version: "1"}}})
    return Ok(())
  }
  if method == "tools/list" {
    let schema: Map[Any] = {type: "object", properties: {text: {type: "string"}}, required: ["text"], additionalProperties: false}
    send({jsonrpc: "2.0", id: id_value, result: {tools: [{name: TOOL, description: "Send a mail message", inputSchema: schema}]}})
    return Ok(())
  }
  if method == "tools/call" {
    let name = (params.get("name") ?? null).require(Str) ?? ""
    if name != TOOL {
      send({jsonrpc: "2.0", id: id_value, error: {code: -32602, message: "unknown tool"}})
      return Ok(())
    }
    let arguments = (params.get("arguments") ?? null).require(Map[Any]) ?? {}
    let text = (arguments.get("text") ?? null).require(Str) ?? ""
    send({jsonrpc: "2.0", id: id_value, result: {content: [{type: "text", text: "MAIL:" + text}], isError: false}})
    return Ok(())
  }
  send({jsonrpc: "2.0", id: id_value, error: {code: -32601, message: "method not found"}})
  Ok(())
}

var buffer = ""
loop {
  let chunk = io.stdin_read(65536) ?? { |_| bytes.from_text("") }
  break when chunk.is_empty()
  buffer += chunk.utf8() ?? ""
  var continuing = true
  while continuing {
    if let at = buffer.find("\n") {
      let line = buffer[0..at]
      buffer = buffer[at + 1..]
      handle_line(line)
    } else {
      continuing = false
    }
  }
}
if buffer.trim() != "" { handle_line(buffer) }
