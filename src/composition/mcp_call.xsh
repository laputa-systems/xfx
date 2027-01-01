##! In-process MCP call bridge for shell commands started by a turn (`xfx mcp call`).

use bytes
use fs
use json
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use process
use random
use time
use unix

## One live bridge socket and the host it can reach.
export type Bridge = {fd: Int, dir: Path, socket: Path, token: Str, host: children.Host, policy: Map[Any], mode: pmode.Mode}

proc failure(status: Str, kind: Str, reason: Str, message: Str, tool_name: Str) -> Str {
  let denied = kind == "tool_permission_denied"
  json.encode({status: status, error: {type: kind, reason: reason, message: message, denied: denied, tool_name: tool_name}}) ?? "{}"
}

## Open a private bridge socket for one shell command; the caller closes it.
export proc open(host: children.Host, policy: Map[Any], mode: pmode.Mode) -> Result[Bridge?, Error] {
  return Ok(null) when host.children.is_empty()
  let probe = fs.tempdir()?
  let base = probe.host_path()?.parent()?
  let _ = probe.close()
  let name = f".xfx-mcp-{process.current_pid()?}-{random.secure_bytes(4)?.hex()}"
  let base_root = fs.open_root(base)?
  let rel = fp"{name}".require(RelPath)?
  base_root.mkdir(rel, mode: 0o700)
  let dir = base / name
  let socket = dir / "s"
  let fd = unix.listen_stream(socket) ?? { |problem|
    let _ = dir.remove()
    return Err(problem)
  }
  let token = random.secure_bytes(16)?.hex()
  Ok(Bridge(fd:, dir:, socket:, token:, host:, policy:, mode:))
}

## Close the socket and remove its private directory.
export proc close(bridge: Bridge) {
  let _ = unix.close_fd(bridge.fd)
  let _ = bridge.socket.remove()
  let _ = bridge.dir.remove()
}

# One reply can exceed the socket buffer: write_all_fd waits while a nonblocking descriptor is full.
proc write_all(fd: Int, data: Bytes) {
  let _ = unix.write_all_fd(fd, data)
}

# Read one request line. The client writes the whole request at once; the deadline only bounds a stuck peer, because
# the shell tool serves the bridge between its own pipe polls.
proc read_line(fd: Int) -> Str {
  var raw = b""
  let started = time.monotonic() ?? 0
  let limit_ns = 5000 * 1000000
  var errors = 0
  loop {
    let text = raw.utf8() ?? ""
    return text when text.find("\n") != null or raw.len() > 1048576
    let now = time.monotonic() ?? 0
    return text when now - started >= limit_ns
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100) ?? { |_| return text }
    return text when !ready.is_empty() and "readable" not in ready
    continue when ready.is_empty()
    if let Ok(chunk) = unix.read_fd(fd, 65536) {
      return text when chunk.is_empty()
      raw = bytes.concat([raw, chunk])
      errors = 0
    } else {
      errors += 1
      return text when errors > 16
      time.sleep(time.millis(5))
    }
  }
}

proc handle_conn(bridge: Bridge, conn: Int) {
  defer { let _ = unix.close_fd(conn) }
  let line = read_line(conn)
  let trimmed = line.trim()
  return when trimmed.is_empty()
  let decoded = json.decode(trimmed) ?? { |_| return }
  let fields = decoded.require(Map[Any]) ?? { |_| return }
  let token = (fields.get("token") ?? null).require(Str) ?? ""
  if token != bridge.token {
    write_all(conn, bytes.from_text(failure("error", "tool_bridge_error", "unauthorized", "invalid bridge token", "") + "\n"))
    return
  }
  let op = (fields.get("op") ?? null).require(Str) ?? ""
  let tool_name = (fields.get("tool") ?? null).require(Str) ?? ""
  if op != "call" or tool_name.is_empty() {
    write_all(conn, bytes.from_text(failure("error", "tool_bridge_error", "invalid_request", "expected op call with a tool name", tool_name) + "\n"))
    return
  }
  let decision = permission.decide_mode(bridge.mode, bridge.policy, tool_name, null)
  if decision != .Allow {
    write_all(conn, bytes.from_text(failure("refused", "tool_permission_denied", "policy_denied", "", tool_name) + "\n"))
    return
  }
  var args_map: Map[Any] = {}
  if "arguments" in fields {
    let raw_args = fields.get("arguments") ?? null
    if let Ok(found) = raw_args.require(Map[Any]) { args_map = found } else {
      write_all(conn, bytes.from_text(failure("error", "tool_argument_error", "invalid_arguments", "arguments must be a JSON object", tool_name) + "\n"))
      return
    }
  }
  match children.call(bridge.host, tool_name, args_map) {
    Ok(result) => {
      let reply = json.encode({status: "ok", success: result.success, text: result.text}) ?? "{}"
      write_all(conn, bytes.from_text(reply + "\n"))
    }
    Err(problem) => {
      write_all(conn, bytes.from_text(failure("error", "tool_error", "mcp_error", problem.message, tool_name) + "\n"))
    }
  }
}

## Accept and answer any bridge connection waiting right now.
export proc serve_pending(bridge: Bridge?) {
  guard let live = bridge else { return }
  var handled = 0
  while handled < 8 {
    let conn = unix.accept_stream(live.fd, timeout: 0ms) ?? { |_| return }
    handle_conn(live, conn)
    handled += 1
  }
}

## Environment entries a shell command needs to reach the bridge.
export proc env_entries(bridge: Bridge) -> Map[Bytes] {
  var env_map: Map[Bytes] = {}
  env_map["FX_MCP_CALL_SOCKET"] = bytes.from_text(f"{bridge.socket}")
  env_map["FX_MCP_CALL_TOKEN"] = bytes.from_text(bridge.token)
  env_map
}

