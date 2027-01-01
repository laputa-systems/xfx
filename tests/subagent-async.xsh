##! Async native delegation: parallel start, wait/status, steering, questions, cancellation, resume and durability.

use bytes
use composition.subagent as child_tool
use config.identity
use fs
use json
use net
use permission.mode as pmode
use permission.rules as permission
use process
use session.child
use session.child_process as runner
use session.observe
use session.store
use time
use turn.runtime

type ToolCall = {id: Str, name: Str, arguments: Str}
type Pending = {conn: TcpConnection, body: Str}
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
  let out = collect {
    for row in rows {
      let fields = row.require(Map[Any])?
      if let Ok(value) = (fields.get("content") ?? null).require(Str) { yield value }
    }
  }
  Ok(out)
}

proc last_result(body: Str) -> Result[Map[Any], Error] {
  let rows = messages(body)?
  let tail = rows[-1].require(Map[Any])?
  assert tail.get("role")? == "tool", "expected a tool result message"
  let content = tail.get("content")?.require(Str)?
  json.decode(content)?.require()?
}

proc tool_json(body: Str, offset: Int) -> Result[Map[Any], Error] {
  let rows = messages(body)?
  let row = rows[rows.len() + offset].require(Map[Any])?
  let content = row.get("content")?.require(Str)?
  json.decode(content)?.require()?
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
    mcp_limit: 0, system: "", tools: ["read_file", "subagent"], auth_path: null,
    subagent: identity.Subagent(model: "child-model", effort: identity.effort_of("high")?, steps: 6, timeout_ms: 30000),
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

proc entry_texts(doc: Map[Any]) -> List[Str] {
  let items = doc.get("entries")?.require(List[Any]) ?? { |_| [] }
  collect {
    for item in items {
      if let Ok(fields) = item.require(Map[Any]) {
        if let Ok(value) = (fields.get("text") ?? null).require(Str) { yield value }
      }
    }
  }
}

test subagent_start_runs_children_in_parallel_and_wait_status_report_results {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    (work / "note.txt").write("note body")
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let release = home / "release"
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_a = ""
        var child_b = ""
        var held: List[Pending] = []
        var children_answered = false
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          if child_count == 2 and !children_answered and (release.exists() ?? false) {
            for item in held {
              let body_texts = texts(item.body)?
              let prompt = body_texts[-1]
              let reply = if prompt == "task A" { "child A done" } else { "child B done" }
              answer(item.conn, text_sse(reply, "child-model")?)
            }
            children_answered = true
          }
          break when parent_count >= 6 and children_answered
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            held += [Pending(conn, body)]
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let calls = [
              ToolCall(id: "call-a", name: "subagent", arguments: json.encode({action: "start", prompt: "task A"})?),
              ToolCall(id: "call-b", name: "subagent", arguments: json.encode({action: "start", prompt: "task B"})?),
            ]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 2 {
            let rows = messages(body)?
            let started_a = tool_json(body, -2)?
            let started_b = tool_json(body, -1)?
            assert started_a.get("status")? == "running" and started_a.get("attempts")? == 1
            assert started_b.get("status")? == "running"
            child_a = started_a.get("session")?.require(Str)?
            child_b = started_b.get("session")?.require(Str)?
            assert child_a.count_chars() == 32 and child_b.count_chars() == 32 and child_a != child_b
            answer(conn, text_sse("parent done", "local-model")?)
          } else if parent_count == 3 {
            let calls = [ToolCall(id: "call-wait", name: "subagent", arguments: json.encode({action: "wait", session: child_a, timeout_seconds: 20})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 4 {
            let waited = last_result(body)?
            assert waited.get("status")? == "completed", json.encode(waited)?
            assert waited.get("text")? == "child A done"
            assert waited.get("steps")? == 0
            let usage = waited.get("usage")?.require(Map[Any])?
            assert usage.get("input_tokens")? == 9 and usage.get("output_tokens")? == 3
            assert waited.get("timed_out")? == false
            answer(conn, text_sse("waited", "local-model")?)
          } else if parent_count == 5 {
            let calls = [
              ToolCall(id: "call-status", name: "subagent", arguments: json.encode({action: "status", session: child_b})?),
              ToolCall(id: "call-list", name: "subagent", arguments: json.encode({action: "list"})?),
            ]
            answer(conn, tool_sse(calls, "local-model")?)
          } else {
            let rows = messages(body)?
            let status_b = tool_json(body, -2)?
            assert status_b.get("status")? == "completed" and status_b.get("text")? == "child B done"
            let listed = tool_json(body, -1)?
            let children = listed.get("children")?.require(List[Any])?
            assert children.len() == 2
            let states = [item.require(Map[Any])?.get("status")?.require(Str)? for item in children]
            assert "completed" in states
            answer(conn, text_sse("checked", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{work}", listener.port, parent_id, control, "parent task")?
        assert first == "parent done"
        let active = children_of(fx, f"{work}", parent_id)?
        assert active.len() == 2
        for entry in active {
          assert entry.record.state == child.STATE_RUNNING or entry.record.state == child.STATE_QUEUED, f"unexpected state {entry.record.state}"
        }
        let _ = release.write_atomic("1")
        let waited = drive_turn(fx, f"{work}", listener.port, parent_id, control, "wait for a child")?
        assert waited == "waited"
        let checked = drive_turn(fx, f"{work}", listener.port, parent_id, control, "check children")?
        assert checked == "checked"
        let done = children_of(fx, f"{work}", parent_id)?
        assert done.len() == 2
        for entry in done {
          assert entry.record.state == child.STATE_COMPLETED, f"child state {entry.record.state}"
          assert entry.record.parent == parent_id and entry.record.workspace == f"{work}"
          assert entry.record.run == null and entry.record.last_run != null
          guard let doc = observe.observe_session(fx, entry.id, null)? else { fail "missing observation" }
          let session = doc.get("session")?.require(Map[Any])?
          assert session.get("lineage")?.require(Map[Any])?.get("parent_id")? == parent_id
          assert session.get("lineage")?.require(Map[Any])?.get("relation")? == "subagent"
          let found = entry_texts(doc)
          assert "task A" in found or "task B" in found, json.encode(found)?
          assert "child A done" in found or "child B done" in found, json.encode(found)?
          let observed = store.inspect(fx, entry.id)?
          assert observed.life is .Settled and observed.turns == 1
        }
        {job: "drive", bodies: [first, waited, checked]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    assert driver.bodies == ["parent done", "waited", "checked"]
  }
}

test subagent_steer_reaches_a_running_child_once_at_the_next_submission {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    (work / "note.txt").write("note body")
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let c1_seen = home / "c1_seen"
    let steer_done = home / "steer_done"
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_id = ""
        var held_conn = null
        var c1_answered = false
        var c2_answered = false
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          if !c1_answered and (steer_done.exists() ?? false) {
            if let conn = held_conn {
              let calls = [ToolCall(id: "call-read", name: "read_file", arguments: json.encode({path: "note.txt"})?)]
              answer(conn, tool_sse(calls, "child-model")?)
              c1_answered = true
              held_conn = null
            }
          }
          break when parent_count >= 6 and c2_answered
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let body_texts = texts(body)?
              assert !("Steering note from parent: focus on tests" in body_texts), "note reached the child before its next step"
              held_conn = conn
              let _ = c1_seen.write_atomic("1")
            } else {
              let body_texts = texts(body)?
              let note = "Steering note from parent: focus on tests"
              let matches = [text for text in body_texts if text == note]
              assert matches.len() == 1, json.encode(body_texts)?
              assert body_texts.len() == 4, json.encode(body_texts)?
              assert body_texts[-1] == note, json.encode(body_texts)?
              answer(conn, text_sse("child done", "child-model")?)
              c2_answered = true
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let calls = [ToolCall(id: "call-start", name: "subagent", arguments: json.encode({action: "start", prompt: "long task"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 2 {
            let rows = messages(body)?
            let started = tool_json(body, -1)?
            child_id = started.get("session")?.require(Str)?
            assert started.get("status")? == "running"
            answer(conn, text_sse("started", "local-model")?)
          } else if parent_count == 3 {
            let calls = [ToolCall(id: "call-steer", name: "subagent", arguments: json.encode({action: "steer", session: child_id, text: "focus on tests"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 4 {
            let steered = last_result(body)?
            assert steered.get("steered")? == true and steered.get("status")? == "running"
            assert steered.get("pending_steers")? == 1
            answer(conn, text_sse("steered", "local-model")?)
          } else if parent_count == 5 {
            let calls = [ToolCall(id: "call-wait", name: "subagent", arguments: json.encode({action: "wait", session: child_id, timeout_seconds: 20})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else {
            let waited = last_result(body)?
            assert waited.get("status")? == "completed" and waited.get("text")? == "child done", json.encode(waited)?
            answer(conn, text_sse("waited", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{work}", listener.port, parent_id, control, "start a long child")?
        assert first == "started"
        let entries = children_of(fx, f"{work}", parent_id)?
        assert entries.len() == 1
        let child_id = entries[0].id
        let seen_deadline = (time.monotonic() ?? 0) + 10000000000
        loop {
          break when c1_seen.exists() ?? false
          fail "child never reached the provider" if (time.monotonic() ?? 0) >= seen_deadline
          time.sleep(25ms)
        }
        let steered = drive_turn(fx, f"{work}", listener.port, parent_id, control, "steer the child")?
        assert steered == "steered"
        let mid = child.status(fx, child_id, parent_id, f"{work}")?
        assert mid.state == child.STATE_RUNNING and mid.steers.len() == 1 and mid.delivered.is_empty()
        let _ = steer_done.write_atomic("1")
        let waited = drive_turn(fx, f"{work}", listener.port, parent_id, control, "wait for the child")?
        assert waited == "waited"
        let final = child.status(fx, child_id, parent_id, f"{work}")?
        assert final.state == child.STATE_COMPLETED
        assert final.steer_count == 1 and final.steers.is_empty() and final.delivered.len() == 1
        {job: "drive", bodies: [first, steered, waited]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    assert driver.bodies == ["started", "steered", "waited"]
  }
}

test subagent_question_blocks_child_until_parent_answers_and_refuses_steer {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_id = ""
        var question_id = ""
        var c2_answered = false
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 7 and c2_answered
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let calls = [ToolCall(id: "call-question", name: "question", arguments: json.encode({text: "which file?"})?)]
              answer(conn, tool_sse(calls, "child-model")?)
            } else {
              let body_texts = texts(body)?
              assert body_texts[-1] == "use blue.txt", json.encode(body_texts)?
              answer(conn, text_sse("child answered", "child-model")?)
              c2_answered = true
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let calls = [ToolCall(id: "call-start", name: "subagent", arguments: json.encode({action: "start", prompt: "ask parent"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 2 {
            let rows = messages(body)?
            let started = tool_json(body, -1)?
            child_id = started.get("session")?.require(Str)?
            assert started.get("status")? == "running"
            answer(conn, text_sse("started", "local-model")?)
          } else if parent_count == 3 {
            let calls = [
              ToolCall(id: "call-status", name: "subagent", arguments: json.encode({action: "status", session: child_id})?),
              ToolCall(id: "call-steer", name: "subagent", arguments: json.encode({action: "steer", session: child_id, text: "nudge"})?),
            ]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 4 {
            let rows = messages(body)?
            let status_body = tool_json(body, -2)?
            assert status_body.get("status")? == "question", json.encode(status_body)?
            let pending = status_body.get("question")?.require(Map[Any])?
            assert pending.get("text")? == "which file?" and pending.get("answered_at")? == null
            question_id = pending.get("id")?.require(Str)?
            let refused = tool_json(body, -1)?
            let message = refused.get("error")?.require(Str)?
            assert "answer it first" in message, f"unexpected steer error {message}"
            let calls = [ToolCall(id: "call-answer", name: "subagent", arguments: json.encode({action: "answer", session: child_id, question: question_id, text: "use blue.txt"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 5 {
            let answered = last_result(body)?
            assert answered.get("status")? == "running" and answered.get("answered")? == question_id
            answer(conn, text_sse("answered", "local-model")?)
          } else if parent_count == 6 {
            let calls = [ToolCall(id: "call-wait", name: "subagent", arguments: json.encode({action: "wait", session: child_id, timeout_seconds: 20})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else {
            let waited = last_result(body)?
            assert waited.get("status")? == "completed" and waited.get("text")? == "child answered", json.encode(waited)?
            answer(conn, text_sse("waited", "local-model")?)
          }
        }
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{work}", listener.port, parent_id, control, "start an asking child")?
        assert first == "started"
        let entries = children_of(fx, f"{work}", parent_id)?
        assert entries.len() == 1
        let child_id = entries[0].id
        let question_deadline = (time.monotonic() ?? 0) + 10000000000
        loop {
          let state = child.status(fx, child_id, parent_id, f"{work}")?
          break when state.state == child.STATE_QUESTION
          fail f"child did not ask a question (state {state.state})" if (time.monotonic() ?? 0) >= question_deadline
          time.sleep(25ms)
        }
        let answered = drive_turn(fx, f"{work}", listener.port, parent_id, control, "check the question and answer it")?
        assert answered == "answered"
        let waited = drive_turn(fx, f"{work}", listener.port, parent_id, control, "wait for the asking child")?
        assert waited == "waited"
        let final = child.status(fx, child_id, parent_id, f"{work}")?
        assert final.state == child.STATE_COMPLETED
        let asked_opt = final.question
        if let asked = asked_opt {
          assert asked.text == "which file?" and asked.answered_at != null
        } else {
          fail "missing question record"
        }
        assert final.answer == null and final.steer_count == 0
        {job: "drive", bodies: [first, answered, waited]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    assert driver.bodies == ["started", "answered", "waited"]
  }
}

test subagent_background_resume_keeps_history_and_cancel_preserves_committed_turns {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let c2_seen = home / "c2_seen"
    let listener = net.listen("127.0.0.1", 0)?
    let parent_id = "11111111111111111111111111111111"
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_id = ""
        var held_conn = null
        let deadline = (time.monotonic() ?? 0) + 30000000000
        loop {
          break when parent_count >= 10
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let body_texts = texts(body)?
              assert body_texts == ["first task"], json.encode(body_texts)?
              answer(conn, text_sse("first done", "child-model")?)
            } else {
              let body_texts = texts(body)?
              assert body_texts == ["first task", "first done", "second task"], json.encode(body_texts)?
              # Hold this response; the parent cancels the child while it waits.
              held_conn = conn
              let _ = c2_seen.write_atomic("1")
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let calls = [ToolCall(id: "call-start", name: "subagent", arguments: json.encode({action: "start", prompt: "first task"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 2 {
            let rows = messages(body)?
            let started = tool_json(body, -1)?
            child_id = started.get("session")?.require(Str)?
            assert started.get("status")? == "running"
            answer(conn, text_sse("started", "local-model")?)
          } else if parent_count == 3 {
            let calls = [ToolCall(id: "call-wait", name: "subagent", arguments: json.encode({action: "wait", session: child_id, timeout_seconds: 20})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 4 {
            let waited = last_result(body)?
            assert waited.get("status")? == "completed" and waited.get("text")? == "first done", json.encode(waited)?
            answer(conn, text_sse("waited", "local-model")?)
          } else if parent_count == 5 {
            let calls = [ToolCall(id: "call-cancel-done", name: "subagent", arguments: json.encode({action: "cancel", session: child_id})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 6 {
            let stopped = last_result(body)?
            assert stopped.get("status")? == "completed" and stopped.get("cancelled")? == false
            assert stopped.get("text")? == "first done"
            answer(conn, text_sse("noop", "local-model")?)
          } else if parent_count == 7 {
            let calls = [ToolCall(id: "call-start-2", name: "subagent", arguments: json.encode({action: "start", session: child_id, prompt: "second task"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 8 {
            let resumed = last_result(body)?
            assert resumed.get("status")? == "running" and resumed.get("attempts")? == 2, json.encode(resumed)?
            answer(conn, text_sse("resumed", "local-model")?)
          } else if parent_count == 9 {
            let calls = [ToolCall(id: "call-cancel", name: "subagent", arguments: json.encode({action: "cancel", session: child_id})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else {
            let stopped = last_result(body)?
            assert stopped.get("status")? == "cancelled" and stopped.get("cancelled")? == true, json.encode(stopped)?
            assert stopped.get("attempts")? == 2
            answer(conn, text_sse("cancelled", "local-model")?)
          }
        }
        let _ = held_conn
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{work}", listener.port, parent_id, control, "start the first task")?
        assert first == "started"
        let entries = children_of(fx, f"{work}", parent_id)?
        assert entries.len() == 1
        let child_id = entries[0].id
        let waited = drive_turn(fx, f"{work}", listener.port, parent_id, control, "wait for the first task")?
        assert waited == "waited"
        let noop = drive_turn(fx, f"{work}", listener.port, parent_id, control, "cancel the finished child")?
        assert noop == "noop"
        let still_done = child.status(fx, child_id, parent_id, f"{work}")?
        assert still_done.state == child.STATE_COMPLETED
        let kept_value = still_done.result
        if let kept = kept_value {
          assert kept.text == "first done"
        } else {
          fail "missing completed result"
        }
        let resumed = drive_turn(fx, f"{work}", listener.port, parent_id, control, "resume the child in the background")?
        assert resumed == "resumed"
        let seen_deadline = (time.monotonic() ?? 0) + 10000000000
        loop {
          break when c2_seen.exists() ?? false
          fail "resumed child never reached the provider" if (time.monotonic() ?? 0) >= seen_deadline
          time.sleep(25ms)
        }
        let cancelled = drive_turn(fx, f"{work}", listener.port, parent_id, control, "cancel the running child")?
        assert cancelled == "cancelled"
        let final = child.status(fx, child_id, parent_id, f"{work}")?
        assert final.state == child.STATE_CANCELLED and final.cancel_requested and final.attempts == 2
        assert final.run == null
        let inspected = store.inspect(fx, child_id)?
        assert inspected.life is .Settled and inspected.turns == 1
        let handle = store.Store(home: fx, id: child_id, workspace: f"{work}", provider: "omlx", model: "child-model")
        let committed = store.committed(handle)?
        assert committed.history.len() == 2
        assert committed.history[0].require(Map[Any])?.get("content")? == "first task"
        assert committed.history[1].require(Map[Any])?.get("content")? == "first done"
        assert committed.inputs == 9 and committed.outputs == 3
        guard let doc = observe.observe_session(fx, child_id, null)? else { fail "missing observation" }
        let found = entry_texts(doc)
        assert "first task" in found and "first done" in found, json.encode(found)?
        {job: "drive", bodies: [first, waited, noop, resumed, cancelled]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    assert driver.bodies == ["started", "waited", "noop", "resumed", "cancelled"]
  }
}

test subagent_killed_runner_is_reported_dead_and_a_new_parent_session_resumes_it {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let control = home / "control"
    control.mkdir()
    let first_control = home / "control-1"
    first_control.mkdir()
    let c1_seen = home / "c1_seen"
    let listener = net.listen("127.0.0.1", 0)?
    let parent_one = "11111111111111111111111111111111"
    let parent_two = "22222222222222222222222222222222"
    let result: List[Side] = ["drive", "listen"] |> par-map(jobs: 2) { |job|
      if job == "listen" {
        var parent_count = 0
        var child_count = 0
        var child_id = ""
        var c2_answered = false
        var held_conn = null
        let deadline = (time.monotonic() ?? 0) + 40000000000
        loop {
          break when parent_count >= 8 and c2_answered
          let conn = next_conn(listener, deadline)?
          let body = read_request(conn)?
          if model_of(body)? == "child-model" {
            child_count += 1
            if child_count == 1 {
              let body_texts = texts(body)?
              assert body_texts == ["kill me"], json.encode(body_texts)?
              held_conn = conn
              let _ = c1_seen.write_atomic("1")
            } else {
              let body_texts = texts(body)?
              assert body_texts == ["try again"], json.encode(body_texts)?
              answer(conn, text_sse("recovered", "child-model", 11, 4)?)
              c2_answered = true
            }
            continue
          }
          parent_count += 1
          if parent_count == 1 {
            let calls = [ToolCall(id: "call-start", name: "subagent", arguments: json.encode({action: "start", prompt: "kill me"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 2 {
            let rows = messages(body)?
            let started = tool_json(body, -1)?
            child_id = started.get("session")?.require(Str)?
            assert started.get("status")? == "running"
            answer(conn, text_sse("started", "local-model")?)
          } else if parent_count == 3 {
            let calls = [
              ToolCall(id: "call-status", name: "subagent", arguments: json.encode({action: "status", session: child_id})?),
              ToolCall(id: "call-list", name: "subagent", arguments: json.encode({action: "list"})?),
            ]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 4 {
            let rows = messages(body)?
            let status_body = tool_json(body, -2)?
            assert status_body.get("status")? == "failed", json.encode(status_body)?
            let message = status_body.get("error")?.require(Str)?
            assert "runner process is gone" in message, message
            let listed = tool_json(body, -1)?
            assert listed.get("children")?.require(List[Any])?.len() == 1
            answer(conn, text_sse("statused", "local-model")?)
          } else if parent_count == 5 {
            let calls = [ToolCall(id: "call-resume", name: "subagent", arguments: json.encode({action: "start", session: child_id, prompt: "try again"})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else if parent_count == 6 {
            let resumed = last_result(body)?
            assert resumed.get("status")? == "running" and resumed.get("attempts")? == 2, json.encode(resumed)?
            answer(conn, text_sse("resumed", "local-model")?)
          } else if parent_count == 7 {
            let calls = [ToolCall(id: "call-wait", name: "subagent", arguments: json.encode({action: "wait", session: child_id, timeout_seconds: 20})?)]
            answer(conn, tool_sse(calls, "local-model")?)
          } else {
            let waited = last_result(body)?
            assert waited.get("status")? == "completed" and waited.get("text")? == "recovered", json.encode(waited)?
            let usage = waited.get("usage")?.require(Map[Any])?
            assert usage.get("input_tokens")? == 11 and usage.get("output_tokens")? == 4
            answer(conn, text_sse("waited", "local-model")?)
          }
        }
        let _ = held_conn
        {job: "listen", bodies: [f"{parent_count}/{child_count}"]}
      } else {
        let first = drive_turn(fx, f"{work}", listener.port, parent_one, first_control, "start a child to kill")?
        assert first == "started"
        let entries = children_of(fx, f"{work}", parent_one)?
        assert entries.len() == 1
        let child_id = entries[0].id
        let seen_deadline = (time.monotonic() ?? 0) + 10000000000
        var running: child.ChildRun? = null
        loop {
          let current = child.status(fx, child_id, parent_one, f"{work}")?
          if current.state == child.STATE_RUNNING and current.run != null and (c1_seen.exists() ?? false) {
            running = current.run
            break
          }
          fail f"child never reached the provider (state {current.state})" if (time.monotonic() ?? 0) >= seen_deadline
          time.sleep(25ms)
        }
        guard let recorded = running else { fail "missing runner identity" }
        let identity = runner.ChildRun(...recorded)
        assert runner.identity_matches(runner.snapshot(), identity), "recorded runner identity does not match the host table"
        match process.kill(recorded.pid, "KILL") {
          Ok(_) => ()
          Err(cause) => { fail f"cannot kill child runner ({cause.message})" }
        }
        let dead_deadline = (time.monotonic() ?? 0) + 10000000000
        var dead_state: child.ChildState = child.STATE_FAILED
        loop {
          let current = child.status(fx, child_id, parent_one, f"{work}")?
          dead_state = current.state
          if current.state == child.STATE_FAILED {
            let message = current.error ?? ""
            assert "runner process is gone" in message, message
            assert current.run == null and current.last_run != null
            break
          }
          fail f"killed runner not reconciled (state {current.state})" if (time.monotonic() ?? 0) >= dead_deadline
          time.sleep(25ms)
        }
        assert dead_state == child.STATE_FAILED
        let during = store.inspect(fx, child_id)?
        assert during.life is .Awaiting
        let statused = drive_turn(fx, f"{work}", listener.port, parent_two, control, "status the child from a new parent")?
        assert statused == "statused"
        let resumed = drive_turn(fx, f"{work}", listener.port, parent_two, control, "resume the child from a new parent")?
        assert resumed == "resumed"
        let claimed = child.status(fx, child_id, parent_two, f"{work}")?
        assert claimed.parent == parent_one and claimed.owner == parent_two and claimed.attempts == 2
        assert claimed.owner_history.len() == 1 and claimed.owner_history[0].session == parent_one
        let waited = drive_turn(fx, f"{work}", listener.port, parent_two, control, "wait for the recovered child")?
        assert waited == "waited"
        let final = child.status(fx, child_id, parent_two, f"{work}")?
        assert final.state == child.STATE_COMPLETED and final.owner == parent_two
        let result_value_opt = final.result
        if let result_value = result_value_opt {
          assert result_value.text == "recovered" and result_value.inputs == 11 and result_value.outputs == 4
        } else {
          fail "missing recovered result"
        }
        let inspected = store.inspect(fx, child_id)?
        assert inspected.life is .Settled and inspected.turns == 1
        let handle = store.Store(home: fx, id: child_id, workspace: f"{work}", provider: "omlx", model: "child-model")
        let committed = store.committed(handle)?
        assert committed.history.len() == 2
        assert committed.history[0].require(Map[Any])?.get("content")? == "try again"
        assert committed.history[1].require(Map[Any])?.get("content")? == "recovered"
        let journal_parts = store.journal_texts(fx, child_id)?
        let journal = journal_parts.join("")
        assert "\"kind\":\"turn_interrupted\"" in journal
        guard let doc = observe.observe_session(fx, child_id, null)? else { fail "missing observation" }
        assert doc.get("session")?.require(Map[Any])?.get("lineage")?.require(Map[Any])?.get("parent_id")? == parent_one
        let found = entry_texts(doc)
        assert "try again" in found and "recovered" in found, json.encode(found)?
        {job: "drive", bodies: [first, statused, resumed, waited]}
      }
    } |> collect()
    let driver = if result[0].job == "drive" { result[0] } else { result[1] }
    assert driver.bodies == ["started", "statused", "resumed", "waited"]
  }
}

test subagent_cancel_never_signals_a_reused_pid {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let sleeper = process.spawn(process.command_argv("/bin/sleep", ["sleep", "30"], stdin: p"/dev/null", stdout: p"/dev/null", stderr: p"/dev/null", new_session: true))?
    defer { let _ = process.kill(sleeper.pid, "KILL") }
    guard let found = runner.run_of(sleeper.pid)? else { fail "sleeper missing from the process table" }
    let actual = found
    let wrong = runner.ChildRun(pid: actual.pid, start: actual.start, start_ms: actual.start_ms + 1)
    assert !runner.identity_matches(runner.snapshot(), wrong)
    assert !runner.stop_child(wrong, "TERM")
    assert runner.alive(runner.snapshot(), actual), "a wrong identity signalled the live process"
    let fake_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let parent_id = "11111111111111111111111111111111"
    let now = time.now()
    let record = child.ChildRecord(parent: parent_id, owner: parent_id, workspace: f"{work}", prompt: "fake", created_at: now, updated_at: now, model: "child-model", effort: "high", state: child.STATE_RUNNING, mode: child.MODE_BACKGROUND, attempts: 1, run: child.ChildRun(pid: actual.pid, start: actual.start, start_ms: actual.start_ms + 1))
    child.save(fx, fake_id, record)
    let stopped = child.cancel(fx, fake_id, parent_id, f"{work}")?
    assert stopped.state == child.STATE_FAILED, f"fabricated record ended {stopped.state}"
    assert runner.alive(runner.snapshot(), actual), "cancel signalled a reused pid"
    assert runner.stop_child(actual, "TERM"), "matching identity was not signalled"
    let deadline = (time.monotonic() ?? 0) + 5000000000
    loop {
      break when !runner.alive(runner.snapshot(), actual)
      fail "sleeper did not stop after TERM" if (time.monotonic() ?? 0) >= deadline
      time.sleep(25ms)
    }
  }
}

test subagent_async_actions_validate_arguments_and_unknown_sessions {
  tempdir home {
    let work = home / "work"
    work.mkdir()
    let fx = home / "fx"
    let parent_id = "11111111111111111111111111111111"
    let child_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let wait_only: Map[Any] = {action: "wait"}
    let wait_timeout: Map[Any] = {action: "wait", timeout_seconds: 5}
    let steer_no_text: Map[Any] = {action: "steer", session: child_id}
    let answer_no_text: Map[Any] = {action: "answer", session: child_id, question: "abcd1234"}
    let start_bad_session: Map[Any] = {action: "start", prompt: "go", session: "bad"}
    let status_prompt: Map[Any] = {action: "status", prompt: "unexpected"}
    let cancel_timeout: Map[Any] = {action: "cancel", session: child_id, timeout_seconds: 2}
    let wait_too_long: Map[Any] = {action: "wait", session: child_id, timeout_seconds: 601}
    let answer_bad_question: Map[Any] = {action: "answer", session: child_id, question: "not hex", text: "yes"}
    assert child_tool.parse(wait_only) is Err(_)
    assert child_tool.parse(wait_timeout) is Err(_)
    assert child_tool.parse(steer_no_text) is Err(_)
    assert child_tool.parse(answer_no_text) is Err(_)
    assert child_tool.parse(start_bad_session) is Err(_)
    assert child_tool.parse(status_prompt) is Err(_)
    assert child_tool.parse(cancel_timeout) is Err(_)
    assert child_tool.parse(wait_too_long) is Err(_)
    assert child_tool.parse(answer_bad_question) is Err(_)
    let wait_ok: Map[Any] = {action: "wait", session: child_id, timeout_seconds: 7}
    let parsed_wait = child_tool.parse(wait_ok)
    if let Ok(call) = parsed_wait {
      assert call.timeout_seconds == 7 and call.session == child_id
    } else {
      fail "valid wait call rejected"
    }
    let answer_ok: Map[Any] = {action: "answer", session: child_id, question: "abcd1234", text: " yes "}
    let parsed_answer = child_tool.parse(answer_ok)
    if let Ok(call) = parsed_answer {
      assert call.action == "answer" and call.text == "yes" and call.question == "abcd1234"
    } else {
      fail "valid answer call rejected"
    }
    let status_ok: Map[Any] = {action: "status", session: child_id}
    let parsed_status = child_tool.parse(status_ok)
    if let Ok(call) = parsed_status {
      assert call.session == child_id and call.prompt.is_empty()
    } else {
      fail "valid status call rejected"
    }
    let start_ok: Map[Any] = {action: "start", prompt: "go"}
    let parsed_start = child_tool.parse(start_ok)
    if let Ok(call) = parsed_start {
      assert call.action == "start" and call.session.is_empty()
    } else {
      fail "valid start call rejected"
    }
    match child.status(fx, child_id, parent_id, f"{work}") {
      Ok(_) => { fail "missing child reported a record" }
      Err(cause) => { assert "unknown child session" in cause.message }
    }
    let legacy_id = "cccccccccccccccccccccccccccccccc"
    let legacy_dir = fx / f"sessions/v2/{legacy_id}"
    legacy_dir.mkdir()
    (legacy_dir / "child.json").write(json.encode({parent: parent_id, prompt: "old task", created_at: 7})?)
    let legacy = child.load(fx, legacy_id)?
    if let loaded = legacy {
      assert loaded.state == child.STATE_COMPLETED and loaded.mode == child.MODE_SYNC
      assert loaded.owner == parent_id and loaded.prompt == "old task" and loaded.workspace.is_empty()
    } else {
      fail "legacy child sidecar did not decode"
    }
    let corrupt_id = "dddddddddddddddddddddddddddddddd"
    let corrupt_dir = fx / f"sessions/v2/{corrupt_id}"
    corrupt_dir.mkdir()
    (corrupt_dir / "child.json").write(json.encode({v: 1, parent: parent_id, state: "bogus"})?)
    let corrupt = child.load(fx, corrupt_id)
    assert corrupt is Err(_)
  }
}
