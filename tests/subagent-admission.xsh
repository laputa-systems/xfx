##! Scoped worktree admission: linked worktree and branch, writable-path scope, shell detection,
##! lease hold and release, attempt limit, resume and strict argument validation.

use bytes
use composition.child as child_actions
use composition.subagent as child_tool
use config.identity
use fs
use hash
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use session.admission
use session.child
use session.store
use time
use turn.runtime

type ToolCall = {id: Str, name: Str, arguments: Str}
type Side = {job: Str, bodies: List[Str]}

proc read_request(peer: TcpConnection) -> Result[Str, Error] {
  var raw = b""
  while net.parse_request_head(raw)? == null {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    raw = bytes.concat([raw, part])
  }
  guard let head = net.parse_request_head(raw)? else { fail "missing request" }
  let sizes = [h.value as Int for h in head.headers if h.name.lower() == "content-length"]
  var body = raw[head.consumed..]
  while body.len() < sizes[0] {
    let part = peer.recv(8192)?
    assert !part.is_empty()
    body = bytes.concat([body, part])
  }
  body.utf8()
}

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc text_sse(text: Str, model: Str, inputs = 9, outputs = 3) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: model, choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: model, choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: model, choices: [], usage: {prompt_tokens: inputs, completion_tokens: outputs, total_tokens: inputs + outputs}},
  ])
}

