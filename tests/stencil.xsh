use bytes
use fs
use json
use net
use process
use stencil.auth
use stencil.broker
use time

proc read_request(conn: TcpConnection) -> Result[Map[Any], Error] {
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
  let headers = collect {
    for h in head.headers { yield {name: h.name, value: h.value} }
  }
  Ok({method: head.method, target: head.target, headers: headers, body: body.utf8() ?? ""})
}

proc reply(conn: TcpConnection, status: Int, content_type: Str, body: Str) {
  let reason = if status == 200 { "OK" } else { "Status" }
  conn.send(bytes.from_text(f"HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"))
  conn.send(bytes.from_text(body))
  let _ = conn.close()
}

test stencil_login_stores_private_credentials_and_refresh_rotates {
  tempdir dir {
    let state = dir / "state"
    let listener = net.listen("127.0.0.1", 0)?
    let token_port = listener.port
    let auth_base = f"http://127.0.0.1:{token_port}"
    let start = auth.begin_login(state, auth_base, 0)?
    assert start.url.starts_with(auth_base + "/oauth/authorize?")
    assert "client_id=omp" in start.url
    assert "code_challenge_method=S256" in start.url
    assert start.redirect_uri.starts_with("http://127.0.0.1:") and start.redirect_uri.ends_with("/callback")
    let token_body = json.encode({access_token: "access-token-canary", refresh_token: "refresh-token-canary", token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access"})?
    let userinfo_body = json.encode({sub: "subject-1", email: "fixture@example.invalid"})?
    let callback_target = f"/callback?code=code-1&state={start.state}"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        var captured_form = ""
        var served = 0
        while served < 2 {
          let conn = listener.accept(timeout: 25s)?
          let captured = read_request(conn)?
          if (captured.get("target")?.require(Str) ?? "") == "/oauth/userinfo" {
            reply(conn, 200, "application/json", userinfo_body)
          } else {
            captured_form = captured.get("body")?.require(Str) ?? ""
            reply(conn, 200, "application/json", token_body)
          }
          served += 1
        }
        json.encode({body: captured_form})?
      } else if index == 1 {
        var connected = null
        var tries = 0
        while tries < 100 {
          if let Ok(found) = net.connect("127.0.0.1", start.port, 2s) {
            connected = found
            break
          } else {
            time.sleep(50ms)
            tries += 1
          }
        }
        guard let conn = connected else { fail "callback listener never came up" }
        let _ = conn.send(bytes.from_text(f"GET {callback_target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"))
        var raw = b""
        loop {
          let part = conn.recv(4096)?
          break when part.is_empty()
          raw = bytes.concat([raw, part])
          break when raw.len() > 8192
        }
        raw.utf8() ?? ""
      } else {
        json.encode(auth.finish_login(state, start, 30000)?)?
      }
    }
    let token_request: Map[Any] = json.decode(jobs[0])?.require()?
    let sent_form = token_request.get("body")?.require(Str) ?? ""
    assert "grant_type=authorization_code" in sent_form
    assert "code=code-1" in sent_form and "client_id=omp" in sent_form
    assert f"code_verifier={start.verifier}" in sent_form
    assert "Signed in" in jobs[1]
    let stored: Map[Any] = json.decode(jobs[2])?.require()?
    assert stored.get("subject")? == "subject-1" and stored.get("email")? == "fixture@example.invalid"
    let status = auth.status(state)?
    assert status.get("configured")? == true
    let status_text = json.encode(status)?
    assert !("access-token-canary" in status_text) and !("refresh-token-canary" in status_text)
    let dir_info = (state / "stencil").metadata()?
    assert dir_info.mode.bit_and(0o777) == 0o700
    let creds = (state / "stencil/credentials.json")
    assert (creds.metadata()?.mode.bit_and(0o777)) == 0o600
    assert "access-token-canary" in creds.read_text()?
    let stored_fields = json.decode(creds.read_text()?)?.require(Map[Any])?
    var expired_fields = stored_fields
    var expired_tokens = expired_fields.get("tokens")?.require(Map[Any])?
    expired_tokens["expires_at"] = 1
    expired_fields["tokens"] = expired_tokens
    let expired_root = fs.open_root(state / "stencil")?
    expired_root.write_atomic(p"credentials.json", json.encode(expired_fields)?, mode: 0o600, replace: "regular_or_absent")?

    let refreshed = json.encode({access_token: "fresh-access", refresh_token: "refresh-2", token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access"})?
    let refresh_jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let conn = listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        reply(conn, 200, "application/json", refreshed)
        json.encode({body: captured.get("body")?.require(Str) ?? ""})?
      } else {
        auth.access_token(state, auth_base)?
      }
    }
    let refresh_body = json.decode(refresh_jobs[0])?.require(Map[Any])?.get("body")?.require(Str) ?? ""
    assert "grant_type=refresh_token" in refresh_body and "refresh_token=refresh-token-canary" in refresh_body
    assert refresh_jobs[1] == "fresh-access"
    assert auth.logout(state)? == true
    assert auth.logout(state)? == false
    assert auth.status(state)?.get("configured")? == false
  }
}

