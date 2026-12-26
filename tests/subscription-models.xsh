use bytes
use fs
use json
use net
use subscription.entitlement
use time

type Captured = {authorization: List[Str], target: Str}

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

proc read_head(conn: TcpConnection) -> Result[Captured, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = conn.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let authorization = [h.value for h in head.headers if h.name.lower() == "authorization"]
  Ok(Captured(authorization, head.target))
}

proc reply(conn: TcpConnection, status: Int, body: Str) {
  let _ = conn.send(bytes.from_text(f"HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"))
  let _ = conn.send(bytes.from_text(body))
  let _ = conn.close()
}

proc models_command(dir: Path, state: Path, xsh: Path, root: Path, modules: Str, port: Int, extra: Str) -> Str {
  f"env -i HOME='{dir}' FX_HOME='{dir}/fx' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' subscription models --json --api-base 'http://127.0.0.1:{port}/v1' {extra}"
}

proc seed(dir: Path, access_expires_at: Int) {
  let host = "urn:uuid:11111111-2222-4333-8444-555555555555"
  let credentials = {v: 1, host_id: host, active: 0, accounts: [{issuer: "https://auth.openai.com", subject: "subject-1", email: "fixture@example.invalid", client_id: "oaiapp_test", ext_agent_host_id: host, scopes: ["openid", "chatgpt.tokens.use.direct"], tokens: {access_token: "access-token-canary", refresh_token: "", id_token: "", token_type: "Bearer", expires_at: access_expires_at, earliest_refresh_at: null}}]}
  let fs_root = fs.open_root(dir)?
  fs_root.mkdir(p"state/subscription", mode: 0o700, parents: true)
  fs_root.write_atomic(p"state/subscription/credentials.json", json.encode(credentials)?, mode: 0o600, replace: "regular_or_absent")
}

test subscription_catalog_parse_filters_and_preserves_order {
  let models = entitlement.parse_catalog({models: [{slug: "gpt-a", display_name: "A model", visibility: "list"}, {slug: "gpt-b", visibility: "list"}, {slug: "hidden", display_name: "Hidden", visibility: "hide"}, {slug: "gpt-a", display_name: "Duplicate", visibility: "list"}]})?
  assert models.len() == 2
  assert models[0].slug == "gpt-a" and models[0].display_name == "A model"
  assert models[1].slug == "gpt-b" and models[1].display_name == "gpt-b"
  let unlisted = entitlement.parse_catalog({models: [{slug: "gpt-c", display_name: "No visibility"}]})?
  assert unlisted.is_empty()
  assert entitlement.parse_catalog({}) is Err(_)
  assert entitlement.parse_catalog({models: [{slug: "", visibility: "list"}]}) is Err(_)
  assert entitlement.parse_catalog({models: [{slug: 7, visibility: "list"}]}) is Err(_)
  assert entitlement.parse_catalog({models: "x"}) is Err(_)
  let filler = "x".repeat(129)?
  assert entitlement.parse_catalog({models: [{slug: filler, visibility: "list"}]}) is Err(_)
}

