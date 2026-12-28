use bytes
use composition.hooks
use composition.trust
use fs
use json
use net
use time

proc modules_path(root: Path) -> Str {
  let base = e"XSH_MODULE_PATH" ?? ""
  assert !base.is_empty()
  f"{root}/src:{base}"
}

proc write_hooks(home: Path, workspace: Path, profile_hooks: Any, project_hooks: Any) {
  (home / "hooks.json").write(json.encode({hooks: {PreToolUse: profile_hooks}})?, mode: 0o600)
  let project = workspace / ".fx"
  project.mkdir()
  (project / "hooks.json").write(json.encode({hooks: {PreToolUse: project_hooks}})?, mode: 0o600)
}

test hooks_require_approval_and_match_tool_names {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let marker = dir / "marker.txt"
    marker.write("block-me")
    let script = dir / "deny.sh"
    script.write("#!/bin/sh\ncat >/dev/null\ngrep -q block-me \"$MARKER_FILE\" && { echo blocked >&2; exit 2; }\nexit 0\n", mode: 0o700)
    let profile = [{matcher: "shell", hooks: [{type: "command", command: f"MARKER_FILE='{marker}' '{script}'", timeout: 5}]}]
    write_hooks(home, workspace, profile, [])
    let input: Map[Any] = {action: "run", command: "echo hi"}
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "proceed"
    assert hooks.approve(home, "profile", f"{workspace}")?
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1").starts_with("deny:")
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "read_file", input, "c2") == "proceed"
    let other: Map[Any] = {path: "x"}
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "read_file", other, "c3") == "proceed"
    let alias_profile = [{matcher: "Bash", hooks: [{type: "command", command: f"MARKER_FILE='{marker}' '{script}'", timeout: 5}]}]
    write_hooks(home, workspace, alias_profile, [])
    assert hooks.approve(home, "profile", f"{workspace}")?
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c4").starts_with("deny:")
    write_hooks(home, workspace, profile, [])
    assert hooks.approve(home, "profile", f"{workspace}")?
    guard let saved_trust = trust.read(home)? else { fail "missing trust file" }
    assert saved_trust.fields.get("version")? == 1
    let trusted = saved_trust.fields.get("approved")?.require(List[Any])?
    assert trusted.len() == 1
  }
}

test hooks_honor_allow_ask_exit_codes_and_on_failure {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let mode_file = dir / "mode.txt"
    mode_file.write("allow")
    let script = dir / "decide.sh"
    script.write("#!/bin/sh\ncat >/dev/null\nmode=$(cat \"$MODE_FILE\")\ncase \"$mode\" in\n  allow) printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\"}}' ;;\n  ask) printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"confirm\"}}' ;;\n  fail) echo broken >&2; exit 1 ;;\n  silent) exit 0 ;;\nesac\n", mode: 0o700)
    let profile = [{matcher: "*", hooks: [{type: "command", command: f"MODE_FILE='{mode_file}' '{script}'", timeout: 5, on_failure: "block"}]}]
    write_hooks(home, workspace, profile, [])
    assert hooks.approve(home, "profile", f"{workspace}")?
    let input: Map[Any] = {}
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "allow"
    mode_file.write("ask")
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "ask:confirm"
    mode_file.write("fail")
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "deny:broken"
    mode_file.write("silent")
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "proceed"
  }
}