proc tool_sse(calls: List[ToolCall], model: Str) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for index in range(calls.len()) {
      let call = calls[index]
      let entry = {index: index, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: model, choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let finish: Any = {id: "chat-tool", model: model, choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield finish
    let usage: Any = {id: "chat-tool", model: model, choices: [], usage: {prompt_tokens: 8, completion_tokens: 2, total_tokens: 10}}
    yield usage
  }
  sse(rows)
}

proc answer(peer: TcpConnection, response: Str) {
  let _ = peer.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  let _ = peer.send(bytes.from_text(response))
  let _ = peer.close()
}

proc parsed(body: Str) -> Result[Map[Any], Error] {
  json.decode(body)?.require()?
}

proc messages(body: Str) -> Result[List[Any], Error] {
  parsed(body)?.get("messages")?.require()?
}

proc model_of(body: Str) -> Result[Str, Error] {
  parsed(body)?.get("model")?.require()?
}

proc texts(body: Str) -> Result[List[Str], Error] {
  let rows = messages(body)?
  collect {
    for row in rows {
      let fields = row.require(Map[Any])?
      if let Ok(value) = (fields.get("content") ?? null).require(Str) { yield value }
    }
  }
}

proc last_tool_text(body: Str) -> Result[Str, Error] {
  let rows = messages(body)?
  let tail = rows[-1].require(Map[Any])?
  assert tail.get("role")? == "tool", "expected a tool result message"
  tail.get("content")?.require(Str)?
}

proc last_tool_json(body: Str) -> Result[Map[Any], Error] {
  json.decode(last_tool_text(body)?)?.require()?
}

proc system_text(body: Str) -> Result[Str, Error] {
  let rows = messages(body)?
  let head = rows[0].require(Map[Any])?
  assert head.get("role")? == "system", "expected a system message"
  head.get("content")?.require(Str)?
}

proc next_conn(listener: TcpListener, deadline: Int) -> Result[TcpConnection, Error] {
  loop {
    let now = time.monotonic() ?? 0
    fail "provider timed out" if now >= deadline
    match listener.accept(timeout: 100ms) {
      Ok(conn) => return Ok(conn)
      Err(problem) => {
        continue when problem is Timeout
        return Err(problem)
      }
    }
  }
}

proc git_run(dir: Path, args: List[Str]) -> Result[Str, Error] {
  let plan = process.command_argv("/usr/bin/git", ["git", "-C", f"{dir}", "-c", "user.email=test@example.invalid", "-c", "user.name=Test", @args], stdin: p"/dev/null")
  let captured = process.capture(plan, max_output: 1048576)?
  let out = captured.stdout.decode_lossy().trim()
  if !captured.status.exited() or (captured.status.exit_code() ?? 1) != 0 {
    let label = args.join(" ")
    let detail = captured.stderr.decode_lossy()
    fail f"git {label} failed: {detail}"
  }
  Ok(out)
}

proc make_repo(dir: Path) -> Result[Str, Error] {
  dir.mkdir()
  let _ = git_run(dir, ["init", "-q", "-b", "main"])?
  (dir / "README.md").write("readme\n")
  (dir / "src").mkdir()
  (dir / "src" / "app.txt").write("app\n")
  (dir / "src" / "other.txt").write("other\n")
  (dir / "outside.txt").write("outside\n")
  let _ = git_run(dir, ["add", "."])?
  let _ = git_run(dir, ["commit", "-q", "-m", "init"])?
  git_run(dir, ["rev-parse", "HEAD"])
}

proc parent_ask(fx: Path, workspace: Str, port: Int, session: Str, prompt: Str) -> Result[identity.Ask, Error] {
  let policy: Map[Any] = {"*": "deny", read: "allow", edit: "allow", shell: "allow", subagent: "allow"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  fx.mkdir()
  if !((fx / f"sessions/v2/{session}/log.jsonl").exists() ?? false) {
    let _ = store.begin(fx, workspace, session, "omlx", "local-model", false)?
  }
  Ok(identity.Ask(
    home: fx, provider: "omlx", route: identity.route_of_name("local")?, url: f"http://127.0.0.1:{port}/v1",
    model: "local-model", effort: identity.effort_of("low")?, prompt:, mode: .Json, resume: session, save: true,
    steps: 20, timeout: 60s, timeout_ms: 60000, rules:, policy:, permission_mode: pmode.Ask, workspace:,
    mcp_limit: 0, system: "parent system", tools: ["read_file", "write_file", "edit_file", "shell", "subagent"], auth_path: null,
    subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 8, timeout_ms: 30000),
  ))
}

proc drive_turn(fx: Path, workspace: Str, port: Int, session: Str, control: Path, prompt: Str) -> Result[Str, Error] {
  let ask = parent_ask(fx, workspace, port, session, prompt)?
  let settled = runtime.session_turn(ask, runtime.cli_hooks(), [], control, null)?
  Ok(settled.text)
}

proc children_of(fx: Path, workspace: Str, parent: Str) -> Result[List[child.ChildEntry], Error] {
  child.list_workspace(fx, workspace, parent)
}

proc wait_terminal(fx: Path, workspace: Str, parent: Str, id: Str, ms: Int) -> Result[child.ChildRecord, Error] {
  let deadline = (time.monotonic() ?? 0) + ms * 1000000
  loop {
    let rec = child.status(fx, id, parent, workspace)?
    return Ok(rec) if child.is_terminal(rec.state)
    fail f"child did not settle (state {rec.state})" if (time.monotonic() ?? 0) >= deadline
    time.sleep(25ms)
  }
}

proc real_text(tree: Path) -> Str {
  match tree.resolve() {
    Ok(found) => found.display()
    Err(_) => tree.display()
  }
}

proc lease_for(tree: Path) -> Result[Str, Error] {
  let real = real_text(tree)
  Ok(f"w_{hash.sha256(bytes.from_text(real)).hex()[..48]}")
}

proc start_call(call_id: Str, prompt: Str, admission_value: Map[Any], session = "") -> ToolCall {
  var args: Map[Any] = {action: "start", prompt: prompt, admission: admission_value}
  if !session.is_empty() { args["session"] = session }
  ToolCall(id: call_id, name: "subagent", arguments: json.encode(args) ?? "{}")
}

test subagent_admission_creates_worktree_and_child_works_inside_it {
  tempdir home {
    let repo = home / "work"
    let base = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: ["src/"], acceptance_proof: "src/app.txt is updated", stop_on: "scope expansion; new dependency", attempt_limit: 1}
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var admitted_prompt = false
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 2 and child_count >= 2
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            let sys = system_text(body)?
            if sys.find("[Worktree admission]") != null and sys.find("Acceptance proof: src/app.txt is updated") != null and sys.find("Stop on: scope expansion; new dependency") != null and sys.find("parent system") != null {
              admitted_prompt = true
            }
            if child_count == 1 {
              let args = json.encode({path: "src/app.txt", content: "updated\n"})?
              answer(conn, tool_sse([ToolCall(id: "w1", name: "write_file", arguments: args)], "child-model")?)
            } else {
              let wrote = last_tool_text(body)?
              assert wrote.starts_with("wrote src/app.txt"), wrote
              answer(conn, text_sse("child done", "child-model")?)
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            answer(conn, tool_sse([start_call("call-start", "update app", admitted)], "local-model")?)
          } else {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running" and started.get("attempts")? == 1, json.encode(started)?
            answer(conn, text_sse("started", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{admitted_prompt}"]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "admit a child")?
        assert first == "started"
        {job: "drive", bodies: [first]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert driver.bodies == ["started"]
    assert listener_out.bodies == ["true"]
    let entries = children_of(fx, f"{repo}", parent_id)?
    assert entries.len() == 1
    let child_id = entries[0].id
    let final = wait_terminal(fx, f"{repo}", parent_id, child_id, 15000)?
    assert final.state == child.STATE_COMPLETED, f"child ended {final.state}: {final.error ?? ""}"
    if let kept = final.result {
      assert kept.text == "child done", kept.text
    } else {
      fail "missing child result"
    }
    let short = child_id[..12]
    let tree = f"{repo}/.work/wt/child-{short}"
    assert (final.worktree ?? "") == tree
    assert (final.branch ?? "") == f"child/{short}"
    assert (final.base_revision ?? "") == base
    assert final.writable_paths == ["src/"]
    assert final.attempt_limit == 1
    assert final.acceptance_proof == "src/app.txt is updated"
    assert final.stop_on == "scope expansion; new dependency"
    assert final.lease == null, "lease was not released on completion"
    assert final.workspace == f"{repo}"
    assert fp"{tree}".is_dir() ?? false
    assert fp"{tree}/src/app.txt".read_text()? == "updated\n"
    assert (repo / "src" / "app.txt").read_text()? == "app\n"
    assert (repo / "outside.txt").read_text()? == "outside\n"
    assert git_run(repo, ["status", "--porcelain"])? == ""
    assert git_run(repo, ["rev-parse", "--verify", f"refs/heads/child/{short}"])? == base
    assert git_run(fp"{tree}", ["rev-parse", "HEAD"])? == base
    let observed = store.inspect(fx, child_id)?
    assert observed.workspace == tree
    let snap = child_actions.snapshot(child_id, final)
    assert snap.get("worktree")? == tree and snap.get("branch")? == f"child/{short}"
    assert snap.get("lease")? == null, json.encode(snap)?
  }
}

test subagent_scoped_child_refuses_out_of_scope_write_and_allows_inside {
  tempdir home {
    let repo = home / "work"
    let _ = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: ["src/app.txt"]}
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 2 and child_count >= 4
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let args = json.encode({path: "src/other.txt", content: "nope\n"})?
              answer(conn, tool_sse([ToolCall(id: "w1", name: "write_file", arguments: args)], "child-model")?)
            } else if child_count == 2 {
              let denied = last_tool_json(body)?
              let problem = denied.get("error")?.require(Map[Any])?
              assert problem.get("type")? == "tool_scope_error", json.encode(denied)?
              assert problem.get("reason")? == "out_of_scope" and problem.get("denied")? == true
              let message = problem.get("message")?.require(Str)?
              assert message.find("src/other.txt") != null and message.find("src/app.txt") != null, message
              assert message.find(".work/wt/child-") != null, message
              let args = json.encode({path: "src/app.txt", content: "changed\n"})?
              answer(conn, tool_sse([ToolCall(id: "w2", name: "write_file", arguments: args)], "child-model")?)
            } else if child_count == 3 {
              let wrote = last_tool_text(body)?
              assert wrote.starts_with("wrote src/app.txt"), wrote
              let args = json.encode({path: "new-outside.txt", content: "x\n"})?
              answer(conn, tool_sse([ToolCall(id: "w3", name: "write_file", arguments: args)], "child-model")?)
            } else {
              let denied = last_tool_json(body)?
              let problem = denied.get("error")?.require(Map[Any])?
              assert problem.get("type")? == "tool_scope_error", json.encode(denied)?
              let message = problem.get("message")?.require(Str)?
              assert message.find("new-outside.txt") != null, message
              answer(conn, text_sse("child done", "child-model")?)
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            answer(conn, tool_sse([start_call("call-start", "edit app", admitted)], "local-model")?)
          } else {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running", json.encode(started)?
            answer(conn, text_sse("started", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "admit a bounded child")?
        assert first == "started"
        {job: "drive", bodies: [first]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert driver.bodies == ["started"]
    assert listener_out.bodies == ["4"]
    let entries = children_of(fx, f"{repo}", parent_id)?
    assert entries.len() == 1
    let child_id = entries[0].id
    let final = wait_terminal(fx, f"{repo}", parent_id, child_id, 15000)?
    assert final.state == child.STATE_COMPLETED, f"child ended {final.state}: {final.error ?? ""}"
    let tree = final.worktree ?? ""
    assert fp"{tree}/src/app.txt".read_text()? == "changed\n"
    assert fp"{tree}/src/other.txt".read_text()? == "other\n"
    assert fp"{tree}/outside.txt".read_text()? == "outside\n"
    assert !(fp"{tree}/new-outside.txt".exists() ?? false), "out-of-scope file was created"
    assert (repo / "src" / "app.txt").read_text()? == "app\n"
    assert (repo / "outside.txt").read_text()? == "outside\n"
    assert !((repo / "new-outside.txt").exists() ?? false)
    assert git_run(repo, ["status", "--porcelain"])? == ""
  }
}

test subagent_scoped_shell_runs_in_the_worktree_and_allows_in_scope_changes {
  tempdir home {
    let repo = home / "work"
    let _ = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: ["src/"]}
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var where = ""
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 2 and child_count >= 3
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let args = json.encode({action: "run", command: "pwd"})?
              answer(conn, tool_sse([ToolCall(id: "s1", name: "shell", arguments: args)], "child-model")?)
            } else if child_count == 2 {
              let shell = last_tool_json(body)?
              assert shell.get("exit_code")? == 0, json.encode(shell)?
              where = (shell.get("stdout")?.require(Str) ?? "").trim()
              let args = json.encode({action: "run", command: "printf 'ok\\n' > src/shell.txt"})?
              answer(conn, tool_sse([ToolCall(id: "s2", name: "shell", arguments: args)], "child-model")?)
            } else {
              let shell = last_tool_json(body)?
              assert shell.get("exit_code")? == 0, json.encode(shell)?
              assert (shell.get("stderr")?.require(Str) ?? "").is_empty()
              answer(conn, text_sse("shell done", "child-model")?)
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            answer(conn, tool_sse([start_call("call-start", "shell in scope", admitted)], "local-model")?)
          } else {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running", json.encode(started)?
            answer(conn, text_sse("started", "local-model")?)
          }
        }
        {job: "listen", bodies: [where]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "admit a shell child")?
        assert first == "started"
        {job: "drive", bodies: [first]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert driver.bodies == ["started"]
    let entries = children_of(fx, f"{repo}", parent_id)?
    assert entries.len() == 1
    let child_id = entries[0].id
    let final = wait_terminal(fx, f"{repo}", parent_id, child_id, 15000)?
    assert final.state == child.STATE_COMPLETED, f"child ended {final.state}: {final.error ?? ""}"
    let tree = final.worktree ?? ""
    assert listener_out.bodies == [tree], f"shell cwd was {json.encode(listener_out.bodies)?} not {tree}"
    assert fp"{tree}/src/shell.txt".read_text()? == "ok\n"
    assert !((repo / "src" / "shell.txt").exists() ?? false), "shell wrote into the parent checkout"
    assert git_run(repo, ["status", "--porcelain"])? == ""
  }
}

test subagent_scoped_shell_out_of_scope_change_stops_the_child_and_is_reverted {
  tempdir home {
    let repo = home / "work"
    let _ = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: ["src/"]}
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 2 and child_count >= 1
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            let args = json.encode({action: "run", command: "printf 'stray\\n' > outside.txt"})?
            answer(conn, tool_sse([ToolCall(id: "s1", name: "shell", arguments: args)], "child-model")?)
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            answer(conn, tool_sse([start_call("call-start", "stray edit", admitted)], "local-model")?)
          } else {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running", json.encode(started)?
            answer(conn, text_sse("started", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "admit a straying child")?
        assert first == "started"
        {job: "drive", bodies: [first]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert driver.bodies == ["started"]
    let entries = children_of(fx, f"{repo}", parent_id)?
    assert entries.len() == 1
    let child_id = entries[0].id
    let final = wait_terminal(fx, f"{repo}", parent_id, child_id, 15000)?
    assert final.state == child.STATE_STOPPED_ON, f"child ended {final.state}: {final.error ?? ""}"
    assert final.result == null
    let message = final.error ?? ""
    assert message.find("scope violation") != null and message.find("outside.txt") != null, message
    assert final.lease == null, "lease was not released when the child stopped"
    let tree = final.worktree ?? ""
    assert fp"{tree}/outside.txt".read_text()? == "outside\n"
    assert (repo / "outside.txt").read_text()? == "outside\n"
    assert git_run(repo, ["status", "--porcelain"])? == ""
    assert listener_out.bodies == ["1"], "the stopped child made another provider request"
    let handle = store.Store(home: fx, id: child_id, workspace: tree, provider: "omlx", model: "child-model")
    let committed = store.committed(handle)?
    assert committed.history.is_empty(), "a refused turn was committed"
  }
}

test subagent_worktree_lease_blocks_a_second_child_until_release {
  tempdir home {
    let repo = home / "work"
    let _ = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let shared = home / "shared-wt"
    let release = home / "release"
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: [], worktree: f"{shared}"}
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var held_conn = null
        var released_a = false
        var answered_c = false
        var refusal = ""
        var child_a = ""
        let deadline = (time.monotonic() ?? 0) + 40000000000
        loop {
          if !released_a and (release.exists() ?? false) {
            if let conn = held_conn {
              answer(conn, text_sse("A done", "child-model")?)
              held_conn = null
              released_a = true
            }
          }
          break when parent_count >= 6 and released_a and answered_c
          match listener.accept(timeout: 50ms) {
            Ok(conn) => {
              let body = read_request(conn)?
              if model_of(body)? == "child-model" {
                child_count += 1
                let kid_texts = texts(body)?
                let prompt = kid_texts[-1]
                if prompt == "hold" {
                  held_conn = conn
                } else {
                  assert prompt == "reuse", prompt
                  answer(conn, text_sse("C done", "child-model")?)
                  answered_c = true
                }
                continue
              }
              parent_count += 1
              if parent_count == 1 {
                answer(conn, tool_sse([start_call("call-a", "hold", admitted)], "local-model")?)
              } else if parent_count == 2 {
                let started = last_tool_json(body)?
                assert started.get("status")? == "running", json.encode(started)?
                child_a = started.get("session")?.require(Str)?
                answer(conn, text_sse("started A", "local-model")?)
              } else if parent_count == 3 {
                answer(conn, tool_sse([start_call("call-b", "second", admitted)], "local-model")?)
              } else if parent_count == 4 {
                let refused = last_tool_json(body)?
                refusal = refused.get("error")?.require(Str) ?? ""
                answer(conn, text_sse("refused B", "local-model")?)
              } else if parent_count == 5 {
                assert !child_a.is_empty()
                answer(conn, tool_sse([start_call("call-c", "reuse", admitted)], "local-model")?)
              } else {
                let started = last_tool_json(body)?
                assert started.get("status")? == "running", json.encode(started)?
                answer(conn, text_sse("started C", "local-model")?)
              }
            }
            Err(problem) => {
              continue when problem is Timeout
              return Err(problem)
            }
          }
        }
        {job: "listen", bodies: [refusal]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "start child A")?
        assert first == "started A"
        let held = children_of(fx, f"{repo}", parent_id)?
        assert held.len() == 1
        let child_a = held[0].id
        let lease = lease_for(shared)?
        let real = real_text(shared)
        let rec_a = child.status(fx, child_a, parent_id, f"{repo}")?
        assert rec_a.lease == lease, f"lease {rec_a.lease ?? ""} is not {lease}"
        assert (rec_a.worktree ?? "") == real
        assert (rec_a.branch ?? "") == f"child/{child_a[..12]}"
        assert child.is_active(rec_a.state), f"child A is {rec_a.state}"
        let holder_a = child.lease_holder(fx, lease, "")?
        assert holder_a == child_a, f"lease holder {holder_a ?? ""} is not {child_a}"
        let second = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "start child B")?
        assert second == "refused B"
        let after_b = children_of(fx, f"{repo}", parent_id)?
        assert after_b.len() == 1, "child B was created on a held worktree"
        let still_a = child.status(fx, child_a, parent_id, f"{repo}")?
        assert still_a.lease == lease and child.is_active(still_a.state)
        let _ = release.write_atomic("1")
        let done_a = wait_terminal(fx, f"{repo}", parent_id, child_a, 15000)?
        assert done_a.state == child.STATE_COMPLETED, f"child A ended {done_a.state}: {done_a.error ?? ""}"
        assert done_a.lease == null, "lease was not released on completion"
        let free = child.lease_holder(fx, lease, "")?
        assert free == null, "lease is still held after release"
        assert fp"{real}".is_dir() ?? false, "the worktree was removed on release"
        let third = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "start child C")?
        assert third == "started C"
        let entries = children_of(fx, f"{repo}", parent_id)?
        assert entries.len() == 2
        var child_c = ""
        for entry in entries { if entry.id != child_a { child_c = entry.id } }
        let done_c = wait_terminal(fx, f"{repo}", parent_id, child_c, 15000)?
        assert done_c.state == child.STATE_COMPLETED, f"child C ended {done_c.state}: {done_c.error ?? ""}"
        assert (done_c.worktree ?? "") == real
        assert (done_c.branch ?? "") == (done_a.branch ?? "")
        assert (done_c.base_revision ?? "") == (done_a.base_revision ?? "")
        assert done_c.lease == null
        {job: "drive", bodies: [first, second, third]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    let listener_out = if result[0].job == "listen" { result[0] } else { result[1] }
    assert driver.bodies == ["started A", "refused B", "started C"]
    let refusal = listener_out.bodies[-1]
    assert refusal.find("is held by child") != null, refusal
    assert refusal.find("lease w_") != null, refusal
  }
}

test subagent_scoped_resume_respects_attempt_limit_and_refuses_scope_change {
  tempdir home {
    let repo = home / "work"
    let base = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let admitted: Map[Any] = {writable_paths: ["src/"], attempt_limit: 2}
    let flow: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_id = ""
        let deadline = (time.monotonic() ?? 0) + 40000000000
        loop {
          break when parent_count >= 8 and child_count >= 4
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              answer(conn, text_sse("first done", "child-model")?)
            } else if child_count == 2 {
              let args = json.encode({path: "src/resumed.txt", content: "resumed\n"})?
              answer(conn, tool_sse([ToolCall(id: "w1", name: "write_file", arguments: args)], "child-model")?)
            } else if child_count == 3 {
              let wrote = last_tool_text(body)?
              assert wrote.starts_with("wrote src/resumed.txt"), wrote
              let args = json.encode({path: "outside.txt", content: "x\n"})?
              answer(conn, tool_sse([ToolCall(id: "w2", name: "write_file", arguments: args)], "child-model")?)
            } else {
              let denied = last_tool_json(body)?
              let problem = denied.get("error")?.require(Map[Any])?
              assert problem.get("type")? == "tool_scope_error", json.encode(denied)?
              answer(conn, text_sse("second done", "child-model")?)
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            answer(conn, tool_sse([start_call("call-start", "first", admitted)], "local-model")?)
          } else if parent_count == 2 {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running" and started.get("attempts")? == 1, json.encode(started)?
            child_id = started.get("session")?.require(Str)?
            answer(conn, text_sse("started", "local-model")?)
          } else if parent_count == 3 {
            let args = json.encode({action: "resume", session: child_id, prompt: "second"})?
            answer(conn, tool_sse([ToolCall(id: "call-resume", name: "subagent", arguments: args)], "local-model")?)
          } else if parent_count == 4 {
            let resumed = last_tool_json(body)?
            assert resumed.get("status")? == "completed" and resumed.get("text")? == "second done", json.encode(resumed)?
            answer(conn, text_sse("resumed", "local-model")?)
          } else if parent_count == 5 {
            let args = json.encode({action: "start", session: child_id, prompt: "third"})?
            answer(conn, tool_sse([ToolCall(id: "call-limit", name: "subagent", arguments: args)], "local-model")?)
          } else if parent_count == 6 {
            let refused = last_tool_json(body)?
            let message = refused.get("error")?.require(Str)?
            assert message.find("attempt limit reached (2)") != null, message
            answer(conn, text_sse("limit refused", "local-model")?)
          } else if parent_count == 7 {
            let args = json.encode({action: "resume", session: child_id, prompt: "fourth"})?
            answer(conn, tool_sse([ToolCall(id: "call-sync-limit", name: "subagent", arguments: args)], "local-model")?)
          } else {
            let refused = last_tool_json(body)?
            let message = refused.get("error")?.require(Str)?
            assert message.find("attempt limit reached (2)") != null, message
            answer(conn, text_sse("sync refused", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "start the child")?
        assert first == "started"
        let entries = children_of(fx, f"{repo}", parent_id)?
        assert entries.len() == 1
        let child_id = entries[0].id
        let done = wait_terminal(fx, f"{repo}", parent_id, child_id, 15000)?
        assert done.state == child.STATE_COMPLETED and done.attempts == 1
        let tree = done.worktree ?? ""
        assert fp"{tree}".is_dir() ?? false
        # Remove the worktree; the resumed attempt recreates it from its branch.
        let _ = fp"{tree}".remove()
        assert !(fp"{tree}".exists() ?? false)
        # A resume cannot change the admission scope.
        let expand_resume: Map[Any] = {action: "resume", session: child_id, prompt: "x", admission: {writable_paths: ["src/", "outside.txt"]}}
        match child_tool.parse(expand_resume) {
          Ok(_) => { fail "resume accepted an admission argument" }
          Err(outcome) => { assert outcome.text.find("cannot change admission scope") != null, outcome.text }
        }
        let expand_start: Map[Any] = {action: "start", session: child_id, prompt: "x", admission: {writable_paths: ["outside.txt"]}}
        assert child_tool.parse(expand_start) is Err(_)
        let second = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "resume the child synchronously")?
        assert second == "resumed"
        let after_two = child.status(fx, child_id, parent_id, f"{repo}")?
        assert after_two.state == child.STATE_COMPLETED and after_two.attempts == 2
        assert after_two.lease == null
        assert fp"{tree}".is_dir() ?? false, "the resumed attempt did not recreate the worktree"
        assert fp"{tree}/src/resumed.txt".read_text()? == "resumed\n"
        assert fp"{tree}/outside.txt".read_text()? == "outside\n"
        assert git_run(fp"{tree}", ["rev-parse", "HEAD"])? == base
        let third = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "resume the child past its limit")?
        assert third == "limit refused"
        let fourth = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "resume synchronously past its limit")?
        assert fourth == "sync refused"
        let final = child.status(fx, child_id, parent_id, f"{repo}")?
        assert final.state == child.STATE_COMPLETED and final.attempts == 2
        assert (repo / "outside.txt").read_text()? == "outside\n"
        assert git_run(repo, ["status", "--porcelain"])? == ""
        {job: "drive", bodies: [first, second, third, fourth]}
      }
    } |> collect()
    let driver = if flow[0].job == "drive" { flow[0] } else { flow[1] }
    let listener_out = if flow[0].job == "listen" { flow[0] } else { flow[1] }
    assert driver.bodies == ["started", "resumed", "limit refused", "sync refused"]
    assert listener_out.bodies == ["8/4"]
  }
}

