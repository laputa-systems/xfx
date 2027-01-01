##! Child route settings, ordered pre-edit fallback, remembered exhaustion cooldown and its limits.

use bytes
use composition.child as child_actions
use composition.subagent as child_tool
use config.identity
use fs
use json
use net
use permission.mode as pmode
use permission.rules as permission
use session.child
use session.route_fallback as route_fallback
use session.store
use time
use turn.runtime

type ToolCall = {id: Str, name: Str, arguments: Str}
type Wire = {status: Int, reason: Str, content_type: Str, body: Str}
type Side = {job: Str, bodies: List[Str]}
type AskRun = {code: Int, err: Str}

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
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc text_sse(text: Str, model: Str, inputs = 9, outputs = 3) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: inputs, completion_tokens: outputs, total_tokens: inputs + outputs}},
  ])
}

proc tool_sse(calls: List[ToolCall], model: Str) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(calls.len()) {
      let call = calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let finish: Any = {id: "chat-tool", model: model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield finish
    let usage: Any = {id: "chat-tool", model: model, choices: [], usage: {prompt_tokens: 8, completion_tokens: 2, total_tokens: 10}}
    yield usage
  }
  sse(rows)
}

proc json_wire(status: Int, reason: Str, body: Str) -> Wire {
  Wire(status:, reason:, content_type: "application/json", body:)
}

proc sse_wire(body: Str) -> Wire {
  Wire(status: 200, reason: "OK", content_type: "text/event-stream", body:)
}

proc respond(peer: TcpConnection, reply: Wire) {
  let head = f"HTTP/1.1 {reply.status} {reply.reason}\r\nContent-Type: {reply.content_type}\r\nContent-Length: {reply.body.byte_len()}\r\nConnection: close\r\n\r\n"
  let _ = peer.send(bytes.from_text(head))
  let _ = peer.send(bytes.from_text(reply.body))
  let _ = peer.close()
}

proc serve(listener: TcpListener, stop: Path, wires: List[Wire]) -> Result[List[Str], Error] {
  var bodies: List[Str] = []
  let deadline = (time.monotonic() ?? 0) + 30000000000
  loop {
    break when stop.exists() ?? false
    fail "listener timed out" if (time.monotonic() ?? 0) >= deadline
    match listener.accept(timeout: 100ms) {
      Ok(conn) => {
        let body = read_request(conn)?
        bodies += [body]
        let index = bodies.len() - 1
        if index < wires.len() {
          respond(conn, wires[index])
        } else {
          respond(conn, json_wire(500, "Internal Server Error", "{\"error\":{\"message\":\"unexpected request\"}}"))
        }
      }
      Err(problem) => {
        continue when problem is Timeout
        return Err(problem)
      }
    }
  }
  Ok(bodies)
}

proc parsed(body: Str) -> Result[Map[Any], Error] {
  json.decode(body)?.require()?
}

proc model_of(body: Str) -> Result[Str, Error] {
  parsed(body)?.get("model")?.require()?
}

proc messages(body: Str) -> Result[List[Any], Error] {
  parsed(body)?.get("messages")?.require()?
}

proc tool_result(body: Str) -> Result[Map[Any], Error] {
  let rows = messages(body)?
  let tail = rows[-1].require(Map[Any])?
  assert tail.get("role")? == "tool", "expected a tool result message"
  let content = tail.get("content")?.require(Str)?
  json.decode(content)?.require()?
}

proc side_of(results: List[Side], job: Str) -> List[Str] {
  for found in results {
    return found.bodies when found.job == job
  }
  []
}

proc route_of(provider: Str, name: Str, url: Str, model: Str, effort: Str) -> identity.SubagentRoute {
  identity.SubagentRoute(provider:, route: name, url:, model:, effort:, auth_path: null)
}

proc parent_cmd(fx: Path, workspace: Str, routes: List[identity.SubagentRoute]) -> Result[identity.Ask, Error] {
  let policy: Map[Any] = {"*": "deny", read: "allow", edit: "allow", shell: "deny", subagent: "allow"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  fx.mkdir()
  Ok(identity.Ask(
    home: fx, provider: "omlx", route: identity.route_of_name("local")?, url: "http://127.0.0.1:1/v1",
    model: "local-model", effort: identity.effort_of("low")?, prompt: "", mode: .Json, resume: null, save: false,
    steps: 20, timeout: 60s, timeout_ms: 60000, rules:, policy:, permission_mode: pmode.Ask, workspace:,
    mcp_limit: 0, system: "", tools: ["read_file", "subagent"], auth_path: null,
    subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 6, timeout_ms: 30000, routes:),
  ))
}

