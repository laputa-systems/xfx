use json

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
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

proc omlx_settings(port: Int) -> Map[Any] {
  {provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}}}, tools: ["read_file"], permission: {"*": "deny", read: "allow"}}
}

test status_and_doctor_report_the_profile_without_a_model_call {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    (fx_home / "settings.json").write(json.encode(omlx_settings(9))?)
    let status = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
    assert status.exit == 0, status.stderr
    let view: Map[Any] = json.decode(status.stdout)?.require()?
    assert view.get("valid")? == true and view.get("present")? == true
    assert view.get("provider")? == "omlx" and view.get("route")? == "local"
    assert view.get("connection_ok")? == true and view.get("tools_valid")? == true and view.get("permission_ok")? == true
    assert [item.require(Str) ?? "" for item in view.get("tools")?.require(List[Any])?] == ["read_file"]
    assert view.get("mcp_servers")?.require(List[Any])?.len() == 0 and view.get("trusted")? == false
    assert view.get("version")? == "0.0.21"
    let doctor = run_xfx(xsh, root, modules, home, work, ["doctor", "--json"])?
    assert doctor.exit == 0, doctor.stderr
    let report: Map[Any] = json.decode(doctor.stdout)?.require()?
    assert report.get("ok")? == true
    let names = [row.require(Map[Any])?.get("name")?.require(Str) ?? "" for row in report.get("checks")?.require(List[Any])?]
    assert names == ["settings", "provider", "connection", "tools", "permission", "mcp", "trust"], json.encode(names)?
    let text_status = run_xfx(xsh, root, modules, home, work, ["status"])?
    assert text_status.exit == 0 and "provider: omlx model local-model" in text_status.stdout
    let text_doctor = run_xfx(xsh, root, modules, home, work, ["doctor"])?
    assert text_doctor.exit == 0 and "ok   settings:" in text_doctor.stdout
  }
}

test status_and_doctor_report_invalid_settings_and_exit_nonzero {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    var bad = omlx_settings(9)
    bad["providers"] = {omlx: {protocol: "openai-chat-completions", base_url: "http://example.invalid/v1", auth: {type: "none"}}}
    (fx_home / "settings.json").write(json.encode(bad)?)
    let status = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
    assert status.exit == 0
    let view: Map[Any] = json.decode(status.stdout)?.require()?
    assert view.get("valid")? == false and view.get("connection_ok")? == false
    let doctor = run_xfx(xsh, root, modules, home, work, ["doctor"])?
    assert doctor.exit == 1, doctor.stderr
    assert "FAIL   connection:" in doctor.stdout
    let doctor_json = run_xfx(xsh, root, modules, home, work, ["doctor", "--json"])?
    assert doctor_json.exit == 1
    let report: Map[Any] = json.decode(doctor_json.stdout)?.require()?
    assert report.get("ok")? == false
    let checks = report.get("checks")?.require(List[Any])?
    let failed = [row.require(Map[Any])?.get("name")?.require(Str) ?? "" for row in checks if row.require(Map[Any])?.get("ok")? == false]
    assert failed == ["settings", "connection"], json.encode(failed)?
    let empty = run_xfx(xsh, root, modules, home, work, ["doctor", "--bogus"])?
    assert empty.exit == 2
    let profile = run_xfx(xsh, root, modules, home, work, ["--profile", "scout", "doctor", "--json"])?
    assert profile.exit == 1
    let profile_view: Map[Any] = json.decode(profile.stdout)?.require()?
    let profile_failed = [row.require(Map[Any])?.get("name")?.require(Str) ?? "" for row in profile_view.get("checks")?.require(List[Any])? if row.require(Map[Any])?.get("ok")? == false]
    assert "settings" in profile_failed
  }
}

test status_reports_mcp_servers_and_awaits_trust {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    (fx_home / "settings.json").write(json.encode(omlx_settings(9))?)
    (fx_home / "mcp.json").write(json.encode({mcp: {fixture: {url: "https://mcp.example.invalid/mcp"}}})?)
    (work / ".mcp.json").write(json.encode({mcpServers: {local: {type: "http", url: "http://127.0.0.1:4321/mcp"}}})?)
    let status = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
    assert status.exit == 0, status.stderr
    let view: Map[Any] = json.decode(status.stdout)?.require()?
    assert [item.require(Str) ?? "" for item in view.get("mcp_servers")?.require(List[Any])?] == ["fixture"]
    assert view.get("mcp_awaits_trust")? == true and view.get("trusted")? == false
    let trust = run_xfx(xsh, root, modules, home, work, ["trust"])?
    assert trust.exit == 0, trust.stderr
    let trusted = run_xfx(xsh, root, modules, home, work, ["status", "--json"])?
    let trusted_view: Map[Any] = json.decode(trusted.stdout)?.require()?
    assert trusted_view.get("trusted")? == true and trusted_view.get("mcp_awaits_trust")? == false
    assert [item.require(Str) ?? "" for item in trusted_view.get("mcp_servers")?.require(List[Any])?] == ["fixture", "local"]
    let doctor = run_xfx(xsh, root, modules, home, work, ["doctor"])?
    assert doctor.exit == 0 and "ok   trust: workspace is trusted" in doctor.stdout
  }
}
