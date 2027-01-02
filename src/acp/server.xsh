##! ACP JSON-RPC server over stdio using the shared turn loop.

use acp.hooks
use acp.protocol
use bytes
use composition.context
use config.identity
use fs
use io
use json
use mcp.children
use permission.mode as pmode
use permission.rules as permission
use random
use session.store
use time
use turn.runtime
use unix

const MAX_FRAME = 1048576
const MAX_PENDING = 64
const VERSION = "0.0.21"

error RequestError = Invalid | Unavailable | InvalidCause(message: Str, cause: Error) | UnavailableCause(message: Str, cause: Error)

type Frame = {text: Str, oversize: Bool, malformed: Bool}

enum Work {
  Read(Bytes, Bool),
  Poll,
  Prompt(Map[Any], Str),
  Request(Map[Any]),
}

enum Done {
  Reading(List[Frame], Bytes, Bool),
  Finished(Str),
  Polled,
  Ended,
}

enum Action {
  Skip,
  Queue(Work),
  PromptRequest(Work, Str),
  BadRequest(Any, Int, Str),
  ClientReply(Str, Str),
  CancelRequest(Str),
}

type Prefs = {mode: identity.SessionMode, effort: identity.Effort}
type SessionInfo = {cwd: Str, servers: List[children.Server], raw_servers: Any}

proc read_frames(rest: Bytes, overflow: Bool, control: Path) -> Result[Done, Error] {
  var buf = rest
  var over = overflow
  loop {
    return Ok(Ended) when (control / "signal").exists() ?? false
    let ready = unix.poll_fd(0, ["readable"], timeout_ms: 25)?
    continue when ready.is_empty()
    let chunk = unix.read_fd(0, 262144)?
    return Ok(Ended) when chunk.is_empty()
    let pieces = chunk.split(b"\n")
    let frames: List[Frame] = collect {
      for i in range(pieces.len()) {
        let last = i + 1 == pieces.len()
        if last {
          if !over {
            if buf.len() + pieces[i].len() > MAX_FRAME {
              over = true
              buf = b""
            } else {
              buf = if buf.is_empty() { pieces[i] } else { bytes.concat([buf, pieces[i]]) }
            }
          }
        } else {
          if over {
            yield Frame(text: "", oversize: true, malformed: false)
            over = false
            buf = b""
          } else if buf.len() + pieces[i].len() > MAX_FRAME {
            yield Frame(text: "", oversize: true, malformed: false)
            buf = b""
          } else {
            let full = if buf.is_empty() { pieces[i] } else { bytes.concat([buf, pieces[i]]) }
            if let Ok(text) = full.utf8() {
              yield Frame(text:, oversize: false, malformed: false)
            } else {
              yield Frame(text: "", oversize: false, malformed: true)
            }
            buf = b""
          }
        }
      }
    }
    return Ok(Reading(frames, buf, over))
  }
}

proc mode_entries() -> List[Any] {
  [
    {id: "ask", name: "Ask", description: "Ask the client before an unresolved tool effect"},
    {id: "deny", name: "Deny", description: "Deny every unresolved tool effect"},
  ]
}

proc modes(mode: identity.SessionMode) -> Map[Any] {
  {currentModeId: identity.session_mode_name(mode), availableModes: mode_entries()}
}

proc config_options(cfg: identity.AcpConfig, effort: identity.Effort, mode: identity.SessionMode) -> List[Any] {
  let efforts: List[Any] = [
    {value: "low", name: "low"},
    {value: "medium", name: "medium"},
    {value: "high", name: "high"},
    {value: "xhigh", name: "xhigh"},
    {value: "max", name: "max"},
  ]
  let mode_options: List[Any] = [
    {value: "ask", name: "Ask", description: "Ask the client before an unresolved tool effect"},
    {value: "deny", name: "Deny", description: "Deny every unresolved tool effect"},
  ]
  let provider_options: List[Any] = [{value: cfg.provider, name: cfg.provider}]
  let model_options: List[Any] = [{value: cfg.model, name: cfg.model}]
  let rows: List[Any] = [
    {id: "provider", name: "Provider", category: "model_config", type: "select", currentValue: cfg.provider, options: provider_options},
    {id: "model", name: "Model", category: "model_config", type: "select", currentValue: cfg.model, options: model_options},
    {id: "effort", name: "Reasoning Effort", category: "thought_level", type: "select", currentValue: identity.effort_name(effort), options: efforts},
    {id: "mode", name: "Session Mode", category: "mode", type: "select", currentValue: identity.session_mode_name(mode), options: mode_options},
  ]
  rows
}