proc start_child(cmd: identity.Ask, parent_id: Str, workspace: Str, prompt: Str) -> Result[Map[Any], Error] {
  let call = match child_tool.parse({action: "start", prompt: prompt}) {
    Ok(found) => found
    Err(_) => { fail "start call rejected" }
  }
  let outcome = child_actions.perform(cmd, parent_id, workspace, call)?
  json.decode(outcome.text)?.require()?
}

proc wait_child(fx: Path, id: Str, parent_id: Str, workspace: Str) -> Result[child.ChildRecord, Error] {
  let deadline = (time.monotonic() ?? 0) + 20000000000
  loop {
    let record = child.status(fx, id, parent_id, workspace)?
    return Ok(record) if child.is_terminal(record.state)
    fail "child did not settle" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc write_exhaustion(work: Path, routes: Map[Any]) {
  let path = work / ".work/xfx/exhaustion.json"
  path.parent().mkdir()
  path.write(json.encode({v: 1, routes: routes})? + "\n", mode: 0o600)
}

proc exhaustion_routes(work: Path) -> Map[Any] {
  let path = work / ".work/xfx/exhaustion.json"
  assert path.exists() ?? false, "exhaustion store was not written"
  let doc: Map[Any] = json.decode(path.read_text()?)?.require()?
  assert doc.get("v")? == 1
  doc.get("routes")?.require(Map[Any])?
}

proc private_key(home: Path, name: Str, value: Str) -> Path {
  let path = home / name
  path.write(value + "\n", mode: 0o600)
  path
}

proc write_settings(fx: Path, key_file: Path, block: Map[Any]) {
  let omlx = {protocol: "openai-chat-completions", base_url: "http://127.0.0.1:1/v1", auth: {type: "none"}}
  let go = {protocol: "openai-chat-completions", base_url: "http://127.0.0.1:2/v1", auth: {type: "none"}}
  let openrouter = {protocol: "openai-chat-completions", base_url: "http://127.0.0.1:3/v1", auth: {type: "file", path: f"{key_file}"}}
  let gateway = {protocol: "vercel-ai-gateway", base_url: "https://ai-gateway.vercel.sh/v1", auth: {type: "file", path: f"{key_file}"}}
  let settings: Map[Any] = {
    provider: "omlx",
    models: {omlx: "local-model", "opencode-go": "deepseek-v4.1-flash", openrouter: "deepseek/deepseek-v4.1-flash-1214", gateway: "deepseek/deepseek-v4.1-flash-1214"},
    providers: {omlx: omlx, "opencode-go": go, openrouter: openrouter, gateway: gateway},
    permission: {"*": "deny", read: "allow", subagent: "allow"},
    tools: ["read_file", "subagent"],
    subagent: block,
  }
  fx.mkdir()
  (fx / "settings.json").write(json.encode(settings)?)
}

proc parse_with(fx: Path, key_file: Path, block: Map[Any]) -> Result[identity.Ask, Error] {
  write_settings(fx, key_file, block)
  let parsed = env ({FX_HOME: f"{fx}"}) { identity.parse(["ask", "--no-save", "--provider", "omlx", "hi"]) }
  parsed ?? { |cause| return Err(cause) }
}

test subagent_routes_settings_parse_and_refuse_invalid_blocks {
  tempdir home {
    let key_file = private_key(home, "routes.key", "sk-or-test-key-0123456789")
    let fx = home / "fx"
    let valid: Map[Any] = {
      model: "child-model", effort: "high", max_steps: 4, timeout_seconds: 30,
      routes: [
        {provider: "opencode-go", model: "deepseek-v4.1-flash", effort: "high"},
        {provider: "openrouter", model: "deepseek/deepseek-v4.1-flash-1214", effort: "max"},
        {provider: "gateway", model: "deepseek/deepseek-v4.1-flash-1214", effort: "low"},
        {provider: "omlx", model: "child-model", effort: "max"},
      ],
    }
    let cmd = parse_with(fx, key_file, valid) ?? { |_| fail "valid subagent routes were refused" }
    guard let settings = cmd.subagent else { fail "subagent settings missing" }
    assert settings.routes.len() == 4
    assert settings.routes[0].provider == "opencode-go" and settings.routes[0].route == "go"
    assert settings.routes[0].url == "http://127.0.0.1:2/v1/chat/completions"
    assert settings.routes[0].model == "deepseek-v4.1-flash" and settings.routes[0].effort == "high" and settings.routes[0].auth_path == null
    assert settings.routes[1].route == "router" and settings.routes[1].auth_path == f"{key_file}"
    assert settings.routes[2].route == "gateway" and settings.routes[2].url == "https://ai-gateway.vercel.sh/v4/ai/language-model"
    assert settings.routes[3].route == "local" and settings.routes[3].effort == "max"
    let defaulted: Map[Any] = {model: "child-model", effort: "high"}
    let plain = parse_with(fx, key_file, defaulted) ?? { |_| fail "valid default subagent settings were refused" }
    guard let single = plain.subagent else { fail "subagent settings missing" }
    assert single.routes.is_empty()
    let targets = route_fallback.candidates(single, plain.provider, plain.route, plain.url, plain.auth_path)
    assert targets.len() == 1
    assert targets[0].provider == "omlx" and targets[0].route == "local" and targets[0].model == "child-model"
    assert targets[0].effort == "high" and targets[0].url == plain.url and targets[0].auth_path == null
    let bad_cases: List[Any] = [
      {expected: "unknown subagent route provider", block: {routes: [{provider: "nope", model: "m", effort: "high"}]}},
      {expected: "unknown subagent route setting", block: {routes: [{provider: "omlx", model: "m", effort: "high", extra: 1}]}},
      {expected: "invalid subagent routes", block: {routes: []}},
      {expected: "invalid subagent routes", block: {routes: "nope"}},
      {expected: "invalid subagent route", block: {routes: ["nope"]}},
      {expected: "unknown subagent route setting", block: {routes: [{provider: "omlx", model: "m", effort: "high", routes: []}]}},
      {expected: "invalid subagent route model", block: {routes: [{provider: "omlx", effort: "high"}]}},
      {expected: "empty subagent route model", block: {routes: [{provider: "omlx", model: " ", effort: "high"}]}},
      {expected: "unknown --effort", block: {routes: [{provider: "omlx", model: "m", effort: "turbo"}]}},
      {expected: "unapproved --model or --effort", block: {routes: [{provider: "openrouter", model: "wrong-model", effort: "max"}]}},
      {expected: "unapproved --model or --effort", block: {routes: [{provider: "openrouter", model: "deepseek/deepseek-v4.1-flash-1214", effort: "medium"}]}},
      {expected: "unapproved --model or --effort", block: {routes: [{provider: "gateway", model: "wrong-model", effort: "low"}]}},
    ]
    for item in bad_cases {
      let case_fields = item.require(Map[Any])?
      let expected = case_fields.get("expected")?.require(Str)?
      let block = case_fields.get("block")?.require(Map[Any])?
      match parse_with(fx, key_file, block) {
        Ok(_) => { fail f"invalid subagent routes were accepted: {expected}" }
        Err(cause) => { assert expected in cause.message, f"expected {expected}, got {cause.message}" }
      }
    }
  }
}

test subagent_start_falls_back_to_second_route_before_edits {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let stop = home / "stop"
    let parent_id = "11111111111111111111111111111111"
    let listener_a = net.listen("127.0.0.1", 0)?
    let listener_b = net.listen("127.0.0.1", 0)?
    let a = route_of("a", "configured", f"http://127.0.0.1:{listener_a.port}/v1", "model-a", "high")
    let b = route_of("b", "local", f"http://127.0.0.1:{listener_b.port}/v1", "model-b", "low")
    let wires_a = [json_wire(429, "Too Many Requests", "{\"error\":{\"type\":\"GoUsageLimitError\",\"message\":\"monthly limit, resets in 1d 14h\"}}")]
    let wires_b = [sse_wire(text_sse("child on backup", "model-b")?)]
    let results: List[Side] = ["drive", "a", "b"] |> par-map(jobs: 3) { |job|
      if job == "a" { {job: "a", bodies: serve(listener_a, stop, wires_a)?} } else if job == "b" {
        {job: "b", bodies: serve(listener_b, stop, wires_b)?}
      } else {
        let cmd = parent_cmd(fx, f"{work}", [a, b])?
        let started = start_child(cmd, parent_id, f"{work}", "child task")?
        let id = started.get("session")?.require(Str)?
        assert id.count_chars() == 32 and (started.get("status")? == "running" or started.get("status")? == "queued")
        let record = wait_child(fx, id, parent_id, f"{work}")?
        let _ = stop.write_atomic("1")
        let failure = record.error ?? ""
        assert record.state == child.STATE_COMPLETED, f"child state {record.state} error {failure}"
        guard let result = record.result else { fail "missing child result" }
        assert result.text == "child on backup"
        guard let route = record.route else { fail "selected route was not recorded" }
        assert route.provider == "b" and route.model == "model-b" and route.effort == "low"
        assert record.model == "model-b" and record.effort == "low"
        assert record.route_status == child.ROUTE_FALLBACK
        assert record.routes_tried == ["a/model-a@high", "b/model-b@low"], json.encode(record.routes_tried)?
        guard let detail = record.fallback_detail else { fail "fallback detail was not recorded" }
        assert "a/model-a@high" in detail and "provider request rejected (429)" in detail and "GoUsageLimitError" in detail
        let view = child_actions.snapshot(id, record)
        let view_route = view.get("route")?.require(Map[Any])?
        assert view_route.get("provider")? == "b" and view_route.get("model")? == "model-b" and view_route.get("effort")? == "low"
        assert view.get("model")? == "model-b" and view.get("effort")? == "low"
        assert view.get("route_status")? == "fallback"
        assert view.get("routes_tried")?.require(List[Any])?.len() == 2
        assert view.get("fallback_detail")?.require(Str)? == detail
        {job: "drive", bodies: [id]}
      }
    } |> collect()
    let bodies_a = side_of(results, "a")
    let bodies_b = side_of(results, "b")
    assert bodies_a.len() == 1 and bodies_b.len() == 1, f"a={bodies_a.len()} b={bodies_b.len()}"
    assert model_of(bodies_a[0])? == "model-a" and model_of(bodies_b[0])? == "model-b"
    let id = side_of(results, "drive")[0]
    let inspected = store.inspect(fx, id)?
    assert inspected.provider == "a" and inspected.model == "model-a"
    let routes = exhaustion_routes(work)
    assert "a/model-a" in routes and "b/model-b" not in routes
    let entry = routes["a/model-a"].require(Map[Any])?
    assert entry.get("reason")? == "usage_limit"
    let recorded = entry.get("recorded_at")?.require(Int)?
    let reset = entry.get("reset_at")?.require(Int)?
    assert recorded > 0 and reset - recorded == 136800000, f"reset delay {reset - recorded}"
    let source = entry.get("source")?.require(Str)?
    assert "GoUsageLimitError" in source and source.byte_len() <= 500
  }
}

test subagent_skips_cooldown_route_and_expired_entries_are_ignored_and_pruned {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let stop = home / "stop"
    let parent_id = "11111111111111111111111111111111"
    let listener_a = net.listen("127.0.0.1", 0)?
    let listener_b = net.listen("127.0.0.1", 0)?
    let a = route_of("a", "configured", f"http://127.0.0.1:{listener_a.port}/v1", "model-a", "high")
    let b = route_of("b", "local", f"http://127.0.0.1:{listener_b.port}/v1", "model-b", "low")
    let wires_a = [sse_wire(text_sse("child on primary", "model-a")?)]
    let wires_b = [sse_wire(text_sse("child on backup", "model-b")?)]
    let results: List[Side] = ["drive", "a", "b"] |> par-map(jobs: 3) { |job|
      if job == "a" { {job: "a", bodies: serve(listener_a, stop, wires_a)?} } else if job == "b" {
        {job: "b", bodies: serve(listener_b, stop, wires_b)?}
      } else {
        let cmd = parent_cmd(fx, f"{work}", [a, b])?
        let now = time.now()
        write_exhaustion(work, {
          "a/model-a": {reason: "usage_limit", recorded_at: now, reset_at: now + 3600000, source: "monthly limit"},
          "stale/model-x": {reason: "rate_limit", recorded_at: now - 9000000, reset_at: now - 1000, source: "old refusal"},
        })
        let first = start_child(cmd, parent_id, f"{work}", "skipped task")?
        let first_id = first.get("session")?.require(Str)?
        let skipped = wait_child(fx, first_id, parent_id, f"{work}")?
        let skip_failure = skipped.error ?? ""
        assert skipped.state == child.STATE_COMPLETED, f"child state {skipped.state} error {skip_failure}"
        guard let skipped_route = skipped.route else { fail "selected route was not recorded" }
        assert skipped_route.provider == "b" and skipped_route.model == "model-b"
        assert skipped.route_status == child.ROUTE_SKIPPED
        assert skipped.routes_tried == ["b/model-b@low"]
        guard let detail = skipped.fallback_detail else { fail "cooldown skip was not recorded" }
        assert "a/model-a@high" in detail and "exhausted until" in detail and "usage_limit" in detail
        let after_skip = exhaustion_routes(work)
        assert "a/model-a" in after_skip and "stale/model-x" not in after_skip
        write_exhaustion(work, {"a/model-a": {reason: "usage_limit", recorded_at: now - 9000000, reset_at: now - 5000, source: "expired"}})
        let second = start_child(cmd, parent_id, f"{work}", "expired task")?
        let second_id = second.get("session")?.require(Str)?
        let resumed_route = wait_child(fx, second_id, parent_id, f"{work}")?
        let _ = stop.write_atomic("1")
        let resumed_failure = resumed_route.error ?? ""
        assert resumed_route.state == child.STATE_COMPLETED, f"child state {resumed_route.state} error {resumed_failure}"
        guard let chosen = resumed_route.route else { fail "selected route was not recorded" }
        assert chosen.provider == "a" and chosen.model == "model-a"
        assert resumed_route.route_status == child.ROUTE_SELECTED
        assert resumed_route.routes_tried == ["a/model-a@high"] and resumed_route.fallback_detail == null
        assert exhaustion_routes(work).is_empty()
        {job: "drive", bodies: [first_id, second_id]}
      }
    } |> collect()
    let bodies_a = side_of(results, "a")
    let bodies_b = side_of(results, "b")
    assert bodies_a.len() == 1 and bodies_b.len() == 1, f"a={bodies_a.len()} b={bodies_b.len()}"
    assert model_of(bodies_a[0])? == "model-a" and model_of(bodies_b[0])? == "model-b"
  }
}