test hooks_project_layer_needs_folder_trust_and_fix_ignores_changed_or_writable_files {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let marker = dir / "marker.txt"
    marker.write("deny-me")
    let script = dir / "deny.sh"
    script.write("#!/bin/sh\ncat >/dev/null\ngrep -q deny-me \"$MARKER_FILE\" && { echo project-denied >&2; exit 2; }\nexit 0\n", mode: 0o700)
    let project = [{matcher: "shell", hooks: [{type: "command", command: f"MARKER_FILE='{marker}' '{script}'", timeout: 5}]}]
    write_hooks(home, workspace, [], project)
    let input: Map[Any] = {}
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "proceed"
    assert trust.trust(home, f"{workspace}")?
    assert hooks.approve(home, "project", f"{workspace}")? == true
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "deny:project-denied"
    let hook_file = workspace / ".fx/hooks.json"
    let original = hook_file.read_text()?
    hook_file.write(original.replace("\"timeout\":5", with: "\"timeout\":6"), mode: 0o600)
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "proceed"
    hook_file.write(original, mode: 0o600)
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "deny:project-denied"
    (home / "hooks.json").write(json.encode({hooks: {PreToolUse: [{matcher: "shell", hooks: [{type: "command", command: "exit 2"}]}]}})?, mode: 0o660)
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", input, "c1") == "deny:project-denied"
  }
}

test hooks_workspace_layer_and_disabled_entries {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let resolved = f"{workspace.resolve()?}"
    let hook_list: List[Any] = [{matcher: "shell", hooks: [{type: "command", command: "echo nope >&2; exit 2", id: "ws-hook"}]}]
    let workspace_entry: Map[Any] = {hooks: {PreToolUse: hook_list}}
    var workspaces: Map[Any] = {}
    workspaces[resolved] = workspace_entry
    let config: Map[Any] = {hooks: {PreToolUse: []}, workspaces: workspaces}
    (home / "hooks.json").write(json.encode(config)?, mode: 0o600)
    let input: Map[Any] = {}
    assert hooks.verdict(home, resolved, "ask", "s1", "shell", input, "c1") == "proceed"
    assert hooks.approve(home, "workspace", f"{workspace}")?
    assert hooks.verdict(home, resolved, "ask", "s1", "shell", input, "c1") == "deny:nope"
    assert hooks.verdict(home, f"{dir}", "ask", "s1", "shell", input, "c1") == "proceed"
    let saved = (home / "hooks-trust.json").read_text()?
    var fields = json.decode(saved)?.require(Map[Any])?
    fields["disabled"] = [{workspace: resolved, id: "ws-hook"}]
    (home / "hooks-trust.json").write(json.encode(fields)?, mode: 0o600)
    assert hooks.verdict(home, resolved, "ask", "s1", "shell", input, "c1") == "proceed"
  }
}

test hooks_scrub_broker_key_from_hook_environment {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let out = dir / "env.txt"
    let ran = dir / "ran.txt"
    let profile = [{matcher: "*", hooks: [{type: "command", command: f"touch '{ran}'; printenv XFX_BROKER_KEY > '{out}'; exit 0", timeout: 5}]}]
    write_hooks(home, workspace, profile, [])
    assert hooks.approve(home, "profile", f"{workspace}")?
    let verdict = env ({XFX_BROKER_KEY: "canary-broker-key"}) { hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", {}, "c1") } ?? { |_| fail "hook verdict failed" }
    assert verdict == "proceed"
    assert (ran.exists() ?? false) == true
    let text = out.read_text()?
    assert text.is_empty()
  }
}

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

