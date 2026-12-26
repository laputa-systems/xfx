use bytes
use json
use net

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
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

proc sse(events: List[Any]) -> Str {
  let parts = collect {
    for event in events {
      yield f"data: {json.encode(event)?}\n\n"
    }
  }
  parts.join("") + "data: [DONE]\n\n"
}

proc text_sse(model: Str, text: Str) -> Str {
  sse([
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: 9, completion_tokens: 2, total_tokens: 11}},
  ])
}

proc policy_document() -> Map[Any] {
  {
    schema_version: 1,
    xfxWorker: {
      runtimeVersion: "0.0.21",
      tiers: {
        scout: {provider: "opencode-go", model: "deepseek-v4.1-flash", effort: "low"},
        mechanic: {provider: "opencode-go", model: "deepseek-v4.1-flash", effort: "high"},
        worker: {provider: "opencode-go", model: "deepseek-v4.1-flash", effort: "high", tools: ["read_file", "shell"]},
        expert: {provider: "subscription", model: "gpt-5", effort: "high"},
      },
    },
  }
}

type RunResult = {exit: Int, stdout: Str, stderr: Str}

proc run_cli(xsh: Path, root: Path, modules: Str, home: Path, work: Path, rest: List[Str]) -> Result[RunResult, Error] {
  let argv = collect {
    yield f"{xsh}"
    yield f"{root}/src/main.xsh"
    yield @rest
  }
  let quoted = [item.replace("'", with: "'\"'\"'") for item in argv]
  let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' " + [f"'{item}'" for item in quoted].join(" ")
  let result = run.capture --text --timeout=90s sh -c $command
  let finished = result?
  Ok({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})
}

test settings_generate_emits_tier_profiles_and_rejects_bad_input {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let policy = home / "policy.json"
    policy.write(json.encode(policy_document())?)
    let endpoint = "http://127.0.0.1:4123/v1"
    let worker = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{policy}", "--endpoint", endpoint, "--json"])?
    assert worker.exit == 0, worker.stderr
    let view: Map[Any] = json.decode(worker.stdout.trim())?.require()?
    assert view.get("schema")? == "xfx.settings.generate/v1"
    assert view.get("provider")? == "opencode-go"
    assert view.get("models")?.require(Map[Any])?.get("opencode-go")? == "deepseek-v4.1-flash"
    let connection = view.get("providers")?.require(Map[Any])?.get("opencode-go")?.require(Map[Any])?
    assert connection.get("protocol")? == "openai-chat-completions"
    assert connection.get("base_url")? == endpoint
    assert connection.get("auth")?.require(Map[Any])?.get("type")? == "none"
    assert view.get("effort")? == "high"
    assert json.encode(view.get("tools")?)? == json.encode(["read_file", "shell"])?
    let permission = view.get("permission")?.require(Map[Any])?
    assert permission.get("edit")? == "allow" and permission.get("shell")? == "ask" and permission.get("*")? == "deny"
    assert permission.get("toolbox")? == "deny" and permission.get("subagent")? == "deny"
    assert view.get("interactive")? == false

    let scout = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "scout", "--policy", f"{policy}", "--endpoint", endpoint, "--json"])?
    assert scout.exit == 0, scout.stderr
    let scout_view: Map[Any] = json.decode(scout.stdout.trim())?.require()?
    assert scout_view.get("effort")? == "low"
    assert json.encode(scout_view.get("tools")?)? == json.encode(["read_file"])?
    let scout_permission = scout_view.get("permission")?.require(Map[Any])?
    assert scout_permission.get("edit")? == "deny" and scout_permission.get("shell")? == "deny"

    let interactive = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "scout", "--policy", f"{policy}", "--endpoint", endpoint, "--json", "--interactive"])?
    assert interactive.exit == 0, interactive.stderr
    let interactive_view: Map[Any] = json.decode(interactive.stdout.trim())?.require()?
    assert json.encode(interactive_view.get("tools")?)? == json.encode(["read_file", "toolbox"])?
    let interactive_permission = interactive_view.get("permission")?.require(Map[Any])?
    assert interactive_permission.get("toolbox")? == "allow" and interactive_permission.get("edit")? == "ask"
    assert interactive_view.get("interactive")? == true

    let expert = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "expert", "--policy", f"{policy}", "--json"])?
    assert expert.exit == 0, expert.stderr
    let expert_view: Map[Any] = json.decode(expert.stdout.trim())?.require()?
    let subscription = expert_view.get("providers")?.require(Map[Any])?.get("subscription")?.require(Map[Any])?
    assert subscription.get("protocol")? == "openai-responses"
    assert subscription.get("auth")?.require(Map[Any])?.get("type")? == "broker"

    let bad_tier = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "boss", "--policy", f"{policy}", "--endpoint", endpoint])?
    assert bad_tier.exit == 2 and "unknown tier" in bad_tier.stderr
    let no_tier = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--policy", f"{policy}", "--endpoint", endpoint])?
    assert no_tier.exit == 2 and "missing --tier" in no_tier.stderr
    let no_policy = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker"])?
    assert no_policy.exit == 2 and "missing --policy" in no_policy.stderr
    let no_endpoint = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{policy}"])?
    assert no_endpoint.exit == 2 and "missing --endpoint" in no_endpoint.stderr
    let non_loopback = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{policy}", "--endpoint", "https://api.openai.com/v1"])?
    assert non_loopback.exit == 2 and "non-loopback endpoint" in non_loopback.stderr
    let unknown_option = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{policy}", "--endpoint", endpoint, "--verbose"])?
    assert unknown_option.exit == 2 and "unknown settings option" in unknown_option.stderr

    let broken = home / "broken.json"
    broken.write(json.encode({xfxWorker: {tiers: {worker: {provider: "mystery", model: "m", effort: "low"}}}})?)
    let bad_provider = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{broken}", "--endpoint", endpoint])?
    assert bad_provider.exit == 2 and "unsupported provider route" in bad_provider.stderr
    broken.write(json.encode({xfxWorker: {tiers: {worker: {provider: "opencode-go", model: "m", effort: "turbo"}}}})?)
    let bad_effort = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{broken}", "--endpoint", endpoint])?
    assert bad_effort.exit == 2 and "unknown effort" in bad_effort.stderr
    broken.write(json.encode({xfxWorker: {tiers: {scout: {provider: "opencode-go", model: "m", effort: "low"}}}})?)
    let missing_tier = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{broken}", "--endpoint", endpoint])?
    assert missing_tier.exit == 2 and "policy has no tier worker" in missing_tier.stderr
    broken.write("not json")
    let malformed = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{broken}", "--endpoint", endpoint])?
    assert malformed.exit == 2
    broken.write(json.encode({other: true})?)
    let no_worker = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{broken}", "--endpoint", endpoint])?
    assert no_worker.exit == 2 and "no xfxWorker object" in no_worker.stderr
  }
}