test subagent_admission_validates_arguments_strictly {
  let base_ok: Map[Any] = {action: "start", prompt: "go", admission: {writable_paths: ["src/"]}}
  match child_tool.parse(base_ok) {
    Ok(call) => {
      if let spec = call.admission {
        assert spec.writable_paths == ["src/"] and spec.attempt_limit == 1
        assert spec.base_revision == null and spec.branch == null and spec.worktree == null
        assert spec.acceptance_proof.is_empty() and spec.stop_on.is_empty()
      } else {
        fail "admission was not parsed"
      }
    }
    Err(outcome) => { fail outcome.text }
  }
  let full: Map[Any] = {action: "start", prompt: "go", admission: {
    writable_paths: ["src/app.txt", "docs/"], base_revision: "0123456789abcdef0123456789abcdef01234567",
    branch: "lane-1", worktree: "/tmp/x", attempt_limit: 2, acceptance_proof: "tests pass", stop_on: "ambiguity",
  }}
  match child_tool.parse(full) {
    Ok(call) => {
      if let spec = call.admission {
        assert spec.attempt_limit == 2 and spec.branch == "lane-1" and spec.worktree == "/tmp/x"
        assert spec.acceptance_proof == "tests pass" and spec.stop_on == "ambiguity"
        assert spec.writable_paths == ["src/app.txt", "docs/"]
      } else {
        fail "full admission was not parsed"
      }
    }
    Err(outcome) => { fail outcome.text }
  }
  let many = [f"file-{i}.txt" for i in range(21)]
  let bad_calls: List[Map[Any]] = [
    {action: "start", prompt: "go", admission: "src/"},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], extra: 1}},
    {action: "start", prompt: "go", admission: {}},
    {action: "start", prompt: "go", admission: {writable_paths: many}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/", "src/"]}},
    {action: "start", prompt: "go", admission: {writable_paths: ["/abs"]}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/../x"]}},
    {action: "start", prompt: "go", admission: {writable_paths: [".git/config"]}},
    {action: "start", prompt: "go", admission: {writable_paths: [".work/x"]}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/*"]}},
    {action: "start", prompt: "go", admission: {writable_paths: [""]}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], base_revision: "abc"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], base_revision: "0123456789ABCDEF0123456789abcdef01234567"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], branch: "bad branch"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], branch: "-lead"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], branch: "a..b"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], branch: "a.lock"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], worktree: "relative/path"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], worktree: "/a/../b"}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], attempt_limit: 0}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], attempt_limit: 3}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], acceptance_proof: "  "}},
    {action: "start", prompt: "go", admission: {writable_paths: ["src/"], stop_on: ""}},
    {action: "spawn", prompt: "go", admission: {writable_paths: ["src/"]}},
  ]
  for bad in bad_calls {
    match child_tool.parse(bad) {
      Ok(_) => { fail f"invalid admission accepted: {json.encode(bad)?}" }
      Err(_) => ()
    }
  }
  let resume_with: Map[Any] = {action: "resume", session: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", prompt: "go", admission: {writable_paths: ["src/"]}}
  match child_tool.parse(resume_with) {
    Ok(_) => { fail "resume accepted admission" }
    Err(outcome) => { assert outcome.text.find("invalid_admission") != null and outcome.text.find("cannot change admission scope") != null, outcome.text }
  }
  let start_session_with: Map[Any] = {action: "start", session: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", prompt: "go", admission: {writable_paths: ["src/"]}}
  match child_tool.parse(start_session_with) {
    Ok(_) => { fail "background resume accepted admission" }
    Err(outcome) => { assert outcome.text.find("cannot change admission scope") != null, outcome.text }
  }
  assert admission.valid_writable("src/") and admission.valid_writable("src/app.txt") and admission.valid_writable("docs/a/b.md")
  assert admission.valid_writable("src") and !admission.valid_writable("src//x")
  assert admission.valid_branch("child/abc") and !admission.valid_branch("x y")
  let sample = "/repo/.work/wt/child-abc"
  let name = admission.lease_name(sample)
  let digest = hash.sha256(bytes.from_text(sample)).hex()
  assert name == f"w_{digest[..48]}"
  assert name.count_chars() == 50 and name.starts_with("w_")
}

test subagent_admission_plans_refuse_unclean_or_unknown_targets {
  tempdir home {
    let repo = home / "work"
    let base = make_repo(repo)?
    let input = admission.Input(writable_paths: ["src/"])
    let planned = admission.plan(f"{repo}", "0123456789abcdef0123456789abcdef", input)?
    assert planned.branch == "child/0123456789ab"
    assert planned.worktree == f"{repo}/.work/wt/child-0123456789ab"
    assert planned.base_revision == base and !planned.reused
    assert planned.lease == admission.lease_name(planned.worktree)
    let unknown = admission.Input(base_revision: "0000000000000000000000000000000000000000", writable_paths: ["src/"])
    match admission.plan(f"{repo}", "11111111111111111111111111111111", unknown) {
      Ok(_) => { fail "unknown base revision was admitted" }
      Err(cause) => { assert cause.message.find("is not a known commit") != null, cause.message }
    }
    let _ = git_run(repo, ["branch", "taken"])?
    let taken = admission.Input(branch: "taken", writable_paths: ["src/"])
    match admission.plan(f"{repo}", "22222222222222222222222222222222", taken) {
      Ok(_) => { fail "existing branch was admitted" }
      Err(cause) => { assert cause.message.find("already exists") != null, cause.message }
    }
    # A plain directory at the worktree path is refused.
    let blocking = repo / ".work" / "wt" / "child-333333333333"
    blocking.mkdir()
    (blocking / "file.txt").write("x")
    match admission.plan(f"{repo}", "33333333333333333333333333333333", input) {
      Ok(_) => { fail "existing non-worktree path was admitted" }
      Err(cause) => { assert cause.message.find("not a linked") != null or cause.message.find("not a Git worktree") != null, cause.message }
    }
    # The planned worktree and branch are created and clean; a second plan reuses it after release.
    admission.create(planned)
    let reuse_input = admission.Input(writable_paths: ["src/"], worktree: planned.worktree)
    let reused = admission.plan(f"{repo}", "44444444444444444444444444444444", reuse_input)?
    assert reused.reused and reused.worktree == planned.worktree and reused.branch == planned.branch and reused.lease == planned.lease
    # A dirty worktree is refused.
    fp"{planned.worktree}/src/app.txt".write("dirty\n")
    match admission.plan(f"{repo}", "55555555555555555555555555555555", admission.Input(writable_paths: ["src/"], worktree: planned.worktree)) {
      Ok(_) => { fail "dirty worktree was admitted" }
      Err(cause) => { assert cause.message.find("uncommitted or untracked changes") != null, cause.message }
    }
    # The primary checkout itself is never admitted as a worktree.
    match admission.plan(f"{repo}", "66666666666666666666666666666666", admission.Input(writable_paths: ["src/"], worktree: f"{repo}")) {
      Ok(_) => { fail "the primary checkout was admitted as a worktree" }
      Err(cause) => { assert cause.message.find("primary checkout") != null, cause.message }
    }
    # A path inside the Git directory is refused.
    match admission.plan(f"{repo}", "77777777777777777777777777777777", admission.Input(writable_paths: ["src/"], worktree: f"{repo}/.git/lane")) {
      Ok(_) => { fail "a path inside the Git directory was admitted" }
      Err(cause) => { assert cause.message.find("Git directory") != null, cause.message }
    }
    # A dead runner releases its lease when reconciled.
    let fx = home / "fx"
    fx.mkdir()
    let dead_id = "99999999999999999999999999999999"
    let now = time.now()
    let dead = child.ChildRecord(parent: "11111111111111111111111111111111", owner: "11111111111111111111111111111111",
      workspace: f"{repo}", prompt: "dead", created_at: now, updated_at: now, model: "child-model", effort: "high",
      state: child.STATE_RUNNING, mode: child.MODE_BACKGROUND, attempts: 1,
      run: child.ChildRun(pid: 999999, start: "x", start_ms: 1), worktree: planned.worktree, branch: planned.branch,
      base_revision: base, lease: planned.lease)
    child.save(fx, dead_id, dead)
    let still_held = child.lease_holder(fx, planned.lease, "")?
    assert still_held == null, f"dead runner lease holder is {still_held ?? ""}"
    let reconciled = child.load(fx, dead_id)?
    if let settled = reconciled {
      assert settled.state == child.STATE_FAILED and settled.lease == null
    } else {
      fail "dead child record disappeared"
    }
    # A linked worktree of another repository is refused.
    let other = home / "other"
    let _ = make_repo(other)?
    let foreign = other / "foreign-wt"
    let _ = git_run(other, ["worktree", "add", "-q", "-b", "foreign", f"{foreign}", "HEAD"])?
    match admission.plan(f"{repo}", "88888888888888888888888888888888", admission.Input(writable_paths: ["src/"], worktree: f"{foreign}")) {
      Ok(_) => { fail "a worktree of another repository was admitted" }
      Err(cause) => { assert cause.message.find("belongs to another repository") != null, cause.message }
    }
  }
}

test subagent_unscoped_children_keep_the_parent_workspace {
  tempdir home {
    let repo = home / "work"
    let _ = make_repo(repo)?
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let flow: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 2 and child_count >= 1
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            answer(conn, text_sse("plain done", "child-model")?)
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let args = json.encode({action: "start", prompt: "plain task"})?
            answer(conn, tool_sse([ToolCall(id: "call-start", name: "subagent", arguments: args)], "local-model")?)
          } else {
            let started = last_tool_json(body)?
            assert started.get("status")? == "running"
            assert !("worktree" in started), json.encode(started)?
            answer(conn, text_sse("started", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{repo}", listener.port, parent_id, control, "start an unscoped child")?
        assert first == "started"
        {job: "drive", bodies: [first]}
      }
    } |> collect()
    let driver = if flow[0].job == "drive" { flow[0] } else { flow[1] }
    assert driver.bodies == ["started"]
    let entries = children_of(fx, f"{repo}", parent_id)?
    assert entries.len() == 1
    let final = wait_terminal(fx, f"{repo}", parent_id, entries[0].id, 15000)?
    assert final.state == child.STATE_COMPLETED, f"child ended {final.state}: {final.error ?? ""}"
    assert final.worktree == null and final.lease == null and final.writable_paths.is_empty()
    assert final.workspace == f"{repo}"
    assert !((repo / ".work" / "wt").exists() ?? false), "an unscoped child created a worktree"
  }
}
