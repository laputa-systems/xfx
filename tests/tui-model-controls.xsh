##! Model controls: the provider catalog, reasoning effort, Fast and Ultrafast mode.
##
##! Unit tests cover the catalog merge and capability rules (`src/tui/catalog.xsh`), the
##! settings parsing (`src/config/identity.xsh`, `src/tui/settings_file.xsh`) and the
##! request fields (`src/provider/client.xsh`); the PTY test drives the real TUI over a
##! loopback openai-chat-completions server that serves `/models` and records requests.

use bytes
use config.identity
use fs
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use provider.client
use time
use tui.catalog as catalog
use tui.input as input
use tui.settings_file as settings_file

type Message = {role: Str, content: Str}
type Request = {model: Str, messages: List[Any], reasoning_effort: Str}

proc reply_sse(model: Str, text: Str, prompt_tokens: Int, output_tokens: Int) -> Str {
  let first = "data: {\"id\":\"chat-local\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"" + text + "\"},\"finish_reason\":null}]}"
  let stop = "data: {\"id\":\"chat-local\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}"
  let usage = f"""data: {{"id":"chat-local","model":"{model}","choices":[],"usage":{{"prompt_tokens":{prompt_tokens},"completion_tokens":{output_tokens},"total_tokens":{prompt_tokens + output_tokens}}}}}"""
  first + "\n\n" + stop + "\n\n" + usage + "\n\ndata: [DONE]\n\n"
}

proc title_sse(model: Str) -> Str {
  "data: {\"id\":\"chat-title\",\"model\":\"" + model + "\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" +
    "data: {\"id\":\"chat-title\",\"model\":\"" + model + "\",\"choices\":[],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":0,\"total_tokens\":2}}\n\n" +
    "data: [DONE]\n\n"
}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  assert body.len() == sizes[0]
  Ok(body.utf8() ?? "")
}

proc answer_sse(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc strip_ansi(text: Str) -> Str {
  var out = ""
  var index = 0
  let total = text.count_chars()
  loop {
    break when index >= total
    let ch = text[index..index + 1]
    if ch == "\u{1b}" {
      let next = if index + 1 < total { text[index + 1..index + 2] } else { "" }
      if next == "[" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          index += 1
          let code = c.ord() ?? 0
          break when code >= 64 and code <= 126
        }
        continue
      }
      if next == "]" {
        index += 2
        loop {
          break when index >= total
          let c = text[index..index + 1]
          if c == "\u{7}" {
            index += 1
            break
          }
          if c == "\u{1b}" and index + 1 < total and text[index + 1..index + 2] == "\\" {
            index += 2
            break
          }
          index += 1
        }
        continue
      }
      index += 2
      continue
    }
    out += ch
    index += 1
  }
  out
}

proc last_frame(text: Str) -> Str {
  let parts = text.split(separator: "\u{1b}[?25l\u{1b}[2J")
  strip_ansi(parts[-1])
}

proc wait_frame(fd: Int, collected: Str, needle: Str, attempts: Int) -> Result[Str, Error] {
  var text = collected
  var left = attempts
  var tail = b""
  loop {
    return Ok(text) when needle in last_frame(text)
    assert left > 0, f"timed out waiting for {needle} in the last frame; last frame: {last_frame(text)}"
    left -= 1
    let ready = unix.poll_fd(fd, ["readable"], timeout_ms: 100)?
    continue when ready.is_empty()
    if let Ok(part) = unix.read_fd(fd, 65536) {
      let split = input.utf8_split(bytes.concat([tail, part]))
      text += split.text
      tail = split.rest
    }
  }
}

proc send(master: Int, text: Str) {
  let _ = unix.write_fd(master, bytes.from_text(text))?
}

proc pause(millis: Int) {
  time.sleep(time.millis(millis))
}

proc settings_of(fx_home: Path) -> Str {
  (fx_home / "settings.json").read_text() ?? { |_| "" }
}