test stencil_login_state_mismatch_stores_nothing {
  tempdir dir {
    let state = dir / "state"
    let listener = net.listen("127.0.0.1", 0)?
    let auth_base = f"http://127.0.0.1:{listener.port}"
    let start = auth.begin_login(state, auth_base, 0)?
    let callback_target = "/callback?code=code-1&state=wrong-state"
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        var connected = null
        var tries = 0
        while tries < 100 {
          if let Ok(found) = net.connect("127.0.0.1", start.port, 2s) {
            connected = found
            break
          } else {
            time.sleep(50ms)
            tries += 1
          }
        }
        guard let conn = connected else { fail "callback listener never came up" }
        let _ = conn.send(bytes.from_text(f"GET {callback_target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"))
        var raw = b""
        loop {
          let part = conn.recv(4096)?
          break when part.is_empty()
          raw = bytes.concat([raw, part])
          break when raw.len() > 8192
        }
        raw.utf8() ?? ""
      } else {
        match auth.finish_login(state, start, 30000) {
          Ok(_) => "unexpected:ok"
          Err(problem) => "error:" + problem.message
        }
      }
    }
    assert jobs[1].starts_with("error:") and "state mismatch" in jobs[1]
    assert auth.status(state)?.get("configured")? == false
  }
}

test stencil_broker_forwards_chat_completions_and_enforces_free_model {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = e"XSH_MODULE_PATH"?
  tempdir dir {
    let state = dir / "state"
    let fx = dir / "fx"
    let key_path = dir / "broker.key"
    let credentials = {v: 1, issuer: "https://auth.stencil.so", subject: "subject-1", email: "fixture@example.invalid", client_id: "omp", scopes: ["openid", "profile", "email", "offline_access"], tokens: {access_token: "stale-access", refresh_token: "refresh-1", token_type: "Bearer", expires_at: 1}}
    let fs_root = fs.open_root(dir)?
    fs_root.mkdir(p"state/stencil", mode: 0o700, parents: true)
    fs_root.write_atomic(p"state/stencil/credentials.json", json.encode(credentials)?, mode: 0o600, replace: "regular_or_absent")
    let token_listener = net.listen("127.0.0.1", 0)?
    let token_port = token_listener.port
    let api_listener = net.listen("127.0.0.1", 0)?
    let api_port = api_listener.port
    let pid_file = dir / "broker.pid"
    let script = f"echo $$ > '{pid_file}'; exec env -i HOME='{dir}' FX_HOME='{fx}' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{root}/src:{modules}' '{xsh}' '{root}/src/main.xsh' stencil broker --key-file '{key_path}' --port 0 --auth-base 'http://127.0.0.1:{token_port}' --api-base 'http://127.0.0.1:{api_port}/v1'"
    let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
    let first_line = child.read_stdout_line(65536, timeout: 20s)?
    guard let ready = first_line else { fail "broker produced no readiness line" }
    let ready_text = ready.utf8() ?? ""
    assert "listening on 127.0.0.1:" in ready_text
    let colon = ready_text.trim().find(":") ?? -1
    assert colon > 0
    let broker_port = json.decode(ready_text.trim()[colon + 1..])?.require(Int)?
    var key = ""
    var tries = 0
    while tries < 100 {
      if key_path.exists() ?? { |_| false } {
        key = key_path.read_text()?.trim()
        break when !key.is_empty()
      }
      time.sleep(50ms)
      tries += 1
    }
    assert key.count_chars() == 64
    assert (key_path.metadata()?.mode.bit_and(0o777)) == 0o600
    let sse = "data: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"hello\"},\"finish_reason\":null}]}\n\ndata: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n"
    let jobs = [0, 1, 2, 3] |> par-map(jobs: 4) { |index|
      if index == 0 {
        let conn = token_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        reply(conn, 200, "application/json", json.encode({access_token: "fresh-access", refresh_token: "refresh-2", token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access"})?)
        json.encode({body: captured.get("body")?.require(Str) ?? ""})?
      } else if index == 1 {
        let conn = api_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        let headers = captured.get("headers")?.require(List[Any])?
        let auth_values = [h.require(Map[Any])?.get("value")?.require(Str) ?? "" for h in headers if (h.require(Map[Any])?.get("name")?.require(Str) ?? "") == "Authorization"]
        reply(conn, 200, "text/event-stream", sse)
        json.encode({target: captured.get("target")?.require(Str) ?? "", auth: auth_values, body: captured.get("body")?.require(Str) ?? ""})?
      } else if index == 2 {
        let response = net.request({method: "POST", url: f"http://127.0.0.1:{broker_port}/v1/chat/completions", headers: [{name: "Authorization", value: "Bearer " + key}, {name: "Content-Type", value: "application/json"}], body: bytes.from_text("{\"model\":\"meta/muse-glimmer-1.5\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":true}"), redirects: 0, timeout: 25s, max_body_bytes: 65536})?
        json.encode({status: response.status, stdout: response.body.utf8() ?? ""})?
      } else {
        let response = net.request({method: "POST", url: f"http://127.0.0.1:{broker_port}/v1/chat/completions", headers: [{name: "Authorization", value: "Bearer " + key}, {name: "Content-Type", value: "application/json"}], body: bytes.from_text("{\"model\":\"openai/gpt-6\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":true}"), redirects: 0, timeout: 25s, max_body_bytes: 65536})?
        json.encode({status: response.status, stdout: response.body.utf8() ?? ""})?
      }
    }
    let refresh_request: Map[Any] = json.decode(jobs[0])?.require()?
    assert "grant_type=refresh_token" in (refresh_request.get("body")?.require(Str) ?? "")
    let upstream: Map[Any] = json.decode(jobs[1])?.require()?
    assert upstream.get("target")? == "/v1/chat/completions"
    let upstream_auth = upstream.get("auth")?.require(List[Any])?
    assert upstream_auth.len() == 1 and upstream_auth[0].require(Str)? == "Bearer fresh-access"
    let allowed: Map[Any] = json.decode(jobs[2])?.require()?
    assert allowed.get("status")? == 200
    assert "hello" in (allowed.get("stdout")?.require(Str) ?? "")
    let denied: Map[Any] = json.decode(jobs[3])?.require()?
    assert "model_not_allowed" in (denied.get("stdout")?.require(Str) ?? "")
    let pid_text = pid_file.read_text()?
    let _ = process.kill(json.decode(pid_text.trim())?.require(Int)?, signal: "TERM")
  }
}

test stencil_session_ask_starts_broker_and_runs {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = e"XSH_MODULE_PATH"?
  tempdir dir {
    let state = dir / "state"
    let work = dir / "work"
    work.mkdir()
    let credentials = {v: 1, issuer: "https://auth.stencil.so", subject: "subject-1", email: "fixture@example.invalid", client_id: "omp", scopes: ["openid", "profile", "email", "offline_access"], tokens: {access_token: "stale-access", refresh_token: "refresh-1", token_type: "Bearer", expires_at: 1}}
    let fs_root = fs.open_root(dir)?
    fs_root.mkdir(p"state/stencil", mode: 0o700, parents: true)
    fs_root.write_atomic(p"state/stencil/credentials.json", json.encode(credentials)?, mode: 0o600, replace: "regular_or_absent")
    let token_listener = net.listen("127.0.0.1", 0)?
    let token_port = token_listener.port
    let api_listener = net.listen("127.0.0.1", 0)?
    let api_port = api_listener.port
    let sse = "data: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"session reply\"},\"finish_reason\":null}]}\n\ndata: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        let conn = token_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        reply(conn, 200, "application/json", json.encode({access_token: "fresh-access", refresh_token: "refresh-2", token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access"})?)
        json.encode({body: captured.get("body")?.require(Str) ?? ""})?
      } else if index == 1 {
        let conn = api_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        let headers = captured.get("headers")?.require(List[Any])?
        let auth_values = [h.require(Map[Any])?.get("value")?.require(Str) ?? "" for h in headers if (h.require(Map[Any])?.get("name")?.require(Str) ?? "") == "Authorization"]
        reply(conn, 200, "text/event-stream", sse)
        json.encode({target: captured.get("target")?.require(Str) ?? "", auth: auth_values, body: captured.get("body")?.require(Str) ?? ""})?
      } else {
        let command = f"cd '{work}' && env -i HOME='{dir}' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{root}/src:{modules}' '{xsh}' '{root}/src/main.xsh' stencil --auth-base 'http://127.0.0.1:{token_port}' --api-base 'http://127.0.0.1:{api_port}/v1' ask --json -- 'say hi'"
        let result = run.capture --text --timeout=60s sh -c $command
        let finished = result?
        json.encode({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})?
      }
    }
    let upstream: Map[Any] = json.decode(jobs[1])?.require()?
    assert upstream.get("target")? == "/v1/chat/completions"
    let upstream_auth = upstream.get("auth")?.require(List[Any])?
    assert upstream_auth.len() == 1 and upstream_auth[0].require(Str)? == "Bearer fresh-access"
    let ask: Map[Any] = json.decode(jobs[2])?.require()?
    assert ask.get("exit")? == 0, ask.get("stderr")?.require(Str) ?? ""
    assert "session reply" in (ask.get("stdout")?.require(Str) ?? "")
    assert (state / "sessions/v2").exists()?
  }
}

test stencil_ask_end_to_end_through_broker {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = e"XSH_MODULE_PATH"?
  tempdir dir {
    let state = dir / "state"
    let fx = dir / "fx"
    fx.mkdir()
    let work = dir / "work"
    work.mkdir()
    let key_path = dir / "broker.key"
    let credentials = {v: 1, issuer: "https://auth.stencil.so", subject: "subject-1", email: "fixture@example.invalid", client_id: "omp", scopes: ["openid", "profile", "email", "offline_access"], tokens: {access_token: "stale-access", refresh_token: "refresh-1", token_type: "Bearer", expires_at: 1}}
    let fs_root = fs.open_root(dir)?
    fs_root.mkdir(p"state/stencil", mode: 0o700, parents: true)
    fs_root.write_atomic(p"state/stencil/credentials.json", json.encode(credentials)?, mode: 0o600, replace: "regular_or_absent")
    let token_listener = net.listen("127.0.0.1", 0)?
    let token_port = token_listener.port
    let api_listener = net.listen("127.0.0.1", 0)?
    let api_port = api_listener.port
    let script = f"exec env -i HOME='{dir}' FX_HOME='{fx}' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{root}/src:{modules}' '{xsh}' '{root}/src/main.xsh' stencil broker --key-file '{key_path}' --port 0 --auth-base 'http://127.0.0.1:{token_port}' --api-base 'http://127.0.0.1:{api_port}/v1'"
    let child = process.spawn_duplex(process.command_argv("/bin/sh", ["sh", "-c", script]), 60s)?
    let first_line = child.read_stdout_line(65536, timeout: 20s)?
    guard let ready = first_line else { fail "broker produced no readiness line" }
    let ready_text = ready.utf8() ?? ""
    let colon = ready_text.trim().find(":") ?? -1
    let broker_port = json.decode(ready_text.trim()[colon + 1..])?.require(Int)?
    var key = ""
    var tries = 0
    while tries < 100 {
      if key_path.exists() ?? { |_| false } {
        key = key_path.read_text()?.trim()
        break when !key.is_empty()
      }
      time.sleep(50ms)
      tries += 1
    }
    assert !key.is_empty()
    let settings = {provider: "stencil", providers: {stencil: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{broker_port}/v1", auth: {type: "broker"}}}, models: {stencil: "meta/muse-glimmer-1.5"}, effort: "low", tools: ["read_file"], permission: {"*": "deny", read: "allow"}}
    (fx / "settings.json").write(json.encode(settings)?)
    let sse = "data: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"xfx reply\"},\"finish_reason\":null}]}\n\ndata: {\"id\":\"chat-1\",\"model\":\"meta/muse-glimmer-1.5\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":2,\"total_tokens\":7}}\n\ndata: [DONE]\n\n"
    let jobs = [0, 1, 2] |> par-map(jobs: 3) { |index|
      if index == 0 {
        let conn = token_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        reply(conn, 200, "application/json", json.encode({access_token: "fresh-access", refresh_token: "refresh-2", token_type: "Bearer", expires_in: 3600, scope: "openid profile email offline_access"})?)
        json.encode({body: captured.get("body")?.require(Str) ?? ""})?
      } else if index == 1 {
        let conn = api_listener.accept(timeout: 25s)?
        let captured = read_request(conn)?
        let headers = captured.get("headers")?.require(List[Any])?
        let auth_values = [h.require(Map[Any])?.get("value")?.require(Str) ?? "" for h in headers if (h.require(Map[Any])?.get("name")?.require(Str) ?? "") == "Authorization"]
        reply(conn, 200, "text/event-stream", sse)
        json.encode({target: captured.get("target")?.require(Str) ?? "", auth: auth_values, body: captured.get("body")?.require(Str) ?? ""})?
      } else {
        let command = f"cd '{work}' && env -i HOME='{dir}' FX_HOME='{fx}' XFX_STATE_HOME='{state}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{root}/src:{modules}' XFX_BROKER_KEY='{key}' '{xsh}' '{root}/src/main.xsh' ask --provider stencil --model meta/muse-glimmer-1.5 --effort low --no-save --json -- 'say hi'"
        let result = run.capture --text --timeout=60s sh -c $command
        let finished = result?
        json.encode({exit: if finished.status.exited() { finished.status.exit_code() ?? 1 } else { 1 }, stdout: finished.stdout, stderr: finished.stderr})?
      }
    }
    let upstream: Map[Any] = json.decode(jobs[1])?.require()?
    assert upstream.get("target")? == "/v1/chat/completions"
    let upstream_auth = upstream.get("auth")?.require(List[Any])?
    assert upstream_auth.len() == 1 and upstream_auth[0].require(Str)? == "Bearer fresh-access"
    let ask: Map[Any] = json.decode(jobs[2])?.require()?
    assert ask.get("exit")? == 0, ask.get("stderr")?.require(Str) ?? ""
    assert "xfx reply" in (ask.get("stdout")?.require(Str) ?? "")
  }
}

test stencil_bare_command_requires_login {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  tempdir dir {
    let result = run.capture --text --timeout=20s env XFX_STATE_HOME=$dir $xsh ${root}/src/main.xsh
    let finished = result?
    assert finished.status.exit_code()? == 1
    assert "xfx stencil login" in finished.stderr
  }
}
