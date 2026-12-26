##! Headless ask, observe and mcp bridge commands.

use bytes
use cli.common as common
use cli.text
use config.identity
use io
use json
use process
use session.observe
use turn.runtime
use unix

proc observe_homes(cmd: identity.ObserveCommand) -> List[Path] {
  var homes = []
  if let dir = cmd.store { return [fp"{dir}"] }
  let state = e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"
  homes += [fp"{state}"]
  let legacy = identity.home_of(cmd.profile) ?? { |_| fp"{e"HOME"?}/.fx" }
  if f"{legacy}" != f"{fp"{state}"}" { homes += [legacy] }
  homes
}

proc run_observe(cmd: identity.ObserveCommand) {
  for home in observe_homes(cmd) {
    match observe.render(home, cmd.session, cmd.xd_store) {
      Ok(text) => { print $text; return }
      Err(problem) => {
        if "session not found" in problem.message or "no session to observe" in problem.message { continue }
        eprint f"xfx: observe failed ({problem.message})"
        exit 1
      }
    }
  }
  eprint "xfx: session not found"
  exit 1
}


proc mcp_bridge_read(fd: Int) -> Str {
  var raw = b""
  loop {
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 1000) ?? { |_| return raw.utf8() ?? "" }
    return raw.utf8() ?? "" when ready.is_empty()
    let chunk = unix.read_fd(fd, 65536) ?? { |_| return raw.utf8() ?? "" }
    return raw.utf8() ?? "" when chunk.is_empty()
    raw = bytes.concat([raw, chunk])
    let text = raw.utf8() ?? ""
    return text when text.find("\n") != null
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

## Run one ask, observe or child-bridge command.
export proc dispatch(words: List[Str]) {
  if words[0] == "mcp" {
    run_mcp_call(words[1..])
    return
  }
  if words[0] == "observe" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "observe") {
    match identity.parse_observe(words) {
      Err(problem) => {
        eprint f"xfx: invalid observe options ({common.diagnostic(problem)}). Check xfx -h"
        exit 2
      }
      Ok(cmd) => run_observe(cmd)
    }
    return
  }
  if words[0] not in ["ask", "--profile"] {
    eprint "xfx: expected ask. See xfx -h"
    exit 1
  }
  match identity.parse(words) {
    Err(problem) => {
      if "--json" in words { print r"""{"exit_code":2,"error":"InvalidRequest","final_output":"","session_id":"","tool_calls":[]}""" }
      eprint f"xfx: invalid ask options or settings.json ({common.diagnostic(problem)}). Check --provider and --model with xfx -h"
      exit 2
    }
    Ok(cmd) => {
      if let Err(problem) = runtime.run_turn(cmd) {
        let reason = common.diagnostic(problem)
        if "--json" in words {
          var receipt: Map[Any] = {exit_code: 1, error: "TurnFailed", final_output: "", session_id: "", tool_calls: []}
          if let typed = common.provider_stop(problem) { receipt["stop_code"] = typed }
          print (json.encode(receipt)?)
        }
        eprint f"xfx: turn failed ({reason}). Check session state and the loopback provider before retrying"
        exit 1
      }
    }
  }
}