# The loopback provider: `/models` lists the served ids (one the profile does not
# declare), chat requests are answered by prompt and every request body is recorded.
proc serve_models(listener: TcpListener, home: Path, ids: List[Str]) {
  var served = 0
  var running = true
  while running {
    let accepted = listener.accept(timeout: 25s)
    if let Ok(peer) = accepted {
      var raw = b""
      while net.parse_request_head(raw)? == null {
        let part = peer.recv(8192)?
        assert !part.is_empty()
        raw = bytes.concat([raw, part])
      }
      guard let head = net.parse_request_head(raw)? else { fail "missing request head" }
      if head.target.ends_with("/models") {
        let rows = [json.encode({id: id, type: "language"})? for id in ids].join(",")
        let reply = "{\"data\":[" + rows + "]}"
        let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n")
        let _ = peer.send(bytes.from_text(reply))
        let _ = peer.close()
        continue
      }
      let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
      assert sizes.len() == 1 and sizes[0] > 0 and sizes[0] <= 1048576
      var body = raw[head.consumed..]
      while body.len() < sizes[0] {
        let part = peer.recv(8192)?
        assert !part.is_empty()
        body = bytes.concat([body, part])
      }
      assert body.len() == sizes[0]
      let text = body.utf8() ?? ""
      if "Generate a short title" in text {
        answer_sse(peer, title_sse("local-model"))
        continue
      }
      let request = json.decode(text)?.require(Request)?
      let previous = (home / "requests.jsonl").read_text() ?? { |_| "" }
      (home / "requests.jsonl").write_atomic(previous + text + "\n")
      answer_sse(peer, reply_sse(request.model, "reply " + request.reasoning_effort, 5, 2))
      served += 1
      if served >= 1 { running = false }
    } else {
      running = false
    }
  }
  assert served == 1, f"expected 1 model turn, served {served}"
  Ok(())
}

test catalog_effective_effort_fits_a_wish_onto_the_models_levels {
  let levels = ["low", "medium", "high"]
  assert catalog.effective_effort(levels, "high") == "high"
  assert catalog.effective_effort(levels, "xhigh") == "high"
  assert catalog.effective_effort(levels, "max") == "high"
  assert catalog.effective_effort(levels, "minimal") == "low"
  assert catalog.effective_effort(levels, "medium") == "medium"
  assert catalog.effective_effort(levels, "") == ""
  assert catalog.effective_effort(levels, "auto") == ""
  assert catalog.effective_effort([], "high") == ""
  # A name off the ladder is not placed: the model runs at its default.
  assert catalog.effective_effort(["fast", "deep"], "high") == ""
  assert catalog.effective_effort(["fast", "deep"], "deep") == "deep"
  assert catalog.effective_effort(["low", "medium", "high"], "future-tier") == ""
}

test catalog_effort_rows_labels_and_choices_match_fx {
  let levels = ["low", "high"]
  assert catalog.effort_rows(levels) == ["default", "low", "high"]
  assert catalog.effort_row(levels, "") == 0
  assert catalog.effort_row(levels, "low") == 1
  assert catalog.effort_row(levels, "xhigh") == 2
  assert catalog.effort_label(levels, "") == "default"
  assert catalog.effort_label(levels, "xhigh") == "high"
  assert catalog.effort_label([], "high") == "default"
  assert catalog.effort_choice(levels, "default") == ""
  assert catalog.effort_choice(levels, "high") == "high"
  assert catalog.effort_choice(levels, "medium") == ""
  assert catalog.is_default("auto") and catalog.is_default("adaptive") and catalog.is_default("default") and catalog.is_default("")
  assert !catalog.is_default("low")
  assert catalog.valid_level("future-tier") and !catalog.valid_level("two words")
  # An untouched default pick keeps the wish when the model runs at the picked level.
  assert catalog.picked_effort(["low", "medium", "high"], "xhigh", "high", true) == "high"
  assert catalog.picked_effort(["low", "medium", "high"], "xhigh", "low", true) == "low"
}