test subagent_does_not_switch_routes_after_a_tool_effect_is_committed {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    (work / "note.txt").write("note body")
    let fx = home / "fx"
    let stop = home / "stop"
    let parent_id = "11111111111111111111111111111111"
    let listener_a = net.listen("127.0.0.1", 0)?
    let listener_b = net.listen("127.0.0.1", 0)?
    let a = route_of("a", "configured", f"http://127.0.0.1:{listener_a.port}/v1", "model-a", "high")
    let b = route_of("b", "local", f"http://127.0.0.1:{listener_b.port}/v1", "model-b", "low")
    let calls = [ToolCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)]
    let wires_a = [
      sse_wire(tool_sse(calls, "model-a")?),
      json_wire(429, "Too Many Requests", "{\"error\":{\"type\":\"GoUsageLimitError\",\"message\":\"monthly limit\"}}"),
    ]
    let wires_b = [sse_wire(text_sse("must not run", "model-b")?)]
    let results: List[Side] = ["drive", "a", "b"] |> par-map(jobs: 3) { |job|
      if job == "a" { {job: "a", bodies: serve(listener_a, stop, wires_a)?} } else if job == "b" {
        {job: "b", bodies: serve(listener_b, stop, wires_b)?}
      } else {
        let cmd = parent_cmd(fx, f"{work}", [a, b])?
        let started = start_child(cmd, parent_id, f"{work}", "read task")?
        let id = started.get("session")?.require(Str)?
        let failed = wait_child(fx, id, parent_id, f"{work}")?
        let _ = stop.write_atomic("1")
        assert failed.state == child.STATE_FAILED, f"child state {failed.state}"
        guard let message = failed.error else { fail "failed child has no error" }
        assert "provider request rejected (429)" in message and "GoUsageLimitError" in message
        assert "all subagent routes are exhausted" not in message
        guard let route = failed.route else { fail "selected route was not recorded" }
        assert route.provider == "a" and route.model == "model-a"
        assert failed.route_status == child.ROUTE_SELECTED
        assert failed.routes_tried == ["a/model-a@high"]
        assert failed.fallback_detail == null and failed.result == null
        {job: "drive", bodies: [id]}
      }
    } |> collect()
    let bodies_a = side_of(results, "a")
    let bodies_b = side_of(results, "b")
    assert bodies_a.len() == 2 and bodies_b.is_empty(), f"a={bodies_a.len()} b={bodies_b.len()}"
    assert model_of(bodies_a[1])? == "model-a"
    let id = side_of(results, "drive")[0]
    let inspected = store.inspect(fx, id)?
    assert inspected.life == .Empty
    let routes = exhaustion_routes(work)
    assert "a/model-a" in routes
    assert routes["a/model-a"].require(Map[Any])?.get("reason")? == "usage_limit"
  }
}