proc initialized_result() -> Map[Any] {
  {
    protocolVersion: 1,
    agentCapabilities: {
      loadSession: true,
      promptCapabilities: {image: false, audio: false, embeddedContext: false},
      mcpCapabilities: {http: false, sse: false, acp: false},
      sessionCapabilities: {resume: {}},
    },
    agentInfo: {name: "xfx", version: VERSION},
    authMethods: [],
  }
}

proc provider_stop_text(problem: Error) -> Str? {
  if let runtime.TurnError.Provider {cause} = problem {
    return cause.message when rx"^(subscription route rejected \([0-9]{3}\)(: [A-Za-z0-9_.-]{1,64})?|provider response failed: [A-Za-z0-9_.-]{1,64}|provider stream error: [A-Za-z0-9_.-]{1,64})$".matches(cause.message)
  }
  null
}

proc truncate_text(message: Str) -> Str {
  return message when message.byte_len() <= 200
  message.byte_slice(0, length: 200)
}

proc valid_id(id: Str) -> Bool {
  rx"^[0-9a-f]{32}$".matches(id)
}

proc valid_cwd(cwd: Str) -> Bool {
  !cwd.is_empty() and cwd.starts_with("/") and cwd.find("\0") == null and cwd.byte_len() <= 4096
}

proc prefs_rel(id: Str) -> Result[RelPath, Error] {
  fp"sessions/v2/{id}/acp.json".require()?
}

proc log_rel(id: Str) -> Result[RelPath, Error] {
  fp"sessions/v2/{id}/log.jsonl".require()?
}

proc read_prefs(cfg: identity.AcpConfig, id: Str) -> Prefs {
  let fallback = Prefs(mode: identity.DenySession, effort: cfg.effort)
  let root = fs.open_root(cfg.home) ?? { |_| return fallback }
  let rel = if let Ok(found) = prefs_rel(id) { found } else { return fallback }
  return fallback unless root.exists(rel) ?? false
  let snapshot = if let Ok(found) = root.read_regular(rel, max_bytes: 65536) {
    found
  } else {
    return fallback
  }
  let text = if let Ok(found) = snapshot.data.utf8() { found } else { return fallback }
  let decoded = if let Ok(found) = json.decode(text) { found } else { return fallback }
  let fields = if let Ok(found) = decoded.require(Map[Any]) { found } else { return fallback }
  var mode = identity.DenySession
  let mode_value = fields.get("mode") ?? null
  if mode_value is Str {
    let text_mode = if let Ok(found) = mode_value.require(Str) { found } else { "" }
    if let Ok(found) = identity.session_mode_of(text_mode) { mode = found }
  }
  var effort = cfg.effort
  let effort_value = fields.get("effort") ?? null
  if effort_value is Str {
    let effort_text = effort_value.require(Str) ?? { |_|
      ""
    }
    if let Ok(found) = identity.effort_of(effort_text) { effort = found }
  }
  Prefs(mode:, effort:)
}

proc write_prefs(cfg: identity.AcpConfig, id: Str, prefs: Prefs) {
  let root = fs.open_root(cfg.home)?
  let rel = prefs_rel(id)?
  let data: Map[Any] = {mode: identity.session_mode_name(prefs.mode), effort: identity.effort_name(prefs.effort)}
  root.write_atomic(rel, json.encode(data)?, mode: 0o600, replace: "regular_or_absent")
}

proc session_path(control: Path, id: Str) -> Path {
  control / f"session-{id}.json"
}

proc write_control_session(control: Path, id: Str, cwd: Str, raw_servers: Any, mode: identity.SessionMode) {
  let data: Map[Any] = {cwd: cwd, mcpServers: raw_servers, mode: identity.session_mode_name(mode)}
  session_path(control, id).write_atomic(json.encode(data)?)
}