test hooks_deny_tool_call_end_to_end {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      let home = dir / "home"
      home.mkdir()
      let guard_script = dir / "guard.sh"
      guard_script.write("#!/bin/sh\npayload=$(cat)\ncase \"$payload\" in *forbidden*) echo 'command forbidden' >&2; exit 2 ;; esac\nexit 0\n", mode: 0o700)
      let fx_home = home / ".fx"
      fx_home.mkdir()
      let profile = [{matcher: "shell", hooks: [{type: "command", command: f"'{guard_script}'", timeout: 5}]}]
      (fx_home / "hooks.json").write(json.encode({hooks: {PreToolUse: profile}})?, mode: 0o600)
      assert hooks.approve(fx_home, "profile", f"{work}")?
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let settings = {permission: {read: "allow", shell: "allow", "*": "deny"}, tools: ["shell"], provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let blocked_call: Map[Any] = {index: 0, id: "call-b", type: "function", function: {name: "shell", arguments: "{\"action\":\"run\",\"command\":\"touch blocked-marker forbidden\"}"}}
      let allowed_call: Map[Any] = {index: 0, id: "call-a", type: "function", function: {name: "shell", arguments: "{\"action\":\"run\",\"command\":\"touch allowed-marker\"}"}}
      let first = sse([{id: "c1", model: "local-model", choices: [{index: 0, delta: {tool_calls: [blocked_call]}, finish_reason: null}]}, {id: "c1", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}])
      let second = sse([{id: "c2", model: "local-model", choices: [{index: 0, delta: {tool_calls: [allowed_call]}, finish_reason: null}]}, {id: "c2", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}])
      let third = sse([{id: "c3", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "done"}, finish_reason: null}]}, {id: "c3", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]}, {id: "c3", model: "local-model", choices: [], usage: {prompt_tokens: 5, completion_tokens: 1, total_tokens: 6}}])
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in [first, second, third] {
            let conn = listener.accept(timeout: 25s)?
            let body = read_body(conn)?
            let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
            let _ = conn.send(bytes.from_text(payload))
            let _ = conn.close()
            yield body
            }
          }
          json.encode({bodies})?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider omlx --model local-model --effort low --no-save --json -- 'do it'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      assert !((work / "blocked-marker").exists() ?? { |_| false })
      assert (work / "allowed-marker").exists() ?? { |_| false }
      let receipt = json.decode(jobs[1])?.require(Map[Any])?
      assert receipt.get("output")? == "done"
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 3
      let second_body = bodies[1].require(Str)?
      assert "command forbidden" in second_body or "tool_permission_denied" in second_body
      let third_body = bodies[2].require(Str)?
      assert "allowed-marker" in third_body
      let tool_calls = receipt.get("tool_calls")?.require(List[Any])?
      assert tool_calls.len() == 2
    }
  }
}

