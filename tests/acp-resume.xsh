use bytes
use fs
use json
use net
use process
use session.observe
use session.store

type Client = {child: ProcessHandle, responses: Map[Int, Map[Any]], next_id: Int}
type Call = {client: Client, result: Map[Any]}

proc write_line(child: ProcessHandle, value: Map[Any]) {
  let text = json.encode(value)? + "\n"
  var rest = bytes.from_text(text)
  while !rest.is_empty() {
    let count = child.write_stdin(rest, timeout: 10s)?
    rest = rest.slice(count)
  }
}

proc read_one(child: ProcessHandle) -> Result[Map[Any], Error] {
  guard let line = child.read_stdout_line(65536, timeout: 20s)? else { fail "acp stdout closed" }
  json.decode(line as Str)?.require()?
}

proc await_response(input: Client, wanted: Int) -> Result[Client, Error] {
  var client = input
  loop {
    return Ok(client) when wanted in client.responses
    let message = read_one(client.child)?
    if "id" in message and !("method" in message) {
      let id = message.get("id")?.require(Int)?
      client = {...client, responses: client.responses.set(id, message)}
    }
  }
}

proc rpc(input: Client, method: Str, params: Map[Any]) -> Result[Call, Error] {
  let id = input.next_id
  let pending = {...input, next_id: id + 1}
  write_line(pending.child, {jsonrpc: "2.0", id: id, method: method, params: params})
  let client = await_response(pending, id)?
  let message = client.responses.get(id)?.require(Map[Any])?
  let error_value = message.get("error") ?? null
  fail f"rpc error {method}: {json.encode(error_value)?}" when error_value != null
  let result = message.get("result")?.require(Map[Any])?
  Ok(Call(client:, result:))
}

proc settings_for(port: Int) -> Map[Any] {
  let provider: Any = {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}, model_metadata: {"local-model": {context_window: 131072, max_output_tokens: 8192, reasoning_efforts: {low: {reasoning_effort: "low"}}}}}
  let permission: Map[Any] = {"*": "deny", read: "allow"}
  {permission: permission, provider: "omlx", auto_upgrade: false, providers: {omlx: provider}, models: {omlx: "local-model"}, tools: ["read_file"]}
}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  if !sizes.is_empty() {
    while body.len() < sizes[0] {
      let part = peer.recv(8192)?
      assert !part.is_empty()
      body = bytes.concat([body, part])
    }
  }
  body.utf8()
}

proc final_sse(text: Str, usage_in: Int, usage_out: Int) -> Str {
  let rows: List[Any] = [
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: usage_in, completion_tokens: usage_out, total_tokens: usage_in + usage_out}},
  ]
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  parts.join("\n\n") + "\n\ndata: [DONE]\n\n"
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc serve_one(listener: TcpListener) -> Result[Str, Error] {
  let peer = listener.accept(timeout: 25s)?
  let body = read_request(peer)?
  answer(peer, final_sse("resumed answer", 9, 3))
  Ok(body)
}

proc drive(root: Path, home: Path, modules: Str, runtime: Path, work: Path, session_id: Str) -> Result[Str, Error] {
  let script = f"cd '{work}' && exec env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{runtime}' '{root}/src/main.xsh' -- acp --provider omlx --model local-model --effort low 2>'{home}/child.err'"
  let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
  var client = Client(child:, responses: {}, next_id: 1)
  let init = rpc(client, "initialize", {protocolVersion: 1, clientCapabilities: {fs: {readTextFile: false, writeTextFile: false}, terminal: false}})?
  client = init.client
  assert init.result.get("protocolVersion")? == 1
  let capabilities = init.result.get("agentCapabilities")?.require(Map[Any])?
  let sessions = capabilities.get("sessionCapabilities")?.require(Map[Any])?
  assert "resume" in sessions
  let resumed = rpc(client, "session/resume", {sessionId: session_id, cwd: f"{work}", mcpServers: []})?
  client = resumed.client
  let options = resumed.result.get("configOptions")?.require(List[Any])?
  assert !options.is_empty()
  let done = rpc(client, "session/prompt", {sessionId: session_id, prompt: [{type: "text", text: "continue after crash"}]})?
  client = done.client
  assert done.result.get("stopReason")? == "end_turn"
  let usage = done.result.get("usage")?.require(Map[Any])?
  assert usage.get("inputTokens")? == 9 and usage.get("outputTokens")? == 3
  client.child.close_stdin()
  let status = wait client.child?
  assert status.exited_with(0)
  Ok("done")
}

test acp_resume_recovers_hard_killed_pending_turn {
  let root = fs.cwd()?.resolve()?
  let runtime = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let work = home / "work"
    work.mkdir()
    (home / ".fx").mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    (home / ".fx/settings.json").write(json.encode(settings_for(port))?)
    let session_id = "44444444444444444444444444444444"
    let seeded = store.begin(home / ".fx", f"{work}", session_id, "omlx", "local-model", false)?
    store.pending(seeded, [{role: "user", content: "interrupted prompt"}])
    store.effect(seeded, [{role: "user", content: "interrupted prompt"}, {role: "assistant", content: "", tool_calls: [{id: "call-1", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]}])
    let log_before = (home / f".fx/sessions/v2/{session_id}/log.jsonl").read_text()?
    assert !("turn_interrupted" in log_before) and "\"kind\":\"effect_pending\"" in log_before
    let outcomes = ["server", "client"] |> par-map(jobs: 2) { |job|
      if job == "server" {
        "SERVER:" + json.encode(serve_one(listener)?)?
      } else {
        "CLIENT:" + drive(root, home, modules, runtime, work, session_id)?
      }
    } |> collect()
    assert "CLIENT:done" in outcomes
    let server_body = json.decode(outcomes[0].replace("SERVER:", with: ""))?.require(Str)?
    assert "\"content\":\"continue after crash\"" in server_body
    assert !("interrupted prompt" in server_body)
    let log_after = (home / f".fx/sessions/v2/{session_id}/log.jsonl").read_text()?
    assert "\"kind\":\"turn_interrupted\"" in log_after
    assert "\"reason\":\"interrupted\"" in log_after
    assert "\"kind\":\"turn_committed\"" in log_after
    assert log_after.count_chars() > log_before.count_chars()
    let observed = observe.observe_session(home / ".fx", session_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let lifecycle = doc.get("lifecycle")?.require(List[Any])?
    assert lifecycle.len() == 1 and lifecycle[0].require(Map[Any])?.get("kind")? == "interrupted"
    assert lifecycle[0].require(Map[Any])?.get("turn_id")? == 1
    let entries = doc.get("entries")?.require(List[Any])?
    let committed = [entry for entry in entries if entry.require(Map[Any])?.get("committed")? == true]
    let uncommitted = [entry for entry in entries if entry.require(Map[Any])?.get("committed")? == false]
    assert committed.len() == 2 and uncommitted.len() == 2
    assert committed[0].require(Map[Any])?.get("text")? == "continue after crash"
    assert uncommitted[0].require(Map[Any])?.get("text")? == "interrupted prompt"
    assert uncommitted[1].require(Map[Any])?.get("kind")? == "tool_call"
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 1 and usage[0].require(Map[Any])?.get("input_tokens")? == 9
  }
}