proc update_control_mode(control: Path, id: Str, mode: identity.SessionMode) {
  let path = session_path(control, id)
  return Ok(()) unless path.exists() ?? false
  let raw = path.read_text()?
  let decoded = json.decode(raw)?.require(Map[Any])?
  var data = decoded
  data["mode"] = identity.session_mode_name(mode)
  path.write_atomic(json.encode(data)?)
}

proc session_servers(cfg: identity.AcpConfig, cwd: Str, raw_servers: Any) -> Result[List[children.Server], Error] {
  let configured = children.configured(cfg.home, cwd)?
  let supplied = children.from_acp(raw_servers)?
  children.merge(configured, supplied)
}

proc load_session_info(cfg: identity.AcpConfig, control: Path, id: Str) -> Result[SessionInfo, Error] {
  let path = session_path(control, id)
  if path.exists() ?? false {
    let decoded = json.decode(path.read_text()?)?.require(Map[Any])?
    let cwd = decoded.get("cwd")?.require(Str)?
    let raw_servers: Any = decoded.get("mcpServers") ?? []
    let servers = session_servers(cfg, cwd, raw_servers)?
    return Ok(SessionInfo(cwd:, servers:, raw_servers:))
  }
  let root = fs.open_root(cfg.home)?
  let active = log_rel(id)?
  let rel = if root.exists(active) { active } else { fp"sessions/v2/{id}/segments/000001.jsonl".require(RelPath)? }
  let snapshot = root.read_regular(rel, max_bytes: 65536)?
  let text = snapshot.data as Str
  let lines = text.split("\n")
  let first = if ! lines.is_empty() { lines[0] } else { "" }
  let record = json.decode(first)?.require(Map[Any])?
  let cwd = record.get("workspace")?.require(Str)?
  let servers = session_servers(cfg, cwd, [])?
  Ok(SessionInfo(cwd:, servers:, raw_servers: []))
}

proc session_exists(cfg: identity.AcpConfig, id: Str) -> Bool {
  let root = fs.open_root(cfg.home) ?? { |_| return false }
  let rel = if let Ok(found) = log_rel(id) { found } else { return false }
  return true when root.exists(rel) ?? false
  let segments = if let Ok(found) = fp"sessions/v2/{id}/segments".require(RelPath) { found } else { return false }
  root.exists(segments) ?? false
}

proc params_of(raw: Map[Any]) -> Result[Map[Any], Error] {
  return Ok({}) when "params" not in raw
  let value = raw.get("params") ?? null
  return Ok({}) when value == null
  value.require(Map[Any]) ?? { |_| return Err(RequestError.Invalid("invalid params")) }
}

proc string_field(fields: Map[Any], key: Str, label: Str) -> Result[Str, Error] {
  return Err(RequestError.Invalid(f"missing {label}")) when key not in fields
  let value = fields.get(key) ?? null
  if value is Str {
    let text = value.require(Str) ?? { |_| return Err(RequestError.Invalid(f"invalid {label}")) }
    return Ok(text)
  }
  Err(RequestError.Invalid(f"invalid {label}"))
}

proc new_session(cfg: identity.AcpConfig, control: Path, params: Map[Any]) -> Result[Map[Any], Error] {
  let cwd = string_field(params, "cwd", "cwd")?
  return Err(RequestError.Invalid("invalid cwd")) unless valid_cwd(cwd)
  return Err(RequestError.Invalid("missing mcpServers")) when "mcpServers" not in params
  let raw_servers: Any = params.get("mcpServers") ?? []
  let servers = session_servers(cfg, cwd, raw_servers) ?? { return Err(RequestError.InvalidCause(.message, cause: .)) }
  match children.bounded(servers, cfg.mcp_limit) {
    Ok(_) => ()
    Err(problem) => { return Err(RequestError.InvalidCause(problem.message, cause: problem)) }
  }
  let id = random.secure_bytes(16)?.hex()
  match store.begin(cfg.home, cwd, id, cfg.provider, cfg.model, false) {
    Ok(_) => ()
    Err(problem) => { return Err(RequestError.UnavailableCause(problem.message, cause: problem)) }
  }
  let prefs = Prefs(mode: identity.AskSession, effort: cfg.effort)
  write_prefs(cfg, id, prefs)
  write_control_session(control, id, cwd, raw_servers, prefs.mode)
  let result: Map[Any] = {sessionId: id, configOptions: config_options(cfg, prefs.effort, prefs.mode), modes: modes(prefs.mode)}
  Ok(result)
}