test later_hook_events_parse_run_and_block {
  tempdir dir {
    let home = dir / "home"
    home.mkdir()
    let workspace = dir / "workspace"
    workspace.mkdir()
    let trace = dir / "trace.txt"
    let script = dir / "record.sh"
    script.write("#!/bin/sh\nbody=$(cat)\nprintf '%s|%s\\n' \"$EVENT_NAME\" \"$body\" >> \"$TRACE_FILE\"\nif [ \"$EVENT_NAME\" = 'UserPromptSubmit' ] && echo \"$body\" | grep -q BLOCK-PROMPT; then echo 'say please' >&2; exit 2; fi\nif [ \"$EVENT_NAME\" = 'PostToolUse' ] && echo \"$body\" | grep -q 'bad-output'; then echo 'fix the output' >&2; exit 2; fi\nexit 0\n", mode: 0o700)
    # Each event has its own hook command that names the event in the environment of the handler.
    let config: Map[Any] = {[event]: [{matcher: "*", hooks: [{type: "command", command: f"TRACE_FILE='{trace}' EVENT_NAME={event} '{script}'", timeout: 5}]}] for event in ["PreToolUse", "PostToolUse", "UserPromptSubmit", "SessionStart", "Stop"]}
    (home / "hooks.json").write(json.encode({hooks: config})?, mode: 0o600)
    assert hooks.approve(home, "profile", f"{workspace}")?
    # SessionStart ignores a block.
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "SessionStart", {source: "startup"}).block == ""
    # UserPromptSubmit blocks on exit 2 with the stderr reason.
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "UserPromptSubmit", {prompt: "hello"}).block == ""
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "UserPromptSubmit", {prompt: "BLOCK-PROMPT"}).block == "say please"
    # PostToolUse blocks with the reason and does not touch PreToolUse decisions.
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "PostToolUse", {tool_name: "shell", tool_input: {command: "x"}, tool_use_id: "c1", tool_response: {text: "bad-output", success: true}}).block == "fix the output"
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "PostToolUse", {tool_name: "shell", tool_input: {command: "x"}, tool_use_id: "c1", tool_response: {text: "good", success: true}}).block == ""
    # Stop runs and its JSON block decision is honored.
    let stopper = dir / "stop.sh"
    stopper.write("#!/bin/sh\ncat >/dev/null\nprintf '{\"decision\":\"block\",\"reason\":\"keep going\"}'\nexit 0\n", mode: 0o700)
    let with_stop: Map[Any] = {Stop: [{hooks: [{type: "command", command: f"'{stopper}'", timeout: 5}]}]}
    (home / "hooks.json").write(json.encode({hooks: with_stop})?, mode: 0o600)
    assert hooks.approve(home, "profile", f"{workspace}")?
    assert hooks.run_event(home, f"{workspace}", "ask", "s1", "Stop", {stop_hook_active: false, last_assistant_message: "done"}).block == "keep going"
    # hookSpecificOutput.additionalContext is the context the hook adds, for every event after PreToolUse.
    let talker = dir / "talk.sh"
    talker.write("#!/bin/sh\nbody=$(cat)\nprintf '{\"hookSpecificOutput\":{\"additionalContext\":\"note for %s\"}}' \"$EVENT_NAME\"\n", mode: 0o700)
    for event in ["SessionStart", "UserPromptSubmit", "PostToolUse", "Stop"] {
      let only: Map[Any] = {[event]: [{hooks: [{type: "command", command: f"EVENT_NAME={event} '{talker}'", timeout: 5}]}]}
      (home / "hooks.json").write(json.encode({hooks: only})?, mode: 0o600)
      assert hooks.approve(home, "profile", f"{workspace}")?
      let fields: Map[Any] = {tool_name: "shell", prompt: "hi", source: "startup"}
      let got = hooks.run_event(home, f"{workspace}", "ask", "s1", event, fields)
      assert got.block == "" and got.context == f"note for {event}", f"{event}: block={got.block} context={got.context}"
    }
    # The trace shows the event names and the fields the hooks received.
    let lines = (trace.read_text() ?? "").lines()
    assert lines.len() >= 5
    let joined = lines.join("\n")
    assert "SessionStart" in joined and "UserPromptSubmit" in joined and "PostToolUse" in joined
    assert "\"hook_event_name\":\"UserPromptSubmit\"" in joined and "\"prompt\":\"BLOCK-PROMPT\"" in joined
    assert "\"tool_response\":" in joined and "\"tool_name\":\"shell\"" in joined, "PostToolUse input missing tool fields"
    # PreToolUse still decides through verdict, unaffected by the other events.
    assert hooks.verdict(home, f"{workspace}", "ask", "s1", "shell", {command: "x"}, "c1") == "proceed"
  }
}

