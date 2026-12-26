use bytes
use config.identity
use json
use net

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

proc read_head(conn: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  let limit = if sizes.is_empty() { 0 } else { sizes[0] }
  while body.len() < limit {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  let pairs = [h.name + ": " + h.value for h in head.headers]
  Ok(f"{head.method} {head.target}\n{json.encode(pairs)?}\n{body.utf8() ?? ""}")
}

proc sse_text(model: Str, text: Str) -> Str {
  let rows: List[Any] = [
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: 9, completion_tokens: 2, total_tokens: 11}},
  ]
  [f"data: {json.encode(row)?}\n\n" for row in rows].join("") + "data: [DONE]\n\n"
}

type RunResult = {exit: Int, stdout: Str, stderr: Str}

proc run_xfx(xsh: Path, root: Path, modules: Str, home: Path, work: Path, rest: List[Str]) -> Result[RunResult, Error] {
  let argv = collect {
    yield f"{xsh}"
    yield f"{root}/src/main.xsh"
    yield @rest
  }
  let quoted = [item.replace("'", with: "'\"'\"'") for item in argv]
  let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' " + [f"'{item}'" for item in quoted].join(" ")
  let result = run.capture --text --timeout=60s sh -c $command
  let finished = result?
  Ok({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})
}

proc write_route(home: Path, provider: Str, protocol: Str, endpoint: Str, auth: Map[Any], model: Str) {
  let settings: Map[Any] = {
    provider: provider,
    providers: {[provider]: {protocol: protocol, base_url: endpoint, auth: auth}},
    models: {[provider]: model},
    tools: ["read_file"],
    permission: {"*": "deny", read: "allow"},
  }
  (home / ".fx/settings.json").write(json.encode(settings)?)
}

proc private_key(home: Path, name: Str, value: Str) -> Path {
  let path = home / name
  path.write(value + "\n", mode: 0o600)
  path
}

test openrouter_route_sends_dedicated_key_and_zdr_gates {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    cd (home) {
      (home / ".fx").mkdir()
      let work = home / "work"
      work.mkdir()
      let key = "or-test-key-0123456789abcdef"
      let key_file = private_key(home, "openrouter.key", key)
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      write_route(home, "openrouter", "openai-chat-completions", f"http://127.0.0.1:{port}/v1", {type: "file", path: f"{key_file}"}, "deepseek/deepseek-v4.1-flash-1214")
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let conn = listener.accept(timeout: 60s)?
          let head = read_head(conn)?
          let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
          let _ = conn.send(bytes.from_text(sse_text("deepseek/deepseek-v4.1-flash-1214", "local reply")))
          let _ = conn.close()
          head
        } else {
          let started = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--json", "--effort", "high", "--", "say hello"])?
          json.encode(started)?
        }
      }
      let _ = listener.close()
      let captured = jobs[0]
      let result: RunResult = json.decode(jobs[1])?.require()?
      assert result.exit == 0, result.stderr
      assert "local reply" in result.stdout
      let lines = captured.split("\n")
      assert lines[0] == "POST /v1/chat/completions", lines[0]
      let headers: List[Any] = json.decode(lines[1])?.require()?
      assert "Authorization: Bearer " + key in [h.require(Str) ?? "" for h in headers], lines[1]
      let body: Map[Any] = json.decode(lines[2])?.require()?
      assert body.get("model")? == "deepseek/deepseek-v4.1-flash-1214"
      let provider = body.get("provider")?.require(Map[Any])?
      assert provider.get("zdr")? == true and provider.get("data_collection")? == "deny"
      assert provider.get("allow_fallbacks")? == false and provider.get("require_parameters")? == true
      let max_price = provider.get("max_price")?.require(Map[Any])?
      assert max_price.get("prompt")? == "0.15" and max_price.get("completion")? == "0.60"
    }
  }
}