proc resume_session(cfg: identity.AcpConfig, control: Path, params: Map[Any]) -> Result[Map[Any], Error] {
  let id = string_field(params, "sessionId", "sessionId")?
  return Err(RequestError.Invalid("session not found")) unless valid_id(id)
  let cwd = string_field(params, "cwd", "cwd")?
  return Err(RequestError.Invalid("invalid cwd")) unless valid_cwd(cwd)
  return Err(RequestError.Invalid("missing mcpServers")) when "mcpServers" not in params
  let raw_servers: Any = params.get("mcpServers") ?? []
  let servers = session_servers(cfg, cwd, raw_servers) ?? { return Err(RequestError.InvalidCause(.message, cause: .)) }
  match children.bounded(servers, cfg.mcp_limit) {
    Ok(_) => ()
    Err(problem) => { return Err(RequestError.InvalidCause(problem.message, cause: problem)) }
  }
  match store.begin(cfg.home, cwd, id, cfg.provider, cfg.model, true, true) {
    Ok(_) => ()
    Err(problem) => {
      return Err(RequestError.Invalid("session not found")) when problem is NotFound
      return Err(RequestError.UnavailableCause(problem.message, cause: problem))
    }
  }
  let prefs = read_prefs(cfg, id)
  write_control_session(control, id, cwd, raw_servers, prefs.mode)
  let result: Map[Any] = {configOptions: config_options(cfg, prefs.effort, prefs.mode), modes: modes(prefs.mode)}
  Ok(result)
}

proc set_config(cfg: identity.AcpConfig, control: Path, params: Map[Any]) -> Result[Map[Any], Error] {
  let id = string_field(params, "sessionId", "sessionId")?
  if !valid_id(id) or !session_exists(cfg, id) { return Err(RequestError.Invalid("session not found")) }
  let config_id = string_field(params, "configId", "configId")?
  let value = string_field(params, "value", "value")?
  var prefs = read_prefs(cfg, id)
  if config_id == "mode" {
    let mode = identity.session_mode_of(value) ?? { |_| return Err(RequestError.Invalid("unsupported session mode")) }
    prefs = Prefs(mode:, effort: prefs.effort)
  } else if config_id == "effort" {
    let effort = identity.effort_of(value) ?? { |_| return Err(RequestError.Invalid("invalid effort")) }
    prefs = Prefs(mode: prefs.mode, effort:)
  } else if config_id == "provider" {
    guard value == cfg.provider else { return Err(RequestError.Invalid("provider is fixed for this session")) }
  } else if config_id == "model" {
    guard value == cfg.model else { return Err(RequestError.Invalid("model is fixed for this session")) }
  } else {
    return Err(RequestError.Invalid("unknown config option"))
  }
  write_prefs(cfg, id, prefs)
  update_control_mode(control, id, prefs.mode)
  let result: Map[Any] = {configOptions: config_options(cfg, prefs.effort, prefs.mode)}
  Ok(result)
}

proc stop_reason(stop: runtime.Stop) -> Str {
  return "end_turn" when stop == .EndTurn
  return "cancelled" when stop == .Cancelled
  return "refusal" when stop == .Refused
  return "max_turn_requests" when stop == .MaxTurnRequests
  return "refusal" when stop == .StoppedOn
  "max_tokens"
}

proc prompt_text(params: Map[Any]) -> Result[Str, Error] {
  return Err(RequestError.Invalid("missing prompt")) when "prompt" not in params
  let value = params.get("prompt") ?? null
  return Err(RequestError.Invalid("invalid prompt")) unless value is List[Any]
  let blocks = value.require(List[Any]) ?? { |_| return Err(RequestError.Invalid("invalid prompt")) }
  return Err(RequestError.Invalid("empty prompt")) when blocks.is_empty()
  let texts: List[Str] = collect {
    for item in blocks {
      let block = if let Ok(found) = item.require(Map[Any]) {
        found
      } else {
        return Err(RequestError.Invalid("invalid prompt block"))
      }
      let kind = string_field(block, "type", "prompt type")?
      return Err(RequestError.Invalid("unsupported prompt block")) when kind != "text"
      yield string_field(block, "text", "prompt text")?
    }
  }
  Ok(texts.join("\n"))
}