test stop_hook_receives_turn_usage_and_continues_once {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      let home = dir / "home"
      home.mkdir()
      let fx_home = home / ".fx"
      fx_home.mkdir()
      let trace = dir / "stop-trace.jsonl"
      let stop_script = dir / "stop.sh"
      stop_script.write("#!/bin/sh\nbody=$(cat)\nprintf '%s\\n' \"$body\" >> \"$TRACE\"\nlines=$(wc -l < \"$TRACE\")\nif [ \"$lines\" -eq 1 ]; then printf '%s' '{\"decision\":\"block\",\"reason\":\"continue with the goal: check tests\"}'; fi\nexit 0\n", mode: 0o700)
      let stop_hooks = [{hooks: [{type: "command", command: f"TRACE='{trace}' '{stop_script}'", timeout: 5}]}]
      (fx_home / "hooks.json").write(json.encode({hooks: {Stop: stop_hooks}})?, mode: 0o600)
      assert hooks.approve(fx_home, "profile", f"{work}")?
      let listener = net.listen("127.0.0.1", 0)?
      let settings = {permission: {"*": "deny", read: "allow"}, tools: ["read_file"], provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let first = sse([
        {id: "c1", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "first answer"}, finish_reason: null}]},
        {id: "c1", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
        {id: "c1", model: "local-model", choices: [], usage: {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15}},
      ])
      let second = sse([
        {id: "c2", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "final answer"}, finish_reason: null}]},
        {id: "c2", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
        {id: "c2", model: "local-model", choices: [], usage: {prompt_tokens: 20, completion_tokens: 5, total_tokens: 25}},
      ])
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in [first, second] {
              let conn = listener.accept(timeout: 25s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies})?
        } else {
          let command = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{home}/.fx' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider omlx --model local-model --effort low --no-save --json -- 'do it'"
          let result = run.capture --text --timeout=90s sh -c $command
          let finished = result?
          assert finished.status.ok, finished.stderr
          finished.stdout
        }
      }
      let _ = listener.close()
      let receipt = json.decode(jobs[1])?.require(Map[Any])?
      assert receipt.get("output")? == "final answer"
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 2
      assert "[Stop hook: continue with the goal: check tests]" in bodies[1].require(Str)?
      let lines = (trace.read_text() ?? "").trim().lines()
      assert lines.len() == 2, f"stop hooks ran {lines.len()} times"
      let first_input = json.decode(lines[0])?.require(Map[Any])?
      assert first_input.get("hook_event_name")? == "Stop"
      assert first_input.get("stop_hook_active")? == false
      let first_usage = first_input.get("usage")?.require(Map[Any])?
      assert first_usage.get("input_tokens")? == 12 and first_usage.get("output_tokens")? == 3 and first_usage.get("total_tokens")? == 15
      let second_input = json.decode(lines[1])?.require(Map[Any])?
      assert second_input.get("stop_hook_active")? == true
      let second_usage = second_input.get("usage")?.require(Map[Any])?
      assert second_usage.get("input_tokens")? == 32 and second_usage.get("output_tokens")? == 8 and second_usage.get("total_tokens")? == 40
    }
  }
}

