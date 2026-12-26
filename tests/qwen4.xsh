use bytes
use json
use net

proc sse(events: List[Any]) -> Str {
  let parts = collect {
    for event in events {
      yield f"data: {json.encode(event)?}\n\n"
    }
  }
  parts.join("") + "data: [DONE]\n\n"
}

proc read_body(conn: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc tool_call_sse(id: Str, call_id: Str, name: Str, arguments: Str) -> Str {
  let call: Map[Any] = {index: 0, id: call_id, type: "function", function: {name: name, arguments: arguments}}
  sse([
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [{index: 0, delta: {tool_calls: [call]}, finish_reason: null}]},
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]},
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [], usage: {prompt_tokens: 11, completion_tokens: 4, total_tokens: 15}},
  ])
}

proc text_sse(id: Str, text: Str) -> Str {
  sse([
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: id, model: "Muse-Glimmer-1.5-30B-oQ4e", choices: [], usage: {prompt_tokens: 13, completion_tokens: 2, total_tokens: 15}},
  ])
}

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

proc qwen4_settings(port: Int) -> Map[Any] {
  let metadata: Map[Any] = {
    context_window: 131072,
    max_output_tokens: 16384,
    supports_tool_use: true,
    supports_vision: false,
    output_limit_field: "max_tokens",
    request: {temperature: 1.0, top_p: 0.95, chat_template_kwargs: {enable_thinking: true, preserve_thinking: true, reasoning_effort: "low"}},
    reasoning_efforts: {low: {chat_template_kwargs: {enable_thinking: true, reasoning_effort: "low"}}, high: {chat_template_kwargs: {enable_thinking: true, reasoning_effort: "high"}}},
  }
  let omlx: Map[Any] = {
    protocol: "openai-chat-completions",
    base_url: f"http://127.0.0.1:{port}/v1",
    auth: {type: "none"},
    timeouts: {connect_ms: 5000, first_response_ms: 900000, stall_ms: 900000},
    model_metadata: {"Muse-Glimmer-1.5-30B-oQ4e": metadata},
  }
  let settings: Map[Any] = {
    provider: "omlx",
    models: {omlx: "Muse-Glimmer-1.5-30B-oQ4e", neutrino: "neutrino-2"},
    effort: "low",
    permission_mode: "full-access",
    yolo_acknowledged: true,
    auto_upgrade: false,
    session_titles: false,
    cache_warming: false,
    auto_compact_percent: 80,
    max_agent_steps: 0,
    context: true,
    providers: {omlx: omlx},
    tools: ["read_file"],
    permission: {read: "allow", "*": "deny"},
  }
  settings
}

proc qwen4_agents(fx_home: Path) {
  let scout = fx_home / "agents/scout"
  scout.mkdir()
  (scout / "profile.json").write(json.encode({description: "Read-only investigation of the current repository", effort: "low", permission_mode: "full-access", tools: ["read_file", "glob_files", "grep_files"], prompt: "append"})?)
  (scout / "prompt.md").write("Report file:line evidence only; do not edit or run commands.\n")
  let worker = fx_home / "agents/worker"
  worker.mkdir()
  (worker / "profile.json").write(json.encode({description: "High-effort implementation and debugging across multiple files", effort: "high", permission_mode: "full-access", tools: ["read_file", "glob_files", "grep_files", "shell", "edit_file", "write_file"], prompt: "append"})?)
  (fx_home / "AGENTS.md").write("Use the scout agent for read-only investigation and worker for multi-file fixes.\n")
}

test qwen4_loopback_profile_runs_a_read_only_turn {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let home = dir / "home"
      home.mkdir()
      let fx_home = home / "fx"
      fx_home.mkdir()
      let work = dir / "project"
      work.mkdir()
      (work / "note.txt").write("glitter\n")
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      (fx_home / "settings.json").write(json.encode(qwen4_settings(port))?)
      qwen4_agents(fx_home)
      assert json.decode((fx_home / "agents/scout/profile.json").read_text()?)?.require(Map[Any])?.get("effort")? == "low"
      let call_args = json.encode({path: "note.txt"})?
      let payloads = [tool_call_sse("r1", "call-read", "read_file", call_args), text_sse("r2", "note says glitter")]
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in payloads {
              let conn = listener.accept(timeout: 40s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies: bodies})?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' FX_PROVIDER=omlx TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --no-save --json -- 'read note.txt'"
          let result = run.capture --text --timeout=120s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      let receipt = json.decode(jobs[1])?.require(Map[Any])?
      assert receipt.get("output")? == "note says glitter"
      assert receipt.get("model")? == "Muse-Glimmer-1.5-30B-oQ4e"
      let calls = receipt.get("tool_calls")?.require(List[Any])?
      assert calls.len() == 1
      let call = calls[0].require(Map[Any])?
      assert call.get("name")? == "read_file" and call.get("status")? == "success"
      let call_text = call.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? ""
      assert "glitter" in call_text
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 2
      let first: Map[Any] = json.decode(bodies[0].require(Str) ?? "")?.require()?
      assert first.get("model")? == "Muse-Glimmer-1.5-30B-oQ4e"
      assert first.get("reasoning_effort")? == "low"
      assert first.get("stream")? == true
      let offered = [tool.require(Map[Any])?.get("function")?.require(Map[Any])?.get("name")?.require(Str) ?? "" for tool in first.get("tools")?.require(List[Any])?]
      assert offered == ["read_file"], json.encode(offered)?
      let second: Map[Any] = json.decode(bodies[1].require(Str) ?? "")?.require()?
      let messages = second.get("messages")?.require(List[Any])?
      let last = messages[-1].require(Map[Any])?
      assert last.get("role")? == "tool" and "glitter" in (last.get("content")?.require(Str) ?? "")
    }
  }
}

test qwen4_stock_settings_denies_tools_without_an_xfx_permission_map {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let home = dir / "home"
      home.mkdir()
      let fx_home = home / "fx"
      fx_home.mkdir()
      let work = dir / "project"
      work.mkdir()
      (work / "note.txt").write("hidden\n")
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      var settings = qwen4_settings(port)
      settings = settings.remove("tools")
      settings = settings.remove("permission")
      (fx_home / "settings.json").write(json.encode(settings)?)
      let call_args = json.encode({path: "note.txt"})?
      let payloads = [tool_call_sse("r1", "call-read", "read_file", call_args), text_sse("r2", "denied handled")]
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in payloads {
              let conn = listener.accept(timeout: 40s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies: bodies})?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' FX_PROVIDER=omlx TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --no-save --json -- 'read note.txt'"
          let result = run.capture --text --timeout=120s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      let receipt = json.decode(jobs[1])?.require(Map[Any])?
      let calls = receipt.get("tool_calls")?.require(List[Any])?
      assert calls.len() == 1
      let call = calls[0].require(Map[Any])?
      assert call.get("status")? == "error"
      assert "tool_permission_denied" in (call.get("result")?.require(Map[Any])?.get("text")?.require(Str) ?? "")
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      let first: Map[Any] = json.decode(bodies[0].require(Str) ?? "")?.require()?
      let offered = [tool.require(Map[Any])?.get("function")?.require(Map[Any])?.get("name")?.require(Str) ?? "" for tool in first.get("tools")?.require(List[Any])?]
      assert offered == ["read_file"], json.encode(offered)?
    }
  }
}
