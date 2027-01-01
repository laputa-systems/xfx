use fs
use json
use permission.mode as pmode
use permission.rules as permission
use session.checkpoint
use session.observe
use session.store
use turn.step

proc config_for(workspace: Str) -> step.Config {
  let policy: Map[Any] = {read: "allow", "*": "deny"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  step.Config(session: "11111111111111111111111111111111", workspace:, provider: "omlx", route: "local",
    url: "http://127.0.0.1:1/v1", model: "local-model", effort: "low", timeout_ms: 10000, steps: 4, interactive: true, system: "",
    tools: ["read_file"], policy:, permission_mode: pmode.Ask, rules:, extra_tools: [])
}

test observe_legacy_log_projects_entries_calls_and_provenance {
  tempdir dir {
    let id = "11111111111111111111111111111111"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    let first: List[Any] = [
      {role: "user", content: "read note"},
      {role: "assistant", content: "", tool_calls: [{id: "call-1", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]},
      {role: "tool", tool_call_id: "call-1", content: "note body"},
      {role: "assistant", content: "done"},
    ]
    store.pending(s, [first[0]])
    store.finish(s, first)
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    assert doc.get("schema")? == "session.observe/v1" and doc.get("version")? == 1
    let session = doc.get("session")?.require(Map[Any])?
    assert session.get("id")? == id and session.get("provenance")? == "legacy"
    assert session.get("store_root")? == f"{dir.resolve()?}"
    let ws = session.get("workspace")?.require(Map[Any])?
    assert ws.get("cwd")? == workspace and ws.get("worktree")? == null
    let created = session.get("created_at")?.require(Int)?
    assert created > 1000000000000
    let lineage = session.get("lineage")?.require(Map[Any])?
    assert lineage.get("parent_id")? == null and lineage.get("resumed_from")? == null
    let producer = session.get("producer")?.require(Map[Any])?
    assert producer.get("harness")? == "xfx" and producer.get("version")? == "0.0.21"
    let entries = doc.get("entries")?.require(List[Any])?
    assert [e.require(Map[Any])?.get("kind")? for e in entries].len() == 4
    assert entries[0].require(Map[Any])?.get("role")? == "user"
    assert entries[0].require(Map[Any])?.get("text")? == "read note"
    assert entries[0].require(Map[Any])?.get("committed")? == true
    let calls = doc.get("tool_calls")?.require(List[Any])?
    assert calls.len() == 1
    let call = calls[0].require(Map[Any])?
    assert call.get("call_id")? == "call-1" and call.get("tool")? == "read_file"
    assert call.get("result_text")? == "note body" and call.get("result_status")? == null
    assert call.get("arguments_digest")? != null and call.get("result_digest")? != null
    assert doc.get("usage")?.require(List[Any])?.is_empty()
    assert doc.get("skills")?.require(List[Any])?.is_empty()
    assert doc.get("lifecycle")?.require(List[Any])?.is_empty()
    assert doc.get("xd")?.require(List[Any])?.is_empty()
  }
}

test observe_legacy_pending_turn_is_uncommitted_and_interrupted {
  tempdir dir {
    let id = "22222222222222222222222222222222"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(s, [{role: "user", content: "first"}])
    store.finish(s, [{role: "user", content: "first"}, {role: "assistant", content: "reply"}])
    store.pending(s, [{role: "user", content: "first"}, {role: "assistant", content: "reply"}, {role: "user", content: "second"}])
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    let uncommitted = [e for e in entries if e.require(Map[Any])?.get("committed")? == false]
    assert uncommitted.len() == 1
    assert uncommitted[0].require(Map[Any])?.get("text")? == "second"
    let lifecycle = doc.get("lifecycle")?.require(List[Any])?
    assert lifecycle.len() == 1 and lifecycle[0].require(Map[Any])?.get("kind")? == "interrupted"
  }
}

test observe_compact_store_reports_usage_pending_and_restored_statuses {
  tempdir dir {
    let id = "33333333333333333333333333333333"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let cfg = config_for(workspace)
    checkpoint.create(dir, id, cfg)
    var state = step.begin(cfg, [], "read note")?
    state = {...state, messages: [{role: "user", content: "read note"}], inputs: 12, outputs: 3}
    state = step.finish(state, .EndTurn, "done")
    state = {...state, messages: [@state.messages, {role: "assistant", content: "done"}]}
    let _ = checkpoint.commit(dir, id, state)?
    (dir / f"sessions/v2/{id}/outcome.json").write(json.encode({v: 1, session: id, outcome: {stop: "end_turn", text: "done", inputs: 12, outputs: 3, calls: [], steps: 1, session: id}})?)
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let session = doc.get("session")?.require(Map[Any])?
    assert session.get("provenance")? == "xfx" and session.get("id")? == id
    let updated = session.get("updated_at")?.require(Int)?
    assert updated > 1000000000000
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 1
    let row = usage[0].require(Map[Any])?
    assert row.get("model")? == "local-model" and row.get("effort")? == "low"
    assert row.get("input_tokens")? == 12 and row.get("output_tokens")? == 3
    assert row.get("cache_read_tokens")? == null and row.get("cache_epoch")? == null and row.get("prefix_hash")? == null
    assert row.get("purpose")? == "primary" and row.get("status")? == "completed"
    assert "cache_read_tokens" in row.get("unknown")?.require(List[Any])?
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 2
    assert entries[0].require(Map[Any])?.get("committed")? == true
    assert entries[1].require(Map[Any])?.get("text")? == "done"
    assert doc.get("lifecycle")?.require(List[Any])?.is_empty()
  }
}

test observe_compact_pending_effect_is_interrupted_with_call_status {
  tempdir dir {
    let id = "44444444444444444444444444444444"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let cfg = config_for(workspace)
    checkpoint.create(dir, id, cfg)
    let opened = checkpoint.load(dir, id, false)?
    var state = step.begin(cfg, opened.committed, "read note")?
    state = {...state, phase: .NeedTool, pending: [step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")],
      messages: [{role: "user", content: "read note"}, {role: "assistant", content: "", tool_calls: [{id: "call-1", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]}],
      calls: [], inflight: "tool:call-1"}
    let _ = checkpoint.save(dir, id, state, "effect_pending")?
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let lifecycle = doc.get("lifecycle")?.require(List[Any])?
    assert lifecycle.len() == 1 and lifecycle[0].require(Map[Any])?.get("kind")? == "interrupted"
    let calls = doc.get("tool_calls")?.require(List[Any])?
    assert calls.len() == 1 and calls[0].require(Map[Any])?.get("call_id")? == "call-1"
    assert calls[0].require(Map[Any])?.get("result_status")? == null and calls[0].require(Map[Any])?.get("committed")? == false
    let entries = doc.get("entries")?.require(List[Any])?
    let uncommitted = [e for e in entries if e.require(Map[Any])?.get("committed")? == false]
    assert !uncommitted.is_empty()
    let usage = doc.get("usage")?.require(List[Any])?
    if !usage.is_empty() { assert usage[0].require(Map[Any])?.get("purpose")? == "interrupted" }
  }
}

test observe_bounds_large_text_and_keeps_digest {
  tempdir dir {
    let id = "55555555555555555555555555555555"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let long = "x".repeat(6000)?
    let s = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(s, [{role: "user", content: "go"}])
    store.finish(s, [{role: "user", content: "go"}, {role: "assistant", content: long}])
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    let big = entries[-1].require(Map[Any])?
    assert big.get("truncated")? == true
    let text = big.get("text")?.require(Str)?
    assert text.count_chars() == 4096
    assert big.get("text_digest")? != null
  }
}

test observe_latest_and_unknown_session {
  tempdir dir {
    assert observe.latest(dir)? == null
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let one = "66666666666666666666666666666666"
    let two = "77777777777777777777777777777777"
    let s = store.begin(dir, workspace, one, "fixture", "loopback-model", false)?
    store.pending(s, [{role: "user", content: "one"}])
    store.finish(s, [{role: "user", content: "one"}])
    time.sleep(5ms)
    let t = store.begin(dir, workspace, two, "fixture", "loopback-model", false)?
    store.pending(t, [{role: "user", content: "two"}])
    store.finish(t, [{role: "user", content: "two"}])
    assert observe.latest(dir)? == two
    assert observe.observe_session(dir, "88888888888888888888888888888888", null)? == null
    let ids = observe.sessions(dir)?
    assert ids == [one, two]
  }
}

test observe_cli_renders_document_and_rejects_unknown_session {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let main = root / "src/main.xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir dir {
    let id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(s, [{role: "user", content: "go"}])
    store.finish(s, [{role: "user", content: "go"}, {role: "assistant", content: "ok"}])
    let env_prefix = f"HOME='{dir}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XFX_STATE_HOME='{dir}' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
    let run_one = f"env -i {env_prefix} '{xsh}' '{main}' "
    let first_command = run_one + f"observe --json --session {id}"
    let ok = run.capture --text --timeout=30s sh -c $first_command
    let found = ok?
    assert found.status.ok, found.stderr
    let doc = json.decode(found.stdout)?.require(Map[Any])?
    assert doc.get("schema")? == "session.observe/v1" and doc.get("version")? == 1
    assert doc.get("session")?.require(Map[Any])?.get("id")? == id
    assert doc.get("session")?.require(Map[Any])?.get("provenance")? == "legacy"
    assert doc.get("entries")?.require(List[Any])?.len() == 2
    let missing_command = run_one + "observe --json --session bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let missing = run.capture --text --timeout=30s sh -c $missing_command
    let none = missing?
    assert !none.status.ok and "session not found" in none.stderr
    let help_command = run_one + "observe --help"
    let help = run.capture --text --timeout=30s sh -c $help_command
    let helped = help?
    assert helped.status.ok and "observe" in helped.stdout
  }
}

test observe_cli_embeds_xd_elements_from_xd_dir {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let main = root / "src/main.xsh"
  let modules = if let Ok(value) = e"XSH_MODULE_PATH" { value } else { "" }
  assert !modules.is_empty()
  tempdir dir {
    let id = "cccccccccccccccccccccccccccccccc"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(s, [{role: "user", content: "go"}])
    store.finish(s, [{role: "user", content: "go"}])
    let xd = dir / "xd"
    xd.mkdir()
    let element: Any = {task_id: "turn", kind: "xfx.turn", version: 1, phase: "sleeping", verdict: null, wake_reason: null,
      waiting: {signals: ["permit-abc"], children: [], deadline: null, parked: true},
      recovery: {attempts: 1, restarts: 0, generation: 1, fence: 1},
      effects: [{key: "k", operation: "provider.submit", state: "unknown", note: null, resolution: null}],
      revision: 3, checkpoint_digest: null}
    let script_text = r"""if args[0] == "observe" {
  print (e"XFX_FAKE_XD_ELEMENT"?)
}
"""
    (xd / "xd.xsh").write(script_text)
    let env_prefix = f"HOME='{dir}' TMPDIR='{dir}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XFX_STATE_HOME='{dir}' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}'"
    let with_xd_command = f"env -i {env_prefix} XFX_XD_DIR='{xd}' XFX_FAKE_XD_ELEMENT='{json.encode(element)?}' '{xsh}' '{main}' observe --json --session {id} --xd-store interactive"
    let with_xd = run.capture --text --timeout=30s sh -c $with_xd_command
    let embedded = with_xd?
    assert embedded.status.ok, embedded.stderr
    let doc = json.decode(embedded.stdout)?.require(Map[Any])?
    assert doc.get("xd_error")? == null
    let items = doc.get("xd")?.require(List[Any])?
    assert items.len() == 1 and items[0].require(Map[Any])?.get("task_id")? == "turn"
    let without_command = f"env -i {env_prefix} '{xsh}' '{main}' observe --json --session {id} --xd-store interactive"
    let without = run.capture --text --timeout=30s sh -c $without_command
    let bare = without?
    assert bare.status.ok, bare.stderr
    let plain = json.decode(bare.stdout)?.require(Map[Any])?
    assert plain.get("xd")?.require(List[Any])?.is_empty()
    assert plain.get("xd_error")? != null
  }
}