test subscription_models_command_caches_and_refreshes {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    let state = dir / "state"
    seed(dir, time.now() + 3600000)
    let catalog_body = json.encode({models: [{slug: "gpt-x", display_name: "GPT X", visibility: "list"}, {slug: "hidden-model", display_name: "Hidden", visibility: "hide"}, {slug: "gpt-y", display_name: "GPT Y", visibility: "list"}]})?
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let conn = listener.accept(timeout: 30s)?
        let captured = read_head(conn)?
        reply(conn, 200, catalog_body)
        json.encode(captured)?
      } else {
        let command = models_command(dir, state, xsh, root, modules, port, "")
        let result = run.capture --text --timeout=60s sh -c $command
        let finished = result?
        assert finished.status.ok, finished.stderr
        finished.stdout.trim()
      }
    }
    let _ = listener.close()
    let captured: Map[Any] = json.decode(jobs[0])?.require()?
    let auth_headers = captured.get("authorization")?.require(List[Any])?
    assert auth_headers.len() == 1 and auth_headers[0].require(Str)? == "Bearer access-token-canary"
    assert captured.get("target")? == "/v1/models"
    let output: Map[Any] = json.decode(jobs[1])?.require()?
    let models = output.get("models")?.require(List[Any])?
    assert models.len() == 2
    assert models[0].require(Map[Any])?.get("slug")? == "gpt-x"
    assert models[0].require(Map[Any])?.get("display_name")? == "GPT X"
    assert models[1].require(Map[Any])?.get("slug")? == "gpt-y"
    let output_text = json.encode(output)?
    assert !("access-token-canary" in output_text)
    assert output.get("expired")? == false
    let limits = output.get("limits")?.require(Map[Any])?
    assert limits.get("known")? == false and limits.get("last_event")? == null
    let cached = (state / "subscription/credentials.json").read_text()?
    assert "gpt-x" in cached and !("access-token-canary" in jobs[1])
    let entry = json.decode(cached)?.require(Map[Any])?.get("entitlement")?.require(Map[Any])?
    assert entry.get("fetched_at")? != null and entry.get("expires_at")? != null
    let again = run.capture --text --timeout=60s sh -c models_command(dir, state, xsh, root, modules, port, "")
    let reused = again?
    assert reused.status.ok, reused.stderr
    let reused_output: Map[Any] = json.decode(reused.stdout.trim())?.require()?
    assert reused_output.get("models")?.require(List[Any])?.len() == 2
    let refreshed_listener = net.listen("127.0.0.1", 0)?
    let refresh_port = refreshed_listener.port
    let refreshed_body = json.encode({models: [{slug: "gpt-z", display_name: "GPT Z", visibility: "list"}]})?
    let refresh_jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let conn = refreshed_listener.accept(timeout: 30s)?
        let captured_refresh = read_head(conn)?
        reply(conn, 200, refreshed_body)
        json.encode(captured_refresh)?
      } else {
        let command = models_command(dir, state, xsh, root, modules, refresh_port, "--refresh")
        let result = run.capture --text --timeout=60s sh -c $command
        let finished = result?
        assert finished.status.ok, finished.stderr
        finished.stdout.trim()
      }
    }
    let _ = refreshed_listener.close()
    let refresh_output: Map[Any] = json.decode(refresh_jobs[1])?.require()?
    let refresh_models = refresh_output.get("models")?.require(List[Any])?
    assert refresh_models.len() == 1 and refresh_models[0].require(Map[Any])?.get("slug")? == "gpt-z"
    let status_command = f"env -i HOME='{dir}' FX_HOME='{dir}/fx' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' subscription status --json"
    let status_result = run.capture --text --timeout=60s sh -c $status_command
    let status_finished = status_result?
    assert status_finished.status.ok, status_finished.stderr
    let status: Map[Any] = json.decode(status_finished.stdout.trim())?.require()?
    let summary = status.get("entitlement")?.require(Map[Any])?
    assert summary.get("cached")? == true and summary.get("model_count")? == 1
    let status_limits = status.get("limits")?.require(Map[Any])?
    assert status_limits.get("known")? == false and status_limits.get("last_event")? == null
    assert !("access-token-canary" in status_finished.stdout)
    let credentials_path = state / "subscription/credentials.json"
    var switched = json.decode(credentials_path.read_text()?)?.require(Map[Any])?
    let accounts = switched.get("accounts")?.require(List[Any])?
    let updated_accounts = collect {
      for row in accounts {
        let account_fields = row.require(Map[Any])?
        let renamed = account_fields.set("subject", "subject-2")
        yield renamed
      }
    }
    switched["accounts"] = updated_accounts
    credentials_path.write(json.encode(switched)?, mode: 0o600)
    let status_switched_result = run.capture --text --timeout=60s sh -c $status_command
    let status_switched = status_switched_result?
    assert status_switched.status.ok, status_switched.stderr
    let switched_status: Map[Any] = json.decode(status_switched.stdout.trim())?.require()?
    assert switched_status.get("entitlement")?.require(Map[Any])?.get("cached")? == false
    let switched_listener = net.listen("127.0.0.1", 0)?
    let switched_port = switched_listener.port
    let switched_body = json.encode({models: [{slug: "gpt-acct2", display_name: "GPT Account Two", visibility: "list"}]})?
    let switched_jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let conn = switched_listener.accept(timeout: 30s)?
        let captured_switch = read_head(conn)?
        reply(conn, 200, switched_body)
        json.encode(captured_switch)?
      } else {
        let command = models_command(dir, state, xsh, root, modules, switched_port, "")
        let result = run.capture --text --timeout=60s sh -c $command
        let finished = result?
        assert finished.status.ok, finished.stderr
        finished.stdout.trim()
      }
    }
    let _ = switched_listener.close()
    let switched_output: Map[Any] = json.decode(switched_jobs[1])?.require()?
    let switched_models = switched_output.get("models")?.require(List[Any])?
    assert switched_models.len() == 1 and switched_models[0].require(Map[Any])?.get("slug")? == "gpt-acct2"
  }
}