test subagent_all_routes_exhausted_fails_and_start_skips_cooldowns {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let stop = home / "stop"
    let parent_id = "11111111111111111111111111111111"
    let listener_a = net.listen("127.0.0.1", 0)?
    let listener_b = net.listen("127.0.0.1", 0)?
    let a = route_of("a", "configured", f"http://127.0.0.1:{listener_a.port}/v1", "model-a", "high")
    let b = route_of("b", "local", f"http://127.0.0.1:{listener_b.port}/v1", "model-b", "low")
    let wires_a = [json_wire(429, "Too Many Requests", "{\"error\":{\"type\":\"GoUsageLimitError\",\"message\":\"monthly limit, resets in 2h\"}}")]
    let wires_b = [json_wire(429, "Too Many Requests", "{\"error\":{\"type\":\"rate_limit_exceeded\",\"message\":\"rate limited\"}}")]
    let results: List[Side] = ["drive", "a", "b"] |> par-map(jobs: 3) { |job|
      if job == "a" { {job: "a", bodies: serve(listener_a, stop, wires_a)?} } else if job == "b" {
        {job: "b", bodies: serve(listener_b, stop, wires_b)?}
      } else {
        let cmd = parent_cmd(fx, f"{work}", [a, b])?
        let started = start_child(cmd, parent_id, f"{work}", "doomed task")?
        let id = started.get("session")?.require(Str)?
        let failed = wait_child(fx, id, parent_id, f"{work}")?
        assert failed.state == child.STATE_FAILED, f"child state {failed.state}"
        guard let message = failed.error else { fail "failed child has no error" }
        assert message.starts_with("all subagent routes are exhausted:"), message
        assert "a/model-a@high" in message and "b/model-b@low" in message and "provider request rejected (429)" in message
        guard let route = failed.route else { fail "selected route was not recorded" }
        assert route.provider == "b" and route.model == "model-b"
        assert failed.route_status == child.ROUTE_EXHAUSTED
        assert failed.routes_tried == ["a/model-a@high", "b/model-b@low"]
        guard let detail = failed.fallback_detail else { fail "exhaustion detail was not recorded" }
        assert "a/model-a@high" in detail and "provider request rejected (429)" in detail
        let routes = exhaustion_routes(work)
        let entry_a = routes["a/model-a"].require(Map[Any])?
        assert entry_a.get("reason")? == "usage_limit"
        assert entry_a.get("reset_at")?.require(Int)? - entry_a.get("recorded_at")?.require(Int)? == 7200000
        let entry_b = routes["b/model-b"].require(Map[Any])?
        assert entry_b.get("reason")? == "rate_limit"
        assert entry_b.get("reset_at")?.require(Int)? - entry_b.get("recorded_at")?.require(Int)? == 3600000
        let second = start_child(cmd, parent_id, f"{work}", "blocked task")?
        let second_id = second.get("session")?.require(Str)?
        assert second.get("status")? == "failed", json.encode(second)?
        guard let second_error = second.get("error")?.require(Str) else { fail "exhausted start has no error" }
        assert second_error.starts_with("all subagent routes are exhausted:"), second_error
        let blocked = child.status(fx, second_id, parent_id, f"{work}")?
        assert blocked.state == child.STATE_FAILED and blocked.error == second_error
        assert blocked.route == null and blocked.route_status == child.ROUTE_EXHAUSTED
        assert blocked.routes_tried.is_empty()
        guard let blocked_detail = blocked.fallback_detail else { fail "skipped cooldown detail was not recorded" }
        assert "a/model-a@high" in blocked_detail and "b/model-b@low" in blocked_detail and "exhausted until" in blocked_detail
        let _ = stop.write_atomic("1")
        {job: "drive", bodies: [id, second_id]}
      }
    } |> collect()
    let bodies_a = side_of(results, "a")
    let bodies_b = side_of(results, "b")
    assert bodies_a.len() == 1 and bodies_b.len() == 1, f"a={bodies_a.len()} b={bodies_b.len()}"
  }
}