test settings_help_prints_usage_through_the_router {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let plain = run_cli(xsh, root, modules, home, work, ["settings", "--help"])?
    assert plain.exit == 0 and "Usage: xfx settings generate" in plain.stdout, plain.stderr
    let profiled = run_cli(xsh, root, modules, home, work, ["--profile", "scout", "settings", "--help"])?
    assert profiled.exit == 0 and "Usage: xfx settings generate" in profiled.stdout, profiled.stderr
    let missing = run_cli(xsh, root, modules, home, work, ["settings"])?
    assert missing.exit == 0 and "Usage: xfx settings generate" in missing.stdout, missing.stderr
  }
}

test settings_effort_is_used_without_an_effort_flag {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    cd (home) {
      let work = home / "work"
      work.mkdir()
      let fx_home = home / ".fx"
      fx_home.mkdir()
      let policy = home / "policy.json"
      policy.write(json.encode(policy_document())?)
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let generated = run_cli(xsh, root, modules, home, work, ["settings", "generate", "--tier", "worker", "--policy", f"{policy}", "--endpoint", f"http://127.0.0.1:{port}/v1", "--json"])?
      assert generated.exit == 0, generated.stderr
      var settings: Map[Any] = json.decode(generated.stdout.trim())?.require()?
      settings = settings.remove("schema")
      settings = settings.remove("interactive")
      (fx_home / "settings.json").write(json.encode(settings)?)
      let payload = text_sse("deepseek-v4.1-flash", "local reply")
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for _ in [0, 1] {
              let conn = listener.accept(timeout: 60s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies: bodies})?
        } else {
          let prefix = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --no-save --json"
          let first = run.capture --text --timeout=120s sh -c f"{prefix} -- 'say hello'"
          let one = first?
          assert one.status.ok, one.stderr
          let override = run.capture --text --timeout=120s sh -c f"{prefix} --effort low -- 'say hello'"
          let two = override?
          assert two.status.ok, two.stderr
          json.encode({first: one.stdout, second: two.stdout, exit: two.status.exit_code() ?? 1})?
        }
      }
      let _ = listener.close()
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 2
      let first: Map[Any] = json.decode(bodies[0].require(Str) ?? "")?.require()?
      assert first.get("reasoning_effort")? == "high"
      let second: Map[Any] = json.decode(bodies[1].require(Str) ?? "")?.require()?
      assert second.get("reasoning_effort")? == "low"
    }
  }
}