test catalog_speed_modes_follow_route_model_and_catalog {
  let gateway_model = catalog.Model(id: "openai/gpt-5", levels: ["low"], fast: true, ultrafast: true, context_window: null)
  let other_model = catalog.Model(id: "anthropic/claude-sonnet-4-6", levels: [], fast: true, ultrafast: true, context_window: null)
  let plain = catalog.Model(id: "openai/gpt-5", levels: [], fast: false, ultrafast: false, context_window: null)
  assert catalog.fast_available(gateway_model) and !catalog.fast_available(plain)
  # Ultrafast needs the gateway route, an openai model and the catalog's priced tier.
  assert catalog.ultra_supported("gateway", gateway_model)
  assert !catalog.ultra_supported("local", gateway_model)
  assert !catalog.ultra_supported("gateway", other_model)
  assert !catalog.ultra_supported("gateway", plain)
  assert catalog.speed_rows("gateway", gateway_model) == ["normal", "fast", "ultrafast"]
  assert catalog.speed_rows("gateway", other_model) == ["normal", "fast"]
  assert catalog.speed_rows("local", gateway_model) == ["normal", "fast"]
  assert catalog.speed_rows("gateway", plain) == ["normal"]
  assert catalog.fast_mark(gateway_model, true) and !catalog.fast_mark(gateway_model, false)
  assert catalog.fast_mark(catalog.Model(id: "openai/gpt-5-fast", levels: [], fast: false, ultrafast: false, context_window: null), false)
  assert catalog.ultrafast_mark("gateway", gateway_model, true) and !catalog.ultrafast_mark("gateway", gateway_model, false)
  assert catalog.speed_label("gateway", gateway_model, false, true) == "ultrafast"
  assert catalog.speed_label("gateway", gateway_model, true, false) == "fast"
  assert catalog.speed_label("gateway", plain, false, false) == "normal"
}

test catalog_parses_the_gateway_catalog_and_the_model_list {
  let body = """{"object":"list","data":[
    {"id":"openai/gpt-5","type":"language","owned_by":"openai","tags":["tool-use","reasoning"],"reasoning_options":[{"type":"effort","values":["low","medium","high","xhigh"]}],"fast_options":[{"type":"toggle"}],"pricing":{"service_tiers":{"ultrafast":{"input":"0.00006","output":"0.0003"}}},"context_window":256000},
    {"id":"anthropic/claude-sonnet-4-6","type":"language","owned_by":"anthropic","tags":["tool-use"],"reasoning_options":[{"type":"effort","values":["low","high"]}]},
    {"id":"acme/incomplete","type":"language","owned_by":"openai","pricing":{"service_tiers":{"ultrafast":{"input":"0.1"}}}},
    {"id":"acme/embed","type":"embedding","owned_by":"acme"},
    {"id":"vercel/auto","type":"router","tags":["tool-use"]}
  ]}"""
  let models = catalog.parse_gateway(body)
  assert models.len() == 4, f"{models.len()}"
  assert models[0].id == "openai/gpt-5" and models[0].levels == ["low", "medium", "high", "xhigh"]
  assert models[0].fast and models[0].ultrafast and models[0].context_window == 256000
  assert models[1].id == "anthropic/claude-sonnet-4-6" and models[1].levels == ["low", "high"] and !models[1].fast and !models[1].ultrafast
  # Ultrafast needs both prices: a tier with only input is not offered.
  assert models[2].id == "acme/incomplete" and !models[2].ultrafast
  assert models[3].id == "vercel/auto"
  assert catalog.parse_gateway("{ not json").len() == 0
  assert catalog.parse_gateway("{\"data\":\"no\"}").len() == 0
  # The OpenAI-style list: data ids in order, repeats dropped; a bare array too.
  assert catalog.parse_model_ids("{\"data\":[{\"id\":\"a\"},{\"id\":\"b\"},{\"id\":\"a\"},{\"id\":3}]}") == ["a", "b"]
  assert catalog.parse_model_ids("[{\"id\":\"x\"},{\"id\":\"y\"}]") == ["x", "y"]
  assert catalog.parse_model_ids("nope").len() == 0
}