test key_file_routes_fail_closed {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    cd (home) {
      (home / ".fx").mkdir()
      let work = home / "work"
      work.mkdir()
      let good = private_key(home, "good.key", "secret-token-0123456789")
      let shared = home / "shared.key"
      shared.write("secret-token-0123456789\n", mode: 0o644)
      let empty = private_key(home, "empty.key", "")
      let bad_shape = private_key(home, "bad.key", "two words")
      let model = "deepseek/deepseek-v4.1-flash-1214"

      write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "file", path: f"{home}/missing.key"}, model)
      let missing = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert missing.exit == 2 and "unreadable" in missing.stderr, missing.stderr

      write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "file", path: f"{shared}"}, model)
      let writable = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert writable.exit == 2 and "group or others" in writable.stderr, writable.stderr

      write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "file", path: f"{empty}"}, model)
      let blank = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert blank.exit == 2 and "empty" in blank.stderr, blank.stderr

      write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "file", path: f"{bad_shape}"}, model)
      let shaped = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert shaped.exit == 2 and "unexpected shape" in shaped.stderr, shaped.stderr

      write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "file", path: "relative.key"}, model)
      let relative = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert relative.exit == 2, relative.stderr

      write_route(home, "gateway", "vercel-ai-gateway", "https://ai-gateway.vercel.sh/v1", {type: "file", path: f"{good}"}, "other/model")
      let unapproved = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--provider", "gateway", "--", "hi"])?
      assert unapproved.exit == 2 and "unapproved --model or --effort" in unapproved.stderr, unapproved.stderr

      write_route(home, "openrouter", "openai-chat-completions", "https://openrouter.ai/api/v1", {type: "file", path: f"{good}"}, model)
      let wrong_effort = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--effort", "medium", "--", "hi"])?
      assert wrong_effort.exit == 2 and "unapproved --model or --effort" in wrong_effort.stderr, wrong_effort.stderr

      write_route(home, "gateway", "vercel-ai-gateway", "https://example.invalid/v1", {type: "file", path: f"{good}"}, model)
      let untrusted_host = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--provider", "gateway", "--", "hi"])?
      assert untrusted_host.exit == 2 and "loopback proxy required" in untrusted_host.stderr, untrusted_host.stderr

      write_route(home, "gateway", "openai-chat-completions", "https://ai-gateway.vercel.sh/v1", {type: "file", path: f"{good}"}, model)
      let wrong_protocol = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--provider", "gateway", "--", "hi"])?
      assert wrong_protocol.exit == 2 and "loopback proxy required" in wrong_protocol.stderr, wrong_protocol.stderr

      write_route(home, "opencode-go", "openai-chat-completions", "https://opencode.ai/inference/go/openai/v1", {type: "file", path: f"{good}"}, model)
      let other_route = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--", "hi"])?
      assert other_route.exit == 2 and "loopback proxy required" in other_route.stderr, other_route.stderr

      write_route(home, "gateway", "vercel-ai-gateway", "https://ai-gateway.vercel.sh/v1", {type: "none"}, model)
      let none_remote = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--provider", "gateway", "--", "hi"])?
      assert none_remote.exit == 2 and "loopback proxy required" in none_remote.stderr, none_remote.stderr
    }
  }
}

test gateway_route_sends_dedicated_key_to_the_pinned_protocol_path {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    cd (home) {
      (home / ".fx").mkdir()
      let work = home / "work"
      work.mkdir()
      let key = "tp-test-key-0123456789abcdef"
      let key_file = private_key(home, "token-pass.key", key)
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      write_route(home, "gateway", "vercel-ai-gateway", f"http://127.0.0.1:{port}/v1", {type: "file", path: f"{key_file}"}, "deepseek/deepseek-v4.1-flash-1214")
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let conn = listener.accept(timeout: 60s)?
          let head = read_head(conn)?
          let _ = conn.send(bytes.from_text("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\nno"))
          let _ = conn.close()
          head
        } else {
          let started = run_xfx(xsh, root, modules, home, work, ["ask", "--no-save", "--json", "--provider", "gateway", "--", "say hello"])?
          json.encode(started)?
        }
      }
      let _ = listener.close()
      let captured = jobs[0]
      let lines = captured.split("\n")
      assert lines[0] == "POST /v4/ai/language-model", lines[0]
      let headers: List[Any] = json.decode(lines[1])?.require()?
      assert "Authorization: Bearer " + key in [h.require(Str) ?? "" for h in headers], lines[1]
      assert "Ai-Gateway-Protocol-Version: 0.0.1" in [h.require(Str) ?? "" for h in headers], lines[1]
      let result: RunResult = json.decode(jobs[1])?.require()?
      assert result.exit == 1
    }
  }
}