proc prompt_session(cfg: identity.AcpConfig, control: Path, params: Map[Any]) -> Result[Map[Any], Error] {
  let id = string_field(params, "sessionId", "sessionId")?
  return Err(RequestError.Invalid("session not found")) unless valid_id(id)
  let prompt = prompt_text(params)?
  let info = match load_session_info(cfg, control, id) {
    Ok(found) => found
    Err(problem) => {
      return Err(RequestError.Invalid("session not found")) when problem is NotFound
      return Err(RequestError.UnavailableCause(problem.message, cause: problem))
    }
  }
  let prefs = read_prefs(cfg, id)
  let _busy = fs.lock(control / f"busy-{id}", nonblocking: true, mode: 0o600) ?? { |_| return Err(RequestError.Invalid("session is busy")) }
  write_control_session(control, id, info.cwd, info.raw_servers, prefs.mode)
  defer {
    match (control / f"cancel-{id}").remove() {
      Ok(_) => ()
      Err(_) => ()
    }
  }
  let now = time.monotonic()?
  let deadline = now + cfg.deadline_ms * 1000000
  let timeout = time.millis(cfg.deadline_ms)
  let rules = permission.decode(cfg.permission.get("read") ?? "deny")
  let system = context.profile_context(fp"{info.cwd}", cfg.home) ?? {
    eprint f"xfx acp: profile context unavailable ({truncate_text(.message)})"
    ""
  }
  let ask: identity.Ask = {
    home: cfg.home,
    provider: cfg.provider,
    route: cfg.route,
    url: cfg.url,
    model: cfg.model,
    effort: prefs.effort,
    prompt: prompt,
    mode: .Acp,
    resume: id,
    save: true,
    steps: cfg.steps,
    timeout: timeout,
    timeout_ms: cfg.deadline_ms,
    rules: rules,
    policy: cfg.permission,
    permission_mode: pmode.Ask,
    workspace: info.cwd,
    mcp_limit: cfg.mcp_limit,
    system: system,
    tools: cfg.tools,
    auth_path: cfg.auth_path,
    subagent: cfg.subagent,
    compaction: cfg.compaction,
    fast_mode: cfg.fast_mode,
    ultrafast_mode: cfg.ultrafast_mode,
  }
  let hooks = hooks.project_hooks()
  let outcome = match runtime.session_turn(ask, hooks, info.servers, control, deadline) {
    Ok(found) => found
    Err(problem) => {
      if let runtime.TurnError.Session {cause} = problem {
        return Err(RequestError.Unavailable(cause.message))
      }
      match store.abort_id(cfg.home, id) {
        Ok(_) => ()
        Err(cause) => { eprint f"xfx acp: cannot reset session {id} ({truncate_text(cause.message)})" }
      }
      let detail = if let typed = provider_stop_text(problem) { typed } else { runtime.turn_failure_text(problem) }
      eprint f"xfx acp: turn stopped before a reply ({truncate_text(detail)})"
      var refusal: Map[Any] = {stopReason: "refusal"}
      if let typed = provider_stop_text(problem) { refusal["errorCode"] = typed }
      return Ok(refusal)
    }
  }
  var result: Map[Any] = {stopReason: stop_reason(outcome.stop)}
  if outcome.stop == .EndTurn or outcome.stop == .MaxTurnRequests or outcome.stop == .MaxTokens {
    let usage: Map[Any] = {totalTokens: outcome.inputs + outcome.outputs, inputTokens: outcome.inputs, outputTokens: outcome.outputs}
    result["usage"] = usage
  }
  Ok(result)
}