test catalog_merges_declared_models_with_the_provider_list {
  let declared = [
    catalog.Model(id: "openai/gpt-5", levels: ["low", "high"], fast: false, ultrafast: false, context_window: 256000),
    catalog.Model(id: "openai/gpt-5-mini", levels: [], fast: false, ultrafast: false, context_window: null),
  ]
  let listed = [
    catalog.Model(id: "openai/gpt-5", levels: ["low", "medium", "high", "xhigh"], fast: true, ultrafast: false, context_window: null),
    catalog.Model(id: "openai/gpt-5-mini", levels: ["low", "medium", "high"], fast: false, ultrafast: false, context_window: null),
    catalog.Model(id: "openai/gpt-5-nano", levels: [], fast: false, ultrafast: false, context_window: null),
  ]
  let merged = catalog.merge(declared, listed, [], true)
  assert merged.len() == 3
  assert merged[0].id == "openai/gpt-5" and merged[0].levels == ["low", "medium", "high", "xhigh"]
  assert merged[0].fast and merged[0].context_window == 256000
  assert merged[1].levels == ["low", "medium", "high"] and merged[1].context_window == 256000
  # A model only the server lists joins after the declared ones, with FX's built-in
  # gateway context window.
  assert merged[2].id == "openai/gpt-5-nano" and merged[2].context_window == 256000
  assert catalog.gateway_context_window("anthropic/claude-sonnet-4-6") == 1000000
  assert catalog.gateway_context_window("anthropic/claude-haiku-4-5") == 200000
  assert catalog.gateway_context_window("openai/o3") == 200000
  assert catalog.gateway_context_window("openai/gpt-4o") == 128000
  assert catalog.gateway_context_window("xai/grok-4") == 131072
  assert catalog.gateway_context_window("google/gemini-3") == 1000000
  assert catalog.gateway_context_window("moonshotai/kimi-k3") == null
  # A configured connection's `/models` ids append after the declared models.
  let ids = catalog.merge(declared, [], ["openai/gpt-5", "served/extra"], false)
  assert ids.len() == 3 and ids[2].id == "served/extra" and !ids[2].fast and ids[2].context_window == null
  # A failed fetch leaves the declared models.
  let fallback = catalog.load("local", "http://127.0.0.1:9/v1", true, declared)
  assert fallback.models.len() == 2 and fallback.models[0].id == "openai/gpt-5"
  assert fallback.note == "Provider catalog: models from profile settings."
  assert catalog.origin_of("http://127.0.0.1:9/v1") == "http://127.0.0.1:9"
  assert catalog.origin_of("http://127.0.0.1:9") == "http://127.0.0.1:9"
}

