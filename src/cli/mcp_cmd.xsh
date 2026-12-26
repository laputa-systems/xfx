##! Child bridge command for `xfx mcp call`.

use bytes
use io
use json
use process
use time
use unix

const REPLY_WAIT = 120000000000

# Read the reply line until the newline arrives. A tool call can take seconds to answer, so a poll timeout only means
# the reply has not started yet; the overall deadline bounds a stuck bridge.
proc mcp_bridge_read(fd: Int) -> Str {
  var raw = b""
  let started = time.monotonic() ?? 0
  var errors = 0
  loop {
    let text = raw.utf8() ?? ""
    return text when text.find("\n") != null or raw.len() > 4194304
    let now = time.monotonic() ?? 0
    return text when now - started >= REPLY_WAIT
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 250) ?? { |_| return text }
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

proc bridge_connect_failure(problem: Error) -> Str {
  f"xfx mcp call: cannot reach the running turn ({problem.message})"
}

proc run_mcp_call(words: List[Str]) {
  if words.is_empty() or words[0] in ["-h", "--help"] or (words.len() >= 2 and words[0] == "call" and words[1] in ["-h", "--help"]) {
    print "Usage: xfx mcp call TOOL [JSON]"
    print "Call one configured MCP tool through the running turn's bridge."
    return
  }
  if words[0] != "call" or words.len() < 2 or words.len() > 3 {
    eprint "xfx mcp call: expected: xfx mcp call TOOL [JSON]"
    exit 2
  }
  let tool_name = words[1]
  let args_text = if words.len() == 3 { words[2] } else { "{}" }
  var arguments: Map[Any] = {}
  if let Ok(decoded) = json.decode(args_text) {
    if let Ok(found) = decoded.require(Map[Any]) {
      arguments = found
    } else {
      eprint "xfx mcp call: arguments must be a JSON object"
      exit 2
    }
  } else {
    eprint "xfx mcp call: arguments must be a JSON object"
    exit 2
  }
  guard let socket_text = e"FX_MCP_CALL_SOCKET" else {
    eprint "xfx mcp call runs only in a command that xfx's shell tool runs: xfx mcp call TOOL [JSON]"
    exit 1
  }
  guard let token = e"FX_MCP_CALL_TOKEN" else {
    eprint "xfx mcp call runs only in a command that xfx's shell tool runs: xfx mcp call TOOL [JSON]"
    exit 1
  }
  let socket_path = fp"{socket_text}"
  let fd = unix.connect_stream(socket_path, timeout: 2s) ?? { |problem|
    eprint bridge_connect_failure(problem)
    exit 1
  }
  let request = json.encode({v: 1, token: token, op: "call", tool: tool_name, arguments: arguments}) ?? "{}"
  if let Err(problem) = unix.write_all_fd(fd, bytes.from_text(request + "\n")) {
    let _ = unix.close_fd(fd)
    eprint f"xfx mcp call: write failed ({problem.message})"
    exit 1
  }
  let line = mcp_bridge_read(fd).trim()
  let _ = unix.close_fd(fd)
  var reply: Map[Any] = {}
  if let Ok(decoded) = json.decode(line) {
    if let Ok(found) = decoded.require(Map[Any]) { reply = found; } else {
      eprint "xfx mcp call: invalid bridge reply"
      exit 1
    }
  } else {
    eprint "xfx mcp call: invalid bridge reply"
    exit 1
  }
  let status = (reply.get("status") ?? null).require(Str) ?? ""
  if status == "ok" {
    let text = (reply.get("text") ?? null).require(Str) ?? ""
    print $text
    return when (reply.get("success") ?? false) == true
    exit 1
  }
  var error_value: Map[Any] = {}
  if let Ok(found) = (reply.get("error") ?? null).require(Map[Any]) { error_value = found }
  if status == "refused" {
    let error_text = json.encode({error: error_value}) ?? "{}"
    eprint f"xfx mcp call: {tool_name} did not run ({error_text})"
    exit 1
  }
  let message = (error_value.get("message") ?? null).require(Str) ?? "bridge call failed"
  eprint f"xfx mcp call: {tool_name} failed ({message})"
  exit 1
}

## Run one mcp bridge command.
export proc dispatch(words: List[Str]) {
  run_mcp_call(if !words.is_empty() and words[0] == "mcp" { words[1..] } else { words })
}
