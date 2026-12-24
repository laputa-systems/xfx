type Auth = {type: Str}
type Permission = {read: Map[Str]}
type AskCommand = {model: Str, effort: Str, resume: Str?, prompt: Str}
type Provider = {protocol: Str, base_url: Str, auth: Auth}
type Settings = {provider: Str, providers: Map[Provider], models: Map[Str], permission: Permission}
type Message = {role: Str, content: Str}
type Session = {version: Int, model: Str, history: List[Message]}
type Usage = {prompt_tokens: Int, completion_tokens: Int}
type Invocation = {name: Str, arguments: Str}
type Tool = {id: Str, type: Str, function: Invocation}
type Choice = {delta: Map[Any], finish_reason: Str?}
type Frame = {model: Str, choices: List[Choice]}
enum ReadDecision { Invalid, Deny, Allow(RelPath) }
enum Event { Text(Str), Request(Tool), Tokens(Usage), Stop, ToolStop }
type ResultText = {text: Str, bytes: Int, truncated: Bool}
type Call = {name: Str, call_id: Str, status: Str, arguments: Map[Any], result: ResultText}

proc command(words: List[Str]) -> Result[AskCommand] {
  var options: Map[Str] = {}
  var i = 1
  while i < words.len() and words[i] != "--" {
    let key = words[i]
    fail f"duplicate option {key}" if key in options
    i += 1
    if key == "--json" {
      options[key] = "yes"
    } else {
      fail f"unsupported option {key}" unless key in ["--provider", "--model", "--effort", "--resume", "--config"] and i < words.len()
      options[key] = words[i]
      i += 1
    }
  }
  fail "expected ask --json with a single prompt after --" unless "--json" in options and i + 2 == words.len()
  fail "only loopback omlx is supported" unless options.get("--provider")? == "omlx"
  fail "unsupported step limit" unless (options.get("--config") ?? "max_agent_steps=2") == "max_agent_steps=2"
  fail "unsupported effort" unless options.get("--effort")? == "low"
  guard let model = options.get("--model") else { fail "missing model" }
  fail "empty model" if model.is_empty()
  Ok(AskCommand(model:, effort: options["--effort"], resume: if "--resume" in options { options["--resume"] } else { null }, prompt: words[i + 1]))
}

proc decode(data: Str, model: Str) -> Result[Event] {
  let raw = json.decode(data)?
  let frame = raw.require(Frame)?
  fail "different response model" unless frame.model == model
  if frame.choices.is_empty() {
    let usage = raw.require(Map[Any])?["usage"].require(Usage)?
    fail "negative usage" if usage.prompt_tokens < 0 or usage.completion_tokens < 0
    return Ok(Tokens(usage))
  }
  fail "expected one choice" unless frame.choices.len() == 1
  let choice = frame.choices[0]
  if let reason = choice.finish_reason {
    fail "nonempty finish delta" unless choice.delta.is_empty()
    return match reason {
      "stop" => Ok(Stop)
      "tool_calls" => Ok(ToolStop)
      else => { fail "unsupported finish reason" }
    }
  }
  if let Ok(calls) = choice.delta.get("tool_calls") {
    let tools = calls.require(List[Tool])?
    fail "expected one tool" unless tools.len() == 1 and "content" not in choice.delta
    return Ok(Request(tools[0]))
  }
  Ok(Text(choice.delta["content"].require()?))
}

proc authorize(arguments: Map[Any], rules: Map[Str]) -> Result[ReadDecision] {
  fail "expected only path" unless arguments.keys() == ["path"]
  guard let name = arguments["path"].require(Str) else { return Ok(Invalid) }
  return Ok(Deny) unless rx"^[A-Za-z0-9_][A-Za-z0-9_.-]*$".matches(name) and (rules.get(name) ?? "deny") == "allow"
  Ok(Allow(fp"{name}".require()?))
}

proc perform(tool: Tool, rules: Map[Str]) -> Result[Call] {
  fail "unsupported tool request" unless tool.type == "function" and tool.function.name == "read_file" and !tool.id.is_empty()
  let arguments = json.decode(tool.function.arguments)?.require(Map[Any])?
  let decision = authorize(arguments, rules)?
  let text = match decision {
    Invalid => "read_file field \"path\" must be a string"
    Deny => json.encode({error: {type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: "read_file"}})?
    Allow(name) => {
      let root = fs.open_root(p".")?
      let file = root.read_regular(name, max_bytes: 16384)?
      let lines = (file.data as Str).lines()
      let numbered = [f"{i + 1}\t{lines[i]}" for i in range(lines.len())]
      f"<path>{name}</path>\n<content>\n{numbered.join("\n")}\n</content>"
    }
  }
  let status = if decision is Allow(_) { "success" } else { "error" }
  let result = ResultText(text:, bytes: bytes.from_text(text).len(), truncated: false)
  Ok(Call(name: tool.function.name, call_id: tool.id, status:, arguments:, result:))
}