test identity_reads_levels_and_the_model_controls_from_settings {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let probe = home / "probe.xsh"
    probe.write("""use config.identity
use json
export proc main() -> Result[Unit, Error] {
  let cfg = identity.parse_tui(["tui", "--provider", "omlx", "--model", "first"])?
  let out = {model: cfg.model, effort: identity.effort_name(cfg.effort), levels: cfg.effort_levels, effort_setting: cfg.effort_setting, fast: cfg.fast_mode, ultrafast: cfg.ultrafast_mode, fetch_models: cfg.fetch_models, endpoint: cfg.provider_endpoint, override: cfg.model_override, metadata: [{id: entry.id, levels: entry.levels, window: entry.context_window} for entry in cfg.model_metadata]}
  print (json.encode(out)?)
  Ok(())
}
""")
    let command = f"env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{probe}'"
    # The settings text keeps its key order: `reasoning_efforts` lists the levels in that
    # order, and `model_metadata` lists the declared models in its own.
    (fx_home / "settings.json").write("""{"provider":"omlx","auto_upgrade":false,
      "providers":{"omlx":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:8000/v1","auth":{"type":"none"},"fetch_models":true,
        "model_metadata":{"first":{"context_window":1000,"reasoning_efforts":{"low":{"reasoning_effort":"low"},"medium":{},"high":{}}},"second":{}}}},
      "models":{"omlx":"first"},"effort":"high","fast_mode":true,"ultrafast_mode":true}""")
    let finished = run.capture --text --timeout=60s sh -c $command?
    assert finished.status.exited() and (finished.status.exit_code() ?? 1) == 0, f"{finished.stderr}"
    let cfg: Map[Any] = json.decode(finished.stdout.trim())?.require()?
    assert cfg.get("model")? == "first"
    assert json.encode(cfg.get("levels")?)? == "[\"low\",\"medium\",\"high\"]", f"{finished.stdout}"
    assert cfg.get("effort")? == "high" and cfg.get("effort_setting")? == "high"
    assert cfg.get("fast")? == true and cfg.get("ultrafast")? == true
    assert cfg.get("fetch_models")? == true and cfg.get("endpoint")? == "http://127.0.0.1:8000/v1"
    assert cfg.get("override")? == true
    assert json.encode(cfg.get("metadata")?)? == "[{\"id\":\"first\",\"levels\":[\"low\",\"medium\",\"high\"],\"window\":1000},{\"id\":\"second\",\"levels\":[],\"window\":null}]", f"{finished.stdout}"
    # The effort setting is a wish; `auto` and absent both mean the model's default.
    (fx_home / "settings.json").write("""{"provider":"omlx","providers":{"omlx":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:8000/v1","auth":{"type":"none"},"model_metadata":{"first":{"reasoning_efforts":{"low":{}}}}}},"models":{"omlx":"first"},"effort":"auto"}""")
    let again = run.capture --text --timeout=60s sh -c $command?
    assert again.status.exited() and (again.status.exit_code() ?? 1) == 0, f"{again.stderr}"
    let defaulted: Map[Any] = json.decode(again.stdout.trim())?.require()?
    assert defaulted.get("effort")? == "auto" and (defaulted.get("effort_setting") ?? null) == null, f"{again.stdout}"
    assert defaulted.get("fast")? == false and defaulted.get("ultrafast")? == false
    assert json.encode(defaulted.get("metadata")?)? == "[{\"id\":\"first\",\"levels\":[\"low\"],\"window\":null}]", again.stdout
    # A level name a model lists is a valid saved effort; unknown CLI flags still fail.
    assert identity.effort_name(identity.effort_of_any("future-tier")?) == "future-tier"
    assert identity.effort_of("unbounded") is Err(_)
    assert identity.effort_name(identity.effort_of("auto")?) == "auto"
    assert identity.effort_name(identity.effort_of("default")?) == "auto"
  }
}

test settings_file_saves_the_model_pick_patch_and_effort {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (fx_home / "settings.json").write("""{"keep":{"nested":7},"provider":"omlx","models":{"omlx":"local"},"effort":"low"}""")
    settings_file.set_model_pick(fx_home, "omlx", "alt", "high", true, false)?
    let text = (fx_home / "settings.json").read_text()?
    let saved: Map[Any] = json.decode(text)?.require()?
    assert saved.get("keep")? != null
    let models = saved.get("models")?.require(Map[Any])?
    assert models.get("omlx")? == "alt"
    assert saved.get("provider")? == "omlx" and saved.get("effort")? == "high"
    assert saved.get("fast_mode")? == true and saved.get("ultrafast_mode")? == false
    assert saved.get("fast_mode_model_bound")? == true
    settings_file.set_effort(fx_home, "auto")?
    let values = settings_file.load(fx_home)
    assert values.effort == "auto" and values.fast_mode and !values.ultrafast_mode
    assert values.models["omlx"] == "alt"
    assert "keep" in (fx_home / "settings.json").read_text()?
  }
}

proc request_body(ask: identity.Ask, messages: List[Any]) -> Map[Any] {
  let outbound = client.request(ask, messages, "11111111111111111111111111111111")?
  json.decode(outbound.body)?.require(Map[Any])?
}