proc sync_parent_ask(fx: Path, workspace: Str, port: Int, session: Str, routes: List[identity.SubagentRoute]) -> Result[identity.Ask, Error] {
  let policy: Map[Any] = {"*": "deny", read: "allow", edit: "allow", shell: "allow", subagent: "allow"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  fx.mkdir()
  if !((fx / f"sessions/v2/{session}/log.jsonl").exists() ?? false) {
    let _ = store.begin(fx, workspace, session, "omlx", "local-model", false)?
  }
  Ok(identity.Ask(
    home: fx, provider: "omlx", route: identity.route_of_name("local")?, url: f"http://127.0.0.1:{port}/v1",
    model: "local-model", effort: identity.effort_of("low")?, prompt: "parent task", mode: .Json, resume: session, save: true,
    steps: 20, timeout: 60s, timeout_ms: 60000, rules:, policy:, permission_mode: pmode.Ask, workspace:,
    mcp_limit: 0, system: "", tools: ["read_file", "subagent"], auth_path: null,
    subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 6, timeout_ms: 30000, routes:),
  ))
}

test subagent_spawn_falls_back_on_the_first_request_and_keeps_the_session_identity {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let stop = home / "stop"
    let parent_id = "11111111111111111111111111111111"
    let parent_listener = net.listen("127.0.0.1", 0)?
    let listener_a = net.listen("127.0.0.1", 0)?
    let listener_b = net.listen("127.0.0.1", 0)?
    let a = route_of("a", "configured", f"http://127.0.0.1:{listener_a.port}/v1", "model-a", "high")
    let b = route_of("b", "local", f"http://127.0.0.1:{listener_b.port}/v1", "child-model", "high")
    let spawn_call = json.encode({action: "spawn", prompt: "child task"})?
    let parent_wires = [
      sse_wire(tool_sse([ToolCall(id: "call-sub", name: "subagent", arguments: spawn_call)], "local-model")?),
      sse_wire(text_sse("parent done", "local-model")?),
    ]
    let wires_a = [json_wire(429, "Too Many Requests", "{\"error\":{\"type\":\"GoUsageLimitError\",\"message\":\"monthly limit, resets in 1h\"}}")]
    let wires_b = [sse_wire(text_sse("child reply", "child-model")?)]
    let results: List[Side] = ["drive", "parent", "a", "b"] |> par-map(jobs: 4) { |job|
      if job == "parent" { {job: "parent", bodies: serve(parent_listener, stop, parent_wires)?} } else if job == "a" {
        {job: "a", bodies: serve(listener_a, stop, wires_a)?}
      } else if job == "b" {
        {job: "b", bodies: serve(listener_b, stop, wires_b)?}
      } else {
        let ask = sync_parent_ask(fx, f"{work}", parent_listener.port, parent_id, [a, b])?
        let settled = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
        let _ = stop.write_atomic("1")
        assert settled.text == "parent done", settled.text
        {job: "drive", bodies: [settled.text]}
      }
    } |> collect()
    let parent_bodies = side_of(results, "parent")
    assert parent_bodies.len() == 2, f"parent requests {parent_bodies.len()}"
    let reply = tool_result(parent_bodies[1])?
    assert reply.get("status")? == "completed" and reply.get("text")? == "child reply", json.encode(reply)?
    let id = reply.get("session")?.require(Str)?
    guard let record = child.load(fx, id)? else { fail "missing child record" }
    assert record.state == child.STATE_COMPLETED and record.result != null
    guard let route = record.route else { fail "selected route was not recorded" }
    assert route.provider == "b" and route.model == "child-model" and route.effort == "high"
    assert record.route_status == child.ROUTE_FALLBACK
    assert record.routes_tried == ["a/model-a@high", "b/child-model@high"]
    guard let detail = record.fallback_detail else { fail "fallback detail was not recorded" }
    assert "a/model-a@high" in detail and "provider request rejected (429)" in detail
    let bodies_a = side_of(results, "a")
    let bodies_b = side_of(results, "b")
    assert bodies_a.len() == 1 and bodies_b.len() == 1
    assert model_of(bodies_a[0])? == "model-a" and model_of(bodies_b[0])? == "child-model"
    let inspected = store.inspect(fx, id)?
    assert inspected.provider == "a" and inspected.model == "model-a"
    let routes = exhaustion_routes(work)
    assert "a/model-a" in routes and routes["a/model-a"].require(Map[Any])?.get("reason")? == "usage_limit"
  }
}