proc ask(cmd: AskCommand) {
  let home = fs.open_root(fp"{e"HOME"?}")?
  let state = home.open_root(p".fx")?
  let config = state.read_regular(p"settings.json", max_bytes: 65536)?
  let settings = json.decode(config.data as Str)?.require(Settings)?
  fail "model selection mismatch" unless settings.provider == "omlx" and settings.models.get("omlx")? == cmd.model
  let provider = settings.providers["omlx"]
  fail "unsupported connection" unless provider.protocol == "openai-chat-completions" and provider.auth.type == "none"
  fail "expected loopback URL" unless rx"^http://127\.0\.0\.1:[0-9]{1,5}/v1$".matches(provider.base_url)
  let id = cmd.resume ?? random.secure_bytes(16)?.hex()
  fail "invalid session" unless rx"^[a-f0-9]{32}$".matches(id)
  let path = fp"session-{id}.json".require(RelPath)?
  var history: List[Message] = []
  if cmd.resume != null {
    let stored = state.read_regular(path, max_bytes: 524288)?
    let prior = json.decode(stored.data as Str)?.require(Session)?
    fail "incompatible session" unless prior.version == 1 and prior.model == cmd.model
    history = prior.history
  }
  history += [Message(role: "user", content: cmd.prompt)]
  var messages: List[Any] = [m for m in history]
  var calls: List[Call] = []
  var inputs = 0
  var outputs = 0
  let schema = {type: "object", properties: {path: {type: "string"}}, required: ["path"], additionalProperties: false}
  let tools = [{type: "function", function: {name: "read_file", parameters: schema}}]
  for step in range(2) {
    let payload = json.encode({model: cmd.model, reasoning_effort: cmd.effort, stream: true, stream_options: {include_usage: true}, messages, tools})?
    let response = net.open({method: "POST", url: provider.base_url + "/chat/completions", headers: [{name: "Content-Type", value: "application/json"}], body: bytes.from_text(payload), redirects: 0, timeout: 10s, max_body_bytes: 1048576})?
    fail "provider rejected request" unless response.status == 200
    let types = [h.value.split(";")[0].trim().lower() for h in response.headers if h.name.lower() == "content-type"]
    fail "expected event stream" unless types == ["text/event-stream"]
    var pending = b""
    var output = ""
    var request: Tool? = null
    var finished = false
    var accounted = false
    var done = false
    while !done {
      guard let part = response.read(8192)? else { fail "incomplete stream" }
      pending = bytes.concat([pending, part])
      while let offset = pending.find(b"\n") {
        let line = (pending[..offset] as Str).trim()
        pending = pending[offset + 1..]
        continue if line.is_empty() or line.starts_with(":")
        fail "malformed stream" unless line.starts_with("data:")
        let data = line.byte_slice(5).trim()
        if data == "[DONE]" {
          done = true
          break
        }
        match decode(data, cmd.model)? {
          Text(fragment) => {
            fail "unexpected content" if finished or request != null
            output += fragment
          }
          Request(tool) => {
            fail "unexpected tool" if finished or step != 0 or request != null or !output.is_empty()
            request = tool
          }
          Stop => {
            fail "unexpected stop" if finished or request != null
            finished = true
          }
          ToolStop => {
            fail "missing tool" if finished or request == null
            finished = true
          }
          Tokens(usage) => {
            fail "unexpected usage" if !finished or accounted
            inputs += usage.prompt_tokens
            outputs += usage.completion_tokens
            accounted = true
          }
        }
      }
    }
    fail "missing finish" unless finished
    if let tool = request {
      let call = perform(tool, settings.permission.read)?
      calls += [call]
      messages += [{role: "assistant", tool_calls: [tool]}, {role: "tool", tool_call_id: tool.id, content: call.result.text}]
      continue
    }
    fail "missing usage" unless accounted
    history += [Message(role: "assistant", content: output)]
    let saved = json.encode(Session(version: 1, model: cmd.model, history:))?
    fail "session full" if bytes.from_text(saved).len() > 524288
    state.write_atomic(path, saved, mode: 0o600)
    let usage = {input_tokens: inputs, output_tokens: outputs}
    print (json.encode({output, final_output: output, exit_code: 0, model: cmd.model, session_id: id, usage, tool_calls: calls})?)
    return
  }
  fail "step limit"
}

on INT [process] {
  exit 130
}

if args.is_empty() or args[0] != "ask" {
  eprint "xfx: expected ask"
  exit 1
}
ask(command(args)?)