test status_reports_trusted_key_file_route {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    cd (home) {
      (home / ".fx").mkdir()
      let work = home / "work"
      work.mkdir()
      let key_file = private_key(home, "router.key", "secret-token-0123456789")
      write_route(home, "gateway", "vercel-ai-gateway", "https://ai-gateway.vercel.sh/v1", {type: "file", path: f"{key_file}"}, "deepseek/deepseek-v4.1-flash-1214")
      let status = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
      assert status.exit == 0, status.stderr
      let view: Map[Any] = json.decode(status.stdout)?.require()?
      assert view.get("provider")? == "gateway" and view.get("route")? == "gateway"
      assert view.get("auth")? == "file" and view.get("connection_ok")? == true and view.get("valid")? == true
      (home / "router.key").chmod(0o644)
      let shared = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
      let shared_view: Map[Any] = json.decode(shared.stdout)?.require()?
      assert shared_view.get("connection_ok")? == false and shared_view.get("valid")? == false
    }
  }
}

test expert_routes_admit_max_effort {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let key_file = private_key(home, "router.key", "secret-token-0123456789")
    let cases: List[Any] = [
      {provider: "openrouter", protocol: "openai-chat-completions", endpoint: "https://openrouter.ai/api/v1", model: "deepseek/deepseek-v4.1-flash-1214", auth: {type: "file", path: f"{key_file}"}},
      {provider: "gateway", protocol: "vercel-ai-gateway", endpoint: "https://ai-gateway.vercel.sh/v1", model: "deepseek/deepseek-v4.1-flash-1214", auth: {type: "file", path: f"{key_file}"}},
      {provider: "opencode-go", protocol: "openai-chat-completions", endpoint: "http://127.0.0.1:9/v1", model: "deepseek-v4.1-flash", auth: {type: "none"}},
    ]
    for item in cases {
      let spec = item.require(Map[Any])?
      let provider = spec.get("provider")?.require(Str) ?? ""
      write_route(home, provider, spec.get("protocol")?.require(Str) ?? "", spec.get("endpoint")?.require(Str) ?? "", spec.get("auth")?.require(Map[Any])?, spec.get("model")?.require(Str) ?? "")
      let cmd = env ({FX_HOME: f"{fx_home}"}) {
        identity.parse(["ask", "--no-save", "--provider", provider, "--effort", "max", "--", "hi"])
      } ?? { |_| fail f"{provider}: max effort was refused" }
      assert identity.effort_name(cmd.effort) == "max"
      assert cmd.model == (spec.get("model")?.require(Str) ?? "")
    }
  }
}

test gateway_without_a_credential_file_keeps_the_frozen_fixture_admission {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    write_route(home, "gateway", "vercel-ai-gateway", "http://127.0.0.1:9/v1", {type: "none"}, "fixture-model")
    let cmd = env ({FX_HOME: f"{fx_home}"}) {
      identity.parse(["ask", "--no-save", "--provider", "gateway", "--", "hi"])
    } ?? { |_| fail "gateway with auth none and a loopback fixture model was refused" }
    assert cmd.model == "fixture-model"
    write_route(home, "openrouter", "openai-chat-completions", "http://127.0.0.1:9/v1", {type: "none"}, "fixture-model")
    let refused = env ({FX_HOME: f"{fx_home}"}) {
      identity.parse(["ask", "--no-save", "--provider", "openrouter", "--", "hi"])
    }?
    match refused {
      Ok(_) => fail "openrouter admitted a model other than the pinned one"
      Err(_) => ()
    }
  }
}