proc sample_ask(route: identity.Route, effort: identity.Effort, fast_mode: Bool, ultrafast_mode: Bool) -> identity.Ask {
  identity.Ask(
    home: p"/tmp/unused", provider: if route is identity.Gateway { "gateway" } else if route is identity.Responses { "subscription" } else { "omlx" },
    route:, url: "http://127.0.0.1:9/v1/chat/completions", model: "openai/gpt-5", effort:, prompt: "", mode: .Text, resume: null,
    save: false, steps: 4, timeout: 10s, timeout_ms: 10000, rules: permission.decode("allow"), policy: {}, permission_mode: pmode.Ask,
    workspace: "", mcp_limit: 8, system: "", tools: [], fast_mode:, ultrafast_mode:,
  )
}

test client_sends_effort_fast_and_ultrafast_as_fx_does_per_route {
  let messages: List[Any] = [{role: "user", content: "hi"}]
  # Gateway route: FX's v4 body carries `reasoning` only for a named level; Fast mode
  # asks for `providerOptions.gateway.speed`, Ultrafast for the OpenAI service tier.
  let plain_gateway = request_body(sample_ask(identity.Gateway, identity.effort_of("auto")?, false, false), messages)
  assert (plain_gateway.get("reasoning") ?? null) == null and (plain_gateway.get("providerOptions") ?? null) == null
  let effort_gateway = request_body(sample_ask(identity.Gateway, identity.effort_of("high")?, false, false), messages)
  assert effort_gateway.get("reasoning")? == "high" and (effort_gateway.get("providerOptions") ?? null) == null
  let fast_gateway = request_body(sample_ask(identity.Gateway, identity.effort_of("auto")?, true, false), messages)
  let fast_provider = fast_gateway.get("providerOptions")?.require(Map[Any])?
  assert fast_provider.get("gateway")?.require(Map[Any])?.get("speed")? == "fast"
  assert (fast_provider.get("openai") ?? null) == null
  let ultra_gateway = request_body(sample_ask(identity.Gateway, identity.effort_of("auto")?, false, true), messages)
  let ultra_provider = ultra_gateway.get("providerOptions")?.require(Map[Any])?
  assert ultra_provider.get("openai")?.require(Map[Any])?.get("serviceTier")? == "ultrafast"
  let only = ultra_provider.get("gateway")?.require(Map[Any])?.get("only")?.require(List[Any])?
  assert only.len() == 1 and only[0] == "openai"
  assert (ultra_provider.get("gateway")?.require(Map[Any])?.get("speed") ?? null) == null
  # Chat Completions keeps XFX's `reasoning_effort`; FX's `auto` maps to XFX's default.
  let auto_chat = request_body(sample_ask(identity.Local, identity.effort_of("auto")?, false, false), messages)
  assert auto_chat.get("reasoning_effort")? == "low"
  let high_chat = request_body(sample_ask(identity.Local, identity.effort_of_any("future-tier")?, false, false), messages)
  assert high_chat.get("reasoning_effort")? == "future-tier"
  # The subscription route names the effort only when it is not the default.
  let auto_responses = request_body(sample_ask(identity.Responses, identity.effort_of("auto")?, false, false), messages)
  assert (auto_responses.get("reasoning") ?? null) == null
  let high_responses = request_body(sample_ask(identity.Responses, identity.effort_of("high")?, false, false), messages)
  assert high_responses.get("reasoning")?.require(Map[Any])?.get("effort")? == "high"
}

test tui_model_controls_effort_fast_catalog_and_persistence_over_a_pty {
  let root = fs.cwd()?.resolve()?
  let xsh = root / ".work/tmp/xsh/target/debug/xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    (home / "work").mkdir()
    (home / "work/xsht-config.ini").write(f"module_path = {root}/src\n  {root}/.work/tmp/xsh\n  {modules}\n")
    let listener = net.listen("127.0.0.1", 0)?
    # The settings text keeps its key order: `reasoning_efforts` lists the levels in its
    # written order (as FX's settings do), which `json.encode` of a map would sort.
    let settings = f"""{{"keep":{{"nested":7}},"provider":"omlx","auto_upgrade":false,
      "providers":{{"omlx":{{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:{listener.port}/v1","auth":{{"type":"none"}},"fetch_models":true,
        "model_metadata":{{"local-model":{{"context_window":131072,"max_output_tokens":8192,"reasoning_efforts":{{"low":{{"reasoning_effort":"low"}},"medium":{{}},"high":{{}}}}}},
          "alt-model":{{"context_window":131072,"max_output_tokens":8192,"reasoning_efforts":{{"low":{{}},"high":{{}}}}}}}}}}}},
      "models":{{"omlx":"local-model"}}}}"""
    (fx_home / "settings.json").write(settings)
    let pty = unix.open_pty()?
    defer unix.close_fd(pty.master)
    defer unix.close_fd(pty.replica)
    let ids = ["local-model", "alt-model", "served-model"]
    let outcomes = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        serve_models(listener, home, ids)
        "listen"
      } else {
        drive_model_controls(pty.master, pty.replica, pty.name, home, fx_home, xsh, root, modules)
        "drive"
      }
    } |> collect()
    assert "listen" in outcomes and "drive" in outcomes
    assert "keep" in settings_of(fx_home), f"unknown key lost: {settings_of(fx_home)}"
  }
}