proc handle_request(raw: Map[Any], cfg: identity.AcpConfig, control: Path) {
  let id: Any = raw.get("id") ?? null
  let method = raw.get("method")?.require(Str)?
  var params: Map[Any] = {}
  if let Ok(found) = params_of(raw) {
    params = found
  } else {
    protocol.send_error(id, -32602, "invalid params")
    return Ok(())
  }
  if method == "initialize" {
    protocol.send_result(id, initialized_result())
    return Ok(())
  }
  var outcome: Result[Map[Any], Error] = Ok({})
  if method == "session/new" {
    outcome = new_session(cfg, control, params)
  } else if method == "session/resume" {
    outcome = resume_session(cfg, control, params)
  } else if method == "session/set_config_option" {
    outcome = set_config(cfg, control, params)
  } else if method == "session/prompt" {
    outcome = prompt_session(cfg, control, params)
  } else {
    protocol.send_error(id, -32601, "Method not found")
    return Ok(())
  }
  match outcome {
    Ok(result) => { protocol.send_result(id, result) }
    Err(problem) => {
      if problem is RequestError.Invalid or problem is RequestError.InvalidCause {
        protocol.send_error(id, -32602, problem.message)
      } else {
        protocol.send_error(id, -32603, "request failed")
      }
    }
  }
  Ok(())
}

proc perform(work: Work, cfg: identity.AcpConfig, control: Path) -> Result[Done, Error] {
  match work {
    Read(rest, overflow) => read_frames(rest, overflow, control)
    Poll => {
      let _ = time.sleep(20ms)
      Ok(Polled)
    }
    Prompt(raw, session) => {
      handle_request(raw, cfg, control)
      Ok(Finished(session))
    }
    Request(raw) => {
      handle_request(raw, cfg, control)
      Ok(Finished(""))
    }
  }
}

proc classify(line: Str) -> Action {
  let decoded = if let Ok(found) = json.decode(line) {
    found
  } else {
    return BadRequest(null, -32700, "Parse error")
  }
  return BadRequest(null, -32600, "Invalid Request") unless decoded is Map[Any]
  let raw = if let Ok(found) = decoded.require(Map[Any]) {
    found
  } else {
    return BadRequest(null, -32600, "Invalid Request")
  }
  let id_present = "id" in raw
  let id: Any = raw.get("id") ?? null
  if "method" in raw {
    let method_value = raw.get("method") ?? null
    if !(method_value is Str) {
      return BadRequest(id, -32600, "Invalid Request") when id_present
      return Skip
    }
    let method = if let Ok(found) = method_value.require(Str) { found } else { "" }
    if method == "session/cancel" {
      return Skip when "params" not in raw
      let params_value = raw.get("params") ?? null
      return Skip unless params_value is Map[Any]
      let params = if let Ok(found) = params_value.require(Map[Any]) { found } else { return Skip }
      let session_value = params.get("sessionId") ?? null
      return Skip unless session_value is Str
      let session = if let Ok(found) = session_value.require(Str) { found } else { return Skip }
      return Skip unless valid_id(session)
      return CancelRequest(session)
    }
    return Skip unless id_present
    let work = Request(raw)
    if method == "session/prompt" {
      if "params" in raw {
        let params_value = raw.get("params") ?? null
        if params_value is Map[Any] {
          let params = if let Ok(found) = params_value.require(Map[Any]) {
            found
          } else {
            return Queue(work)
          }
          let session_value = params.get("sessionId") ?? null
          if session_value is Str {
            let session = if let Ok(found) = session_value.require(Str) { found } else { return Queue(work) }
            return PromptRequest(Prompt(raw, session), session) when valid_id(session)
          }
        }
      }
    }
    return Queue(work)
  }
  if id_present {
    if id is Str {
      let text = id.require(Str) ?? { |_| return Skip }
      return ClientReply(text, line) when rx"^perm-[0-9a-f]{32}-[0-9]+$".matches(text)
    }
    return Skip
  }
  BadRequest(null, -32600, "Invalid Request")
}

proc log_note(cfg: identity.AcpConfig, text: Str) {
  if cfg.log_file != null {
    let path = fp"{cfg.log_file}"
    let _ = path.write_atomic(text)
  }
}

proc request_id(work: Work) -> Any {
  match work {
    Request(raw) => raw.get("id") ?? null
    Prompt(raw, _) => raw.get("id") ?? null
    Read(_, _) => null
    Poll => null
  }
}