test stop_hook_continuation_persists_a_saved_session {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = fs.cwd()?.resolve()?
  let modules = modules_path(root)
  tempdir dir {
    cd (dir) {
      let work = dir / "work"
      work.mkdir()
      let home = dir / "home"
      home.mkdir()
      let fx_home = home / ".fx"
      fx_home.mkdir()
      let trace = dir / "stop-trace.jsonl"
      let stop_script = dir / "stop.sh"
      stop_script.write("#!/bin/sh\nbody=\$(cat)\nprintf '%s\\n' \"\$body\" >> \"\$TRACE\"\nlines=\$(wc -l < \"\$TRACE\")\nif [ \"\$lines\" -eq 1 ]; then printf '%s' '{\"decision\":\"block\",\"reason\":\"continue with the goal: check tests\"}'; fi\nexit 0\n", mode: 0o700)
      let stop_hooks = [{hooks: [{type: "command", command: f"TRACE='{trace}' '{stop_script}'", timeout: 5}]}]
      (fx_home / "hooks.json").write(json.encode({hooks: {Stop: stop_hooks}})?, mode: 0o600)
      assert hooks.approve(fx_home, "profile", f"{work}")?
      let listener = net.listen("127.0.0.1", 0)?
      let settings = {permission: {"*": "deny", read: "allow"}, tools: ["read_file"], provider: "omlx", models: {omlx: "local-model"}, providers: {omlx: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{listener.port}/v1", auth: {type: "none"}}}}
      (fx_home / "settings.json").write(json.encode(settings)?)
      let first = sse([
        {id: "c1", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "first answer"}, finish_reason: null}]},
        {id: "c1", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
        {id: "c1", model: "local-model", choices: [], usage: {prompt_tokens: 12, completion_tokens: 3, total_tokens: 15}},
      ])
      let second = sse([
        {id: "c2", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "final answer"}, finish_reason: null}]},
        {id: "c2", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
        {id: "c2", model: "local-model", choices: [], usage: {prompt_tokens: 20, completion_tokens: 5, total_tokens: 25}},
      ])
      let third = sse([
        {id: "c3", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "second turn"}, finish_reason: null}]},
        {id: "c3", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
        {id: "c3", model: "local-model", choices: [], usage: {prompt_tokens: 30, completion_tokens: 4, total_tokens: 34}},
      ])
      let prefix = f"cd '{work}' && env -i HOME='{home}' FX_HOME='{fx_home}' TMPDIR='{home}' PATH='/usr/bin:/bin:/usr/sbin:/sbin' XSH_PREPARED_CACHE=off XSH_MODULE_PATH='{modules}' '{xsh}' '{root}/src/main.xsh' ask --provider omlx --model local-model --effort low --json"
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = collect {
            for payload in [first, second, third] {
              let conn = listener.accept(timeout: 25s)?
              let body = read_body(conn)?
              let _ = conn.send(bytes.from_text("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"))
              let _ = conn.send(bytes.from_text(payload))
              let _ = conn.close()
              yield body
            }
          }
          json.encode({bodies})?
        } else {
          let command_one = f"{prefix} -- 'do it'"
          let result_one = run.capture --text --timeout=90s sh -c $command_one
          let finished_one = result_one?
          assert finished_one.status.ok, finished_one.stderr
          let first_receipt = json.decode(finished_one.stdout)?.require(Map[Any])?
          let session_id = first_receipt.get("session_id")?.require(Str)?
          let command_two = f"{prefix} --resume {session_id} -- 'second prompt'"
          let result_two = run.capture --text --timeout=90s sh -c $command_two
          let finished_two = result_two?
          assert finished_two.status.ok, finished_two.stderr
          let second_receipt = json.decode(finished_two.stdout)?.require(Map[Any])?
          json.encode({first: first_receipt, second: second_receipt})?
        }
      }
      let _ = listener.close()
      let client = json.decode(jobs[1])?.require(Map[Any])?
      let first_receipt = client.get("first")?.require(Map[Any])?
      assert first_receipt.get("output")? == "final answer"
      let first_usage = first_receipt.get("usage")?.require(Map[Any])?
      assert first_usage.get("input_tokens")? == 32 and first_usage.get("output_tokens")? == 8
      let second_receipt = client.get("second")?.require(Map[Any])?
      assert second_receipt.get("output")? == "second turn"
      let session_id = first_receipt.get("session_id")?.require(Str)?
      assert session_id == second_receipt.get("session_id")?.require(Str)?
      let upstream = json.decode(jobs[0])?.require(Map[Any])?
      let bodies = upstream.get("bodies")?.require(List[Any])?
      assert bodies.len() == 3
      let second_body = bodies[1].require(Str)?
      assert "[Stop hook: continue with the goal: check tests]" in second_body and "first answer" in second_body
      let third_body = bodies[2].require(Str)?
      assert "final answer" in third_body and "[Stop hook: continue with the goal: check tests]" in third_body
      let log_path = fx_home / f"sessions/v2/{session_id}/log.jsonl"
      let log_text = log_path.read_text()?
      let kinds = collect {
        for line in log_text.trim().lines() {
          let record = json.decode(line)?.require(Map[Any])?
          yield record.get("kind")?.require(Str)?
        }
      }
      assert kinds == ["session_created", "turn_pending", "effect_pending", "turn_pending", "turn_committed", "turn_pending", "turn_committed"]
      assert "final answer" in log_text and "[Stop hook: continue with the goal: check tests]" in log_text
      let trace_lines = (trace.read_text() ?? "").trim().lines()
      assert trace_lines.len() == 3
    }
  }
}