proc drive_model_controls(master: Int, replica: Int, tty_name: Str, home: Path, fx_home: Path, runtime: Path, root: Path, modules: Str) {
  let _ = unix.set_window_size(rows: 40, cols: 140, fd: replica)?
  let env = f"HOME='{home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' TERM='xterm-256color' COLORTERM='truecolor' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
  let tui = f"env -i {env} '{runtime}' '{root}/src/main.xsh' -- tui --auto --provider omlx --model local-model 2>{home}/child.err"
  let command = process.command_argv("/bin/sh", ["sh", "-c", f"cd '{home}/work' && {tui}; echo tui=$? > '{home}/status.txt'"])
  let _child = unix.spawn_with_tty(command, tty: tty_name)?
  var text = ""
  var tail = b""
  var ready_tries = 0
  while text.find("Run /help for commands") == null and ready_tries < 400 {
    ready_tries += 1
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 100)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail, chunk]))
        text += split.text
        tail = split.rest
      }
    }
  }
  assert text.find("Run /help for commands") != null, f"no welcome frame; err={(home / "child.err").read_text() ?? "none"}"
  # The effort is the model's default at launch: no effort label on the statusline.
  text = wait_frame(master, text, "auto · local-model · ?/131k · auto80%", 100)?

  # --- /effort lists default and the model's levels, and picking one saves it ---------
  send(master, "/effort\r")
  # The hint row paints last, so its arrival means the whole menu is on screen.
  text = wait_frame(master, text, "↑↓ navigate     enter use     esc close", 100)?
  let menu = last_frame(text)
  assert "Effort 4  local-model" in menu, menu
  assert "  default  current" in menu and "  low" in menu and "  medium" in menu and "  high" in menu, menu
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\r")
  text = wait_frame(master, text, "Reasoning effort set to medium for local-model", 100)?
  text = wait_frame(master, text, "auto · local-model · medium · ?/131k · auto80%", 100)?
  assert "\"effort\":\"medium\"" in settings_of(fx_home), settings_of(fx_home)

  # --- the next turn sends the chosen effort -------------------------------------------
  send(master, "first prompt\r")
  text = wait_frame(master, text, "reply medium", 200)?
  let recorded = (home / "requests.jsonl").read_text()?.trim().split("\n")
  let sent: Map[Any] = json.decode(recorded[-1])?.require()?
  assert sent.get("model")? == "local-model" and sent.get("reasoning_effort")? == "medium", recorded[-1]

  # --- /effort default returns to the model's default and saves `auto` ----------------
  send(master, "/effort default\r")
  text = wait_frame(master, text, "Reasoning effort set to default for local-model", 100)?
  # After a turn the statusline reports the context used instead of `?`; the effort label
  # is gone.
  text = wait_frame(master, text, "auto · local-model · 0k/131k 0%", 100)?
  assert "\"effort\":\"auto\"" in settings_of(fx_home), settings_of(fx_home)
  assert !("· medium ·" in last_frame(text))

  # --- an explicitly chosen `low` is a level like any other and shows on the statusline
  send(master, "/effort low\r")
  text = wait_frame(master, text, "Reasoning effort set to low for local-model", 100)?
  text = wait_frame(master, text, "auto · local-model · low · 0k/131k 0%", 100)?
  assert "\"effort\":\"low\"" in settings_of(fx_home), settings_of(fx_home)
  send(master, "/effort default\r")
  text = wait_frame(master, text, "auto · local-model · 0k/131k 0%", 100)?

  # --- /model lists the profile models and the model only the server lists ------------
  send(master, "/model\r")
  text = wait_frame(master, text, "Provider catalog", 100)?
  let picker = last_frame(text)
  assert "local-model" in picker and "alt-model" in picker and "served-model" in picker, picker
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\r")
  # alt-model declares levels, so the effort column opens under `/model alt-model `; the
  # statusline paints the picked model last.
  text = wait_frame(master, text, "auto · alt-model · 0k/131k 0%", 100)?
  let column = last_frame(text)
  assert "/model alt-model" in column and "default" in column and "low" in column and "high" in column, column
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\u{1b}[B")
  pause(120)
  send(master, "\r")
  text = wait_frame(master, text, "Switched to alt-model (effort: high, speed: normal)", 100)?
  text = wait_frame(master, text, "auto · alt-model · high · 0k/131k 0%", 100)?
  assert "\"alt-model\"" in settings_of(fx_home) and "\"effort\":\"high\"" in settings_of(fx_home), settings_of(fx_home)

  # --- /settings Reasoning effort row steps and saves with the saved line -------------
  send(master, "/settings\r")
  text = wait_frame(master, text, "Settings 15", 100)?
  for _ in range(7) {
    send(master, "\u{1b}[B")
    pause(60)
  }
  send(master, "\u{1b}[C")
  text = wait_frame(master, text, "effort: saved to global settings (scope=global)", 100)?
  assert "\"effort\":\"auto\"" in settings_of(fx_home), settings_of(fx_home)
  send(master, "\u{1b}")
  text = wait_frame(master, text, "auto · alt-model · 0k/131k 0%", 100)?

  # --- a model only the server lists is picked and saved ------------------------------
  send(master, "/model\r")
  text = wait_frame(master, text, "Provider catalog", 100)?
  # The picker opens on the current model's row (alt-model), so one Down reaches the
  # model only the server lists.
  send(master, "\u{1b}[B")
  pause(100)
  send(master, "\r")
  text = wait_frame(master, text, "Switched to served-model (effort: default, speed: normal)", 100)?
  # A model only the server lists has no declared context window: no context segment.
  text = wait_frame(master, text, "auto · served-model · 0k · CH?", 100)?
  assert "\"served-model\"" in settings_of(fx_home), settings_of(fx_home)

  # --- /fast on a chat-completions provider says the model has no Fast mode ------------
  # The picker's own patch wrote `fast_mode: false` and the bound flag, as FX's
  # `finishPickerChoiceFrom` does; the refused `/fast on` must leave it off.
  send(master, "/fast on\r")
  text = wait_frame(master, text, "fast: This model does not come with a fast mode.", 100)?
  let after_fast: Map[Any] = json.decode(settings_of(fx_home))?.require()?
  assert (after_fast.get("fast_mode") ?? null) != true, settings_of(fx_home)
  send(master, "\u{3}")
  pause(120)
  send(master, "\u{3}")
  var tries = 0
  var tail_end = b""
  while tries < 500 {
    tries += 1
    let status = (home / "status.txt").read_text() ?? { |_| "" }
    break when status == "tui=0\n"
    let ready = unix.poll_fd(master, ["readable"], timeout_ms: 10)?
    if !ready.is_empty() {
      if let Ok(chunk) = unix.read_fd(master, 65536) {
        let split = input.utf8_split(bytes.concat([tail_end, chunk]))
        text += split.text
        tail_end = split.rest
      }
    }
  }
  assert tries < 500, f"tui child did not exit: status={(home / "status.txt").read_text() ?? "none"} err={(home / "child.err").read_text() ?? "none"} frame={last_frame(text)}"
  Ok(())
}