## Serve one ACP client until stdin closes and active turns settle.
export proc serve(cfg: identity.AcpConfig) -> Result[Str?, Error] {
  log_note(cfg, "xfx acp started\n")
  let probe = fs.tempdir()?
  let base = probe.host_path()?.parent()?
  let _ = probe.close()
  let name = f".xfx-acp-{process.current_pid()?}-{random.secure_bytes(8)?.hex()}"
  let base_root = fs.open_root(base)?
  let rel = fp"{name}".require(RelPath)?
  base_root.mkdir(rel, mode: 0o700)
  let control = base / name
  let pointer = base / f".xfx-acp-{process.current_pid()?}"
  var active: Map[Int] = {}
  defer {
    for key in active.keys() {
      match store.abort_id(cfg.home, key) {
        Ok(_) => ()
        Err(problem) => { eprint f"xfx acp: cannot abort session {key} ({truncate_text(problem.message)})" }
      }
    }
    match pointer.remove() {
      Ok(_) => ()
      Err(problem) => { if !(problem is NotFound) { eprint f"xfx acp: cannot remove pointer ({truncate_text(problem.message)})" } }
    }
    match control.remove() {
      Ok(_) => ()
      Err(problem) => { eprint f"xfx acp: cannot remove control ({truncate_text(problem.message)})" }
    }
    log_note(cfg, "xfx acp stopped\n")
  }
  pointer.write_atomic(name)
  let initial: List[Work] = [Read(b"", false), Poll]
  let queue = initial.to_queue()
  var pending_items = initial.len()
  var closed = false
  var stop_signal = null
  for done in queue |> par-map(jobs: 8) { |work| perform(work, cfg, control)? } {
    pending_items = if pending_items > 0 { pending_items - 1 } else { 0 }
    match done {
      Reading(frames, rest, overflow) => {
        pending_items += 1
        queue.push(Read(rest, overflow))
        for frame in frames {
          if frame.malformed {
            eprint "xfx acp: malformed frame"
            protocol.send_error(null, -32700, "Parse error")
            continue
          }
          if frame.oversize {
            protocol.send_error(null, -32600, "message exceeds 1048576 bytes")
            continue
          }
          let line = frame.text
          continue when line.trim().is_empty()
          match classify(line) {
            Skip => {}
            BadRequest(id, code, text) => {
              if code == -32700 { eprint "xfx acp: malformed frame" }
              protocol.send_error(id, code, text)
            }
            Queue(work) => {
              if pending_items >= MAX_PENDING {
                protocol.send_error(request_id(work), -32603, "request queue full")
              } else {
                pending_items += 1
                queue.push(work)
              }
            }
            PromptRequest(work, session) => {
              if pending_items >= MAX_PENDING {
                protocol.send_error(request_id(work), -32603, "request queue full")
              } else {
                let count = if session in active { active[session] } else { 0 }
                active[session] = count + 1
                pending_items += 1
                queue.push(work)
              }
            }
            ClientReply(id, text) => {
              let path = control / f"reply-{id}"
              path.write_atomic(text)
            }
            CancelRequest(session) => {
              let count = if session in active { active[session] } else { 0 }
              if count > 0 {
                let path = control / f"cancel-{session}"
                path.write_atomic("")
              }
            }
          }
        }
      }
      Finished(key) => {
        if !key.is_empty() and key in active {
          let left = active[key] - 1
          if left > 0 { active[key] = left } else { active = active.remove(key) }
        }
      }
      Polled => {
        let pending = unix.take_signals()?
        if !pending.is_empty() and stop_signal == null {
          let received = pending[0]
          (control / "signal").write_atomic(received)
          stop_signal = received
          for key in active.keys() {
            let path = control / f"cancel-{key}"
            path.write_atomic("")
          }
        }
      }
      Ended => {
        closed = true
        for key in active.keys() {
          let path = control / f"cancel-{key}"
          path.write_atomic("")
        }
      }
    }
    if !closed or !active.is_empty() {
      pending_items += 1
      queue.push(Poll)
    }
  }
  Ok(stop_signal)
}
