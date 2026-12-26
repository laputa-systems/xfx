use composition.trust
use fs
use json
use mcp.children

test trust_records_folder_and_preserves_other_fields {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let file = home / "hooks-trust.json"
    file.write(json.encode({version: 1, folders: [], approved: [{path: "kept", hooks_sha256: "00"}], disabled: [{workspace: "other", id: "hook"}]})?, mode: 0o600)
    assert !trust.trusted(home, f"{workspace}")
    assert trust.trust(home, f"{workspace}")?
    assert trust.trusted(home, f"{workspace}")
    assert !trust.trust(home, f"{workspace}")?
    let saved = json.decode(file.read_text()?)?.require(Map[Any])?
    assert saved.get("version")? == 1
    assert saved.get("approved")? == [{path: "kept", hooks_sha256: "00"}]
    assert saved.get("disabled")? == [{workspace: "other", id: "hook"}]
    assert saved.get("folders")? == [f"{workspace.resolve()?}"]
    assert file.metadata()?.mode.bit_and(0o777) == 0o600
    assert trust.forget(home, f"{workspace}")?
    assert !trust.forget(home, f"{workspace}")?
    assert !trust.trusted(home, f"{workspace}")
    assert json.decode(file.read_text()?)?.require(Map[Any])?.get("folders")? == []
  }
}

test trust_creates_a_private_file_when_absent {
  tempdir dir {
    let home = dir / "home"
    let workspace = dir / "workspace"
    workspace.mkdir()
    assert !trust.trusted(home, f"{workspace}")
    assert trust.read(home)? == null
    assert trust.trust(home, f"{workspace}")?
    let file = home / "hooks-trust.json"
    assert file.metadata()?.mode.bit_and(0o777) == 0o600
    let saved = json.decode(file.read_text()?)?.require(Map[Any])?
    assert saved.get("version")? == 1 and saved.get("folders")? == [f"{workspace.resolve()?}"]
    assert trust.trusted(home, f"{workspace}")
    assert !trust.trusted(home, f"{dir}")
  }
}

test trust_refuses_writable_invalid_and_linked_files {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let file = home / "hooks-trust.json"
    file.write(json.encode({version: 1, folders: [f"{workspace.resolve()?}"]})?, mode: 0o660)
    assert !trust.trusted(home, f"{workspace}")
    assert trust.read(home) is Err(_)
    assert trust.trust(home, f"{workspace}") is Err(_)
    file.write("{not json", mode: 0o600)
    assert !trust.trusted(home, f"{workspace}")
    assert trust.read(home) is Err(_)
    assert trust.trust(home, f"{workspace}") is Err(_)
    file.write(json.encode({version: 2, folders: [f"{workspace.resolve()?}"]})?, mode: 0o600)
    assert !trust.trusted(home, f"{workspace}")
    assert trust.trust(home, f"{workspace}") is Err(_)
    let target = dir / "real.json"
    target.write(json.encode({version: 1, folders: [f"{workspace.resolve()?}"]})?, mode: 0o600)
    let _ = file.remove()
    file.symlink(to: target)
    assert !trust.trusted(home, f"{workspace}")
    assert trust.read(home) is Err(_)
    assert trust.trust(home, f"{workspace}") is Err(_)
  }
}

test children_project_servers_wait_for_folder_trust {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    (workspace / ".mcp.json").write(json.encode({mcpServers: {echo: {command: "/bin/echo", args: ["hi"]}}})?)
    assert children.awaits_trust(home, f"{workspace}")
    assert children.configured(home, f"{workspace}")? == []
    (home / "mcp.json").write(json.encode({mcp: {profile: {command: "/bin/true"}}})?)
    let untrusted = children.configured(home, f"{workspace}")?
    assert [server.name for server in untrusted] == ["profile"]
    assert children.awaits_trust(home, f"{workspace}")
    assert trust.trust(home, f"{workspace}")?
    assert !children.awaits_trust(home, f"{workspace}")
    let both = children.configured(home, f"{workspace}")?
    assert [server.name for server in both] == ["profile", "echo"]
    assert both[1].command == ["/bin/echo", "hi"]
  }
}

test children_project_rejects_clashing_invalid_and_linked_config {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let file = workspace / ".mcp.json"
    (home / "mcp.json").write(json.encode({mcp: {same: {command: "/bin/true"}}})?)
    file.write(json.encode({mcpServers: {same: {command: "/bin/true"}}})?)
    assert trust.trust(home, f"{workspace}")?
    assert children.configured(home, f"{workspace}") is Err(_)
    file.write(json.encode({mcpServers: {bad: {args: ["x"]}}})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    file.write(json.encode({mcpServers: {bad: {command: "/bin/true", env: {A: "1"}}}})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    file.write(json.encode({mcpServers: []})?)
    assert children.configured(home, f"{workspace}") is Err(_)
    file.write("{not json")
    assert children.configured(home, f"{workspace}") is Err(_)
    let _ = file.remove()
    let target = dir / "elsewhere.json"
    target.write(json.encode({mcpServers: {linked: {command: "/bin/true"}}})?)
    file.symlink(to: target)
    assert children.configured(home, f"{workspace}") is Err(_)
    let _ = file.remove()
    file.mkdir()
    assert children.configured(home, f"{workspace}") is Err(_)
  }
}

test trust_cli_records_reports_and_forgets {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let main = root / "src/main.xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir dir {
    let work = dir / "work"
    work.mkdir()
    let status = cd (work) {
      run.capture --text --timeout=20s env -i HOME=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$modules $xsh $main -- trust --status
    }?
    assert status.status.ok and status.stdout.trim() == "untrusted"
    let trusted = cd (work) {
      run.capture --text --timeout=20s env -i HOME=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$modules $xsh $main -- trust
    }?
    assert trusted.status.ok and f"xfx: trusted {work.resolve()?}" in trusted.stdout
    assert (dir / ".fx/hooks-trust.json").exists() ?? false
    let again = cd (work) {
      run.capture --text --timeout=20s env -i HOME=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$modules $xsh $main -- trust --status
    }?
    assert again.status.ok and again.stdout.trim() == "trusted"
    let forgotten = cd (work) {
      run.capture --text --timeout=20s env -i HOME=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$modules $xsh $main -- trust --forget
    }?
    assert forgotten.status.ok and f"xfx: untrusted {work.resolve()?}" in forgotten.stdout
    let help = cd (work) {
      run.capture --text --timeout=20s env -i HOME=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$modules $xsh $main -- trust --help
    }?
    assert help.status.ok and "trust" in help.stdout
  }
}
