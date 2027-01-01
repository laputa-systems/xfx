use bytes
use fs
use json
use mcp.children
use net
use permission.mode as pmode
use permission.rules as permission
use provider.wire
use session.checkpoint
use session.store
use turn.exec
use turn.step

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc final_sse(text: Str, inputs: Int, outputs: Int) -> Result[Str, Error] {
  sse([
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: "chat-local", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: "chat-local", model: "local-model", choices: [], usage: {prompt_tokens: inputs, completion_tokens: outputs, total_tokens: inputs + outputs}},
  ])
}

proc tool_sse(calls: List[step.ToolCall]) -> Result[Str, Error] {
  let rows: List[Any] = collect {
    for i in range(calls.len()) {
      let call = calls[i]
      let entry = {index: i, id: call.id, type: "function", function: {name: call.name, arguments: call.arguments}}
      let row: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {tool_calls: [entry]}, finish_reason: null}]}
      yield row
    }
    let last: Any = {id: "chat-tool", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "tool_calls"}]}
    yield last
  }
  sse(rows)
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

proc answer(listener: TcpListener, response: Str) -> Result[Str, Error] {
  let conn = listener.accept(timeout: 20s)?
  let body = read_body(conn)?
  conn.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  conn.send(bytes.from_text(response))
  let _ = conn.close()
  Ok(body)
}

proc serve_script(listener: TcpListener, responses: List[Str]) -> Result[List[Str], Error] {
  let bodies = collect {
    for response in responses {
      yield answer(listener, response)?
    }
  }
  Ok(bodies)
}

proc serve_interrupted(listener: TcpListener) -> Result[List[Str], Error> {
  let conn = listener.accept(timeout: 20s)?
  let body = read_body(conn)?
  conn.send(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
  conn.send(bytes.from_text("data: {\"id\":\"chat-partial\",\"model\":\"local-model\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n"))
  let _ = conn.close()
  Ok([body])
}

proc make_config(policy: Map[Any], tools_list: List[Str], steps_limit: Int, interactive: Bool, port: Int) -> Result[step.Config, Error] {
  let rules = permission.decode(policy.get("read") ?? "deny")
  let steps = steps_limit
  let url = f"http://127.0.0.1:{port}/v1"
  Ok(step.Config(session: "11111111111111111111111111111111", workspace: "/workspace", provider: "omlx", route: "local",
    url:, model: "local-model", effort: "low", timeout_ms: 10000, steps:, interactive:, system: "",
    tools: tools_list, policy:, permission_mode: pmode.Ask, rules:, extra_tools: []))
}

proc expect_submit(action: step.Action) -> Result[step.Effect, Error] {
  match action {
    step.Submit(effect) => Ok(effect)
    step.Tool(_) => Err(error.failure("expected submit action"))
    step.Permission(_) => Err(error.failure("expected submit action"))
    step.Finish(_) => Err(error.failure("expected submit action"))
  }
}

proc expect_tool(action: step.Action) -> Result[step.Effect, Error] {
  match action {
    step.Tool(effect) => Ok(effect)
    step.Submit(_) => Err(error.failure("expected tool action"))
    step.Permission(_) => Err(error.failure("expected tool action"))
    step.Finish(_) => Err(error.failure("expected tool action"))
  }
}

proc expect_permission(action: step.Action) -> Result[step.PermissionRequest, Error] {
  match action {
    step.Permission(request) => Ok(request)
    step.Submit(_) => Err(error.failure("expected permission request"))
    step.Tool(_) => Err(error.failure("expected permission request"))
    step.Finish(_) => Err(error.failure("expected permission request"))
  }
}

proc expect_finish(action: step.Action) -> Result[step.Outcome, Error] {
  match action {
    step.Finish(outcome) => Ok(outcome)
    step.Submit(_) => Err(error.failure("expected finish action"))
    step.Tool(_) => Err(error.failure("expected finish action"))
    step.Permission(_) => Err(error.failure("expected finish action"))
  }
}

proc allow_decision() -> permission.Decision {
  .Allow
}

proc applied_finding(value: step.ToolOutcome) -> step.Finding {
  .Applied(value)
}

proc decision_for(text: Str) -> permission.Decision {
  match text {
    "allow" => permission.Allow
    "stop" => permission.Stop
    "cancel" => permission.Cancel
    else => permission.Deny
  }
}

proc stop_label(value: step.Stop) -> Str {
  match value {
    step.EndTurn => "end_turn"
    step.Cancelled => "cancelled"
    step.Refused => "refused"
    step.MaxTurnRequests => "max_turn_requests"
    step.MaxTokens => "max_tokens"
    step.StoppedOn => "stopped_on"
  }
}

proc roundtrip_finding(value: step.Finding) -> Result[step.Finding, Error] {
  match value {
    step.Applied(payload) => {
      let encoded = json.encode(payload)?
      let decoded = json.decode(encoded)?.require(step.Reply)?
      Ok(.Applied(decoded))
    }
    step.Rejected(note) => Ok(.Rejected(note))
    step.NotApplied(note) => Ok(.NotApplied(note))
    step.Doubt(note) => Ok(.Doubt(note))
  }
}

proc roundtrip_outcome(value: step.ToolOutcome) -> Result[step.ToolOutcome, Error] {
  let encoded = json.encode(value)?
  let decoded = json.decode(encoded)?.require(step.ToolOutcome)?
  Ok(decoded)
}

proc drive(home: Path, session: Str, config: step.Config, prompt: Str, use_checkpoint: Bool, snapshot: Bool, answers: List[Str]) -> Result[Map[Any], Error] {
  var saved: checkpoint.Saved? = null
  var history = []
  if use_checkpoint {
    checkpoint.create(home, session, config)
    let opened = checkpoint.load(home, session, false)?
    saved = opened
    history = opened.committed
  }
  var state = step.begin(config, history, prompt)?
  let host = children.prepare([], 8)?
  defer { children.close(host) }
  var answer_index = 0
  var permissions = 0
  var actions = []
  var written_bytes = 0
  var entries_written = 0
  var max_checkpoint_size = 0
  loop {
    if snapshot { state = step.decode(step.encode(state)?)? }
    let advanced = step.advance(state)?
    state = advanced.state
    match advanced.action {
      step.Permission(request) => {
        permissions += 1
        actions += ["permission"]
        var reply_text = "deny"
        if answer_index < answers.len() { reply_text = answers[answer_index] }
        answer_index += 1
        state = step.resolve_permission(state, request.id, decision_for(reply_text))?
      }
      step.Submit(effect) => {
        actions += ["submit"]
        if use_checkpoint {
          let saved_result = checkpoint.save(home, session, state, "turn_pending")?
          written_bytes += saved_result.bytes_written
          entries_written += saved_result.entries_written
          let encoded = json.encode(saved_result.checkpoint)?
          if encoded.byte_len() > max_checkpoint_size { max_checkpoint_size = encoded.byte_len() }
        }
        var finding = exec.run_submit(effect, null, null, null)?
        if snapshot { finding = roundtrip_finding(finding)? }
        state = step.settle(state, effect.id, finding)?
      }
      step.Tool(effect) => {
        actions += ["tool"]
        if use_checkpoint {
          let saved_result = checkpoint.save(home, session, state, "effect_pending")?
          written_bytes += saved_result.bytes_written
          entries_written += saved_result.entries_written
          let encoded = json.encode(saved_result.checkpoint)?
          if encoded.byte_len() > max_checkpoint_size { max_checkpoint_size = encoded.byte_len() }
        }
        var tool_outcome = exec.run_tool(effect, host)?
        if snapshot { tool_outcome = roundtrip_outcome(tool_outcome)? }
        state = step.settle(state, effect.id, .Applied(tool_outcome))?
      }
      step.Finish(final) => {
        actions += ["finish"]
        if use_checkpoint {
          if final.stop == .EndTurn {
            let saved_result = checkpoint.commit(home, session, state)?
            written_bytes += saved_result.bytes_written
            entries_written += saved_result.entries_written
          } else {
            let saved_result = checkpoint.abort(home, session)?
            written_bytes += saved_result.bytes_written
            entries_written += saved_result.entries_written
          }
        }
        var committed = state.messages
        if saved != null {
          let reopened = checkpoint.load(home, session, false)?
          committed = reopened.committed
        }
        let result_map: Map[Any] = {
          messages: state.messages,
          history: committed,
          calls: state.calls,
          inputs: state.inputs,
          outputs: state.outputs,
          stop: stop_label(final.stop),
          permissions: permissions,
          actions: actions,
          written_bytes: written_bytes,
          entries_written: entries_written,
          max_checkpoint_size: max_checkpoint_size,
        }
        return Ok(result_map)
      }
    }
  }
}

test continuation_reducer_covers_inputs {
  let policy: Map[Any] = {read: "ask", "*": "deny"}
  let config = make_config(policy, ["read_file"], 4, true, 1)?
  var state = step.begin(config, [], "read note")?
  let submit_advance = step.advance(state)?
  state = submit_advance.state
  let submit = expect_submit(submit_advance.action)?
  assert submit.operation == "provider.submit" and submit.replay == .Once
  assert submit.key.byte_len() == 64
  let tool_reply = step.Reply(text: "", calls: [step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")], inputs: 4, outputs: 2, accounted: true, limited: false)
  state = step.settle(state, submit.id, .Applied(tool_reply))?
  let permission_advance = step.advance(state)?
  state = permission_advance.state
  let request = expect_permission(permission_advance.action)?
  assert request.call_id == "call-1" and request.key == "read" and request.path == "note.txt"
  assert request.tool_name == "read_file" and request.tool_kind == "read" and request.raw_input.get("path")? == "note.txt"
  assert request.options == ["allow_once", "reject_once"]
  let denied_state = step.resolve_permission(state, request.id, .Deny)?
  let denied_advance = step.advance(denied_state)?
  let denied_effect = expect_tool(denied_advance.action)?
  assert denied_effect.payload.get("decision")?.require(Str)? == "deny"
  assert denied_effect.replay == .Repeatable
  let denial_text = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"policy_denied\",\"denied\":true,\"tool_name\":\"read_file\"}}"
  let after_deny = step.settle(denied_advance.state, denied_effect.id, .Applied(step.ToolOutcome({path: "note.txt"}, false, denial_text)))?
  assert after_deny.phase == .NeedSubmit and after_deny.step == 1
  let allowed_state = step.resolve_permission(state, request.id, .Allow)?
  let allowed_advance = step.advance(allowed_state)?
  let allowed_effect = expect_tool(allowed_advance.action)?
  assert allowed_effect.payload.get("decision")?.require(Str)? == "allow"
  let allow_rules = allowed_effect.payload.get("rules")?.require(permission.Scope)?
  assert "note.txt" in allow_rules.paths
  let encoded = step.encode(allowed_advance.state)?
  let decoded = step.decode(encoded)?
  assert decoded.seen == allowed_advance.state.seen and decoded.pending.len() == 1
  assert "Authorization" not in encoded and "api_key" not in encoded
  let stopped_state = step.resolve_permission(state, request.id, .Cancel)?
  let stopped_advance = step.advance(stopped_state)?
  let stopped_outcome = expect_finish(stopped_advance.action)?
  assert stopped_outcome.stop == .Cancelled
  let cancel_state = step.cancel(state)
  let cancel_advance = step.advance(cancel_state)?
  let cancel_outcome = expect_finish(cancel_advance.action)?
  assert cancel_outcome.stop == .Cancelled

  let allow_policy: Map[Any] = {read: "allow", "*": "deny"}
  let step_one = make_config(allow_policy, ["read_file"], 1, true, 1)?
  var limited = step.begin(step_one, [], "once")?
  let limit_advance = step.advance(limited)?
  limited = limit_advance.state
  let limit_submit = expect_submit(limit_advance.action)?
  limited = step.settle(limited, limit_submit.id, .Applied(tool_reply))?
  let limit_done = step.advance(limited)?
  let limit_outcome = expect_finish(limit_done.action)?
  assert limit_outcome.stop == .MaxTurnRequests and limit_outcome.steps == 0

  let token_config = make_config(allow_policy, ["read_file"], 4, true, 1)?
  var tokens = step.begin(token_config, [], "partial")?
  let token_advance = step.advance(tokens)?
  tokens = token_advance.state
  let token_submit = expect_submit(token_advance.action)?
  let token_reply = step.Reply(text: "partial answer", calls: [], inputs: 2, outputs: 1, accounted: true, limited: true)
  tokens = step.settle(tokens, token_submit.id, .Applied(token_reply))?
  let token_done = step.advance(tokens)?
  let token_outcome = expect_finish(token_done.action)?
  assert token_outcome.stop == .MaxTokens and token_outcome.text == "partial answer"

  let duplicate_calls = [step.ToolCall(id: "dup", name: "read_file", arguments: "{\"path\":\"note.txt\"}"), step.ToolCall(id: "dup", name: "read_file", arguments: "{\"path\":\"note.txt\"}")]
  let duplicate_reply = step.Reply(text: "", calls: duplicate_calls, inputs: 1, outputs: 1, accounted: true, limited: false)
  var duplicate = step.begin(make_config(allow_policy, ["read_file"], 4, false, 1)?, [], "dup")?
  let dup_advance = step.advance(duplicate)?
  duplicate = dup_advance.state
  let dup_submit = expect_submit(dup_advance.action)?
  duplicate = step.settle(duplicate, dup_submit.id, .Applied(duplicate_reply))?
  let dup_tool_advance = step.advance(duplicate)?
  let dup_effect = expect_tool(dup_tool_advance.action)?
  duplicate = step.settle(dup_tool_advance.state, dup_effect.id, .Applied(step.ToolOutcome({}, true, "ok")))?
  let duplicate_failed = match step.advance(duplicate) {
    Ok(_) => false
    Err(problem) => "duplicate call" in problem.message
  }
  assert duplicate_failed

  var doubt_state = step.begin(make_config(allow_policy, ["read_file"], 4, false, 1)?, [], "doubt")?
  let doubt_advance = step.advance(doubt_state)?
  doubt_state = doubt_advance.state
  let doubt_submit = expect_submit(doubt_advance.action)?
  let doubt_failed = match step.settle(doubt_state, doubt_submit.id, .Doubt("lost response")) {
    Ok(_) => false
    Err(problem) => "unknown effect outcome" in problem.message
  }
  assert doubt_failed
  let rejected_failed = match step.settle(doubt_state, doubt_submit.id, .Rejected("refused")) {
    Ok(_) => false
    Err(problem) => "refused" in problem.message
  }
  assert rejected_failed
  var interactive_refused = step.begin(make_config(allow_policy, ["read_file"], 4, true, 1)?, [], "refused")?
  let refused_advance = step.advance(interactive_refused)?
  interactive_refused = refused_advance.state
  let refused_submit = expect_submit(refused_advance.action)?
  interactive_refused = step.settle(interactive_refused, refused_submit.id, .Rejected("refused"))?
  let refused_done = step.advance(interactive_refused)?
  let refused_outcome = expect_finish(refused_done.action)?
  assert refused_outcome.stop == .Refused
  let _ = submit
}

test continuation_alternate_driver_matches_uninterrupted {
  tempdir dir {
    cd (dir) {
      let work = dir.resolve()?
      (work / "note.txt").write("note body")
      (work / "second.txt").write("second body")
      let l1 = net.listen("127.0.0.1", 0)?
      let l2 = net.listen("127.0.0.1", 0)?
      let p1 = l1.port
      let p2 = l2.port
      let calls = [step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}"), step.ToolCall(id: "call-2", name: "read_file", arguments: "{\"path\":\"second.txt\"}")]
      let responses = [tool_sse(calls)?, final_sse("all read", 12, 3)?]
      let policy: Map[Any] = {read: "allow", "*": "deny"}
      let home_a = dir / "driver-a"
      let home_b = dir / "driver-b"
      home_a.mkdir()
      home_b.mkdir()
      let jobs = [0, 1, 2, 3] |> par-map(jobs: 4) { |index|
        if index == 0 {
          "SERVER:" + json.encode(serve_script(l1, responses)?)?
        } else if index == 1 {
          "SERVER:" + json.encode(serve_script(l2, responses)?)?
        } else if index == 2 {
          let config = make_config(policy, ["read_file"], 4, true, p1)?
          "DRIVER:" + json.encode(drive(home_a, "11111111111111111111111111111111", config, "read both", false, true, [])?)?
        } else {
          let config = make_config(policy, ["read_file"], 4, true, p2)?
          "DRIVER:" + json.encode(drive(home_b, "22222222222222222222222222222222", config, "read both", true, true, [])?)?
        }
      } |> collect()
      let first = json.decode(jobs[2][7..])?
      let second = json.decode(jobs[3][7..])?
      let first_fields = first.require(Map[Any])?
      let second_fields = second.require(Map[Any])?
      assert first_fields.get("messages")? == second_fields.get("messages")?
      assert first_fields.get("history")? == second_fields.get("history")?
      assert first_fields.get("calls")? == second_fields.get("calls")?
      assert first_fields.get("inputs")? == 12 and first_fields.get("outputs")? == 3
      assert first_fields.get("stop")? == "end_turn"
      assert second_fields.get("max_checkpoint_size")?.require(Int)? <= 65536
      let bodies = json.decode(jobs[0][7..])?.require(List[Any])?
      assert bodies.len() == 2
      let second_request = bodies[1].require(Str)?
      assert "\"tool_call_id\":\"call-1\"" in second_request and "\"tool_call_id\":\"call-2\"" in second_request
      assert "<path>note.txt</path>" in second_request and "<path>second.txt</path>" in second_request
    }
  }
}

test continuation_compact_checkpoint_write_amplification {
  tempdir dir {
    cd (dir) {
      let work = dir.resolve()?
      let policy: Map[Any] = {read: "allow", "*": "deny"}
      let config = make_config(policy, ["read_file"], 12, true, 1)?
      let rounds = 8
      let big = "x".repeat(4000)?
      let home = dir / "compact"
      home.mkdir()
      let session = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      checkpoint.create(home, session, config)
      var state = step.begin(config, [], "grow")?
      var written = 0
      var entries = 0
      var snapshots = []
      let first_save = checkpoint.save(home, session, state, "turn_pending")?
      written += first_save.bytes_written
      entries += first_save.entries_written
      snapshots += [{kind: "pending", messages: state.messages}]
      for round in range(rounds) {
        let call = step.ToolCall(id: f"call-{round}", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
        let reply = step.Reply(text: "", calls: [call], inputs: 3, outputs: 2, accounted: true, limited: false)
        state = step.settle(state, f"submit:{state.step}", .Applied(reply))?
        let effect_save = checkpoint.save(home, session, state, "effect_pending")?
        written += effect_save.bytes_written
        entries += effect_save.entries_written
        snapshots += [{kind: "effect", messages: state.messages}]
        let output_text = f"{big}-{round}"
        let outcome = step.ToolOutcome({path: "note.txt"}, true, output_text)
        state = step.settle(state, f"tool:call-{round}", .Applied(outcome))?
        let pending_save = checkpoint.save(home, session, state, "turn_pending")?
        written += pending_save.bytes_written
        entries += pending_save.entries_written
        snapshots += [{kind: "pending", messages: state.messages}]
      }
      let final_reply = step.Reply(text: "done reading", calls: [], inputs: 5, outputs: 4, accounted: true, limited: false)
      state = step.settle(state, f"submit:{state.step}", .Applied(final_reply))?
      let pending_before_commit = checkpoint.load(home, session, true)?
      assert pending_before_commit.checkpoint.call_status.count_chars() == state.calls.len()
      let committed = checkpoint.commit(home, session, state)?
      written += committed.bytes_written
      entries += committed.entries_written
      snapshots += [{kind: "finish", messages: state.messages}]
      let loaded = checkpoint.load(home, session, false)?
      assert loaded.messages.len() == state.messages.len()
      assert json.encode(loaded.messages)? == json.encode(state.messages)?
      assert loaded.checkpoint.count == state.messages.len() and loaded.committed.len() == state.messages.len()
      assert entries == state.messages.len()
      assert loaded.checkpoint.call_status == ""
      assert json.encode(loaded.checkpoint)?.byte_len() <= checkpoint.MAX_CHECKPOINT
      let journal_home = dir / "journal"
      journal_home.mkdir()
      let jsid = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      let journal = store.begin(journal_home, f"{work}", jsid, "omlx", "local-model", false)?
      let log_path = journal_home / "sessions/v2" / jsid / "log.jsonl"
      var journal_written = 0
      for item in snapshots {
        let fields = item.require(Map[Any])?
        let kind = fields.get("kind")?.require(Str)?
        let messages = fields.get("messages")?.require(List[Any])?
        if kind == "pending" {
          store.pending(journal, messages)
        } else if kind == "effect" {
          store.effect(journal, messages)
        } else {
          store.finish(journal, messages)
        }
        let log_text = log_path.read_text()?
        journal_written += log_text.byte_len()
      }
      assert written * 2 < journal_written
    }
  }
}

test continuation_checkpoint_crash_consistency {
  tempdir dir {
    cd (dir) {
      let policy: Map[Any] = {read: "allow", "*": "deny"}
      let config = make_config(policy, ["read_file"], 4, true, 1)?
      let home = dir / "home"
      home.mkdir()
      let session = "cccccccccccccccccccccccccccccccc"
      let checkpoint_path = home / f"sessions/v2/{session}/checkpoint.json"
      checkpoint.create(home, session, config)
      var state = step.begin(config, [], "first")?
      let first_save = checkpoint.save(home, session, state, "turn_pending")?
      assert first_save.entries_written == 1
      let checkpoint_before = checkpoint_path.read_text()?
      let call = step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let reply = step.Reply(text: "", calls: [call], inputs: 3, outputs: 2, accounted: true, limited: false)
      state = step.settle(state, f"submit:{state.step}", .Applied(reply))?
      let effect_save = checkpoint.save(home, session, state, "effect_pending")?
      assert effect_save.entries_written == 1
      checkpoint_path.write(checkpoint_before)
      let orphan_loaded = checkpoint.load(home, session, true)?
      assert orphan_loaded.messages.len() == 1 and orphan_loaded.checkpoint.count == 1
      let normal_blocked = match checkpoint.load(home, session, false) {
        Ok(_) => false
        Err(problem) => "pending session state" in problem.message
      }
      assert normal_blocked
      let restored = checkpoint.restore(orphan_loaded)?
      assert restored.phase == .NeedSubmit and restored.messages.len() == 1
      let aborted = checkpoint.abort(home, session)?
      assert aborted.bytes_written > 0 and aborted.checkpoint.pending == "none"
      let clean = checkpoint.load(home, session, false)?
      assert clean.messages.is_empty() and clean.checkpoint.count == 0
      var next_state = step.begin(config, [], "after")?
      let next_save = checkpoint.save(home, session, next_state, "turn_pending")?
      assert next_save.entries_written == 1
      let final_reply = step.Reply(text: "answer", calls: [], inputs: 1, outputs: 1, accounted: true, limited: false)
      let submit_advance = step.advance(next_state)?
      next_state = submit_advance.state
      let submit_effect = expect_submit(submit_advance.action)?
      next_state = step.settle(next_state, submit_effect.id, .Applied(final_reply))?
      let _ = checkpoint.commit(home, session, next_state)?
      let committed = checkpoint.load(home, session, false)?
      assert committed.committed.len() == 2 and committed.messages.len() == 2
      let head = committed.checkpoint.head
      let entry_path = home / f"sessions/v2/{session}/transcript/{head}.json"
      entry_path.write("{}")
      let corrupt_entry = match checkpoint.load(home, session, false) {
        Ok(_) => false
        Err(problem) => "corrupt transcript entry" in problem.message
      }
      assert corrupt_entry
      checkpoint_path.write("torn")
      let corrupt_checkpoint = checkpoint.load(home, session, false) is Err(_)
      assert corrupt_checkpoint
    }
  }
}

test continuation_interrupted_provider_and_unknown_tool {
  tempdir dir {
    cd (dir) {
      let policy: Map[Any] = {read: "allow", "*": "deny"}
      let listener = net.listen("127.0.0.1", 0)?
      let port = listener.port
      let config = make_config(policy, ["read_file"], 4, true, port)?
      let home = dir / "interrupted"
      home.mkdir()
      let session = "dddddddddddddddddddddddddddddddd"
      checkpoint.create(home, session, config)
      var state = step.begin(config, [], "read note")?
      let submit_advance = step.advance(state)?
      state = submit_advance.state
      let submit_effect = expect_submit(submit_advance.action)?
      let _ = checkpoint.save(home, session, state, "turn_pending")?
      let jobs = [0, 1] |> par-map(jobs: 2) { |index|
        if index == 0 {
          let bodies = serve_interrupted(listener)?
          "SERVER:" + json.encode(bodies)?
        } else {
          let result = exec.run_submit(submit_effect, null, null, null)
          match result {
            Ok(_) => "OK"
            Err(problem) => "ERR:" + problem.message
          }
        }
      } |> collect()
      assert "ERR:" in jobs[1]
      let interrupted_state = step.finish(state, .Cancelled, "")
      let interrupted_advance = step.advance(interrupted_state)?
      let interrupted_outcome = expect_finish(interrupted_advance.action)?
      assert interrupted_outcome.stop == .Cancelled
      let _ = checkpoint.abort(home, session)?
      let after_abort = checkpoint.load(home, session, false)?
      assert after_abort.messages.is_empty() and after_abort.committed.is_empty()
      let bodies = json.decode(jobs[0][7..])?.require(List[Any])?
      assert bodies.len() == 1

      let unknown_session = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
      let unknown_home = dir / "unknown"
      unknown_home.mkdir()
      checkpoint.create(unknown_home, unknown_session, config)
      var unknown_state = step.begin(config, [], "tool")?
      let unknown_submit_advance = step.advance(unknown_state)?
      unknown_state = unknown_submit_advance.state
      let unknown_submit = expect_submit(unknown_submit_advance.action)?
      let call = step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let reply = step.Reply(text: "", calls: [call], inputs: 2, outputs: 1, accounted: true, limited: false)
      unknown_state = step.settle(unknown_state, unknown_submit.id, .Applied(reply))?
      let tool_advance = step.advance(unknown_state)?
      unknown_state = tool_advance.state
      let tool_effect = expect_tool(tool_advance.action)?
      let _ = checkpoint.save(unknown_home, unknown_session, unknown_state, "effect_pending")?
      let pending_blocked = match checkpoint.load(unknown_home, unknown_session, false) {
        Ok(_) => false
        Err(problem) => "pending session state" in problem.message
      }
      assert pending_blocked
      let pending_saved = checkpoint.load(unknown_home, unknown_session, true)?
      let pending_state = checkpoint.restore(pending_saved)?
      assert pending_state.phase == .NeedTool and pending_state.pending.len() == 1
      assert pending_state.inflight == tool_effect.id
      let replay_failed = match step.advance(pending_state) {
        Ok(_) => false
        Err(problem) => "effect in flight" in problem.message
      }
      assert replay_failed
      let resolved = step.settle(pending_state, tool_effect.id, .Applied(step.ToolOutcome({path: "note.txt"}, true, "ok")))?
      assert resolved.phase == .NeedSubmit and resolved.inflight == null and resolved.step == 1
      let doubt_failed = match step.settle(pending_state, tool_effect.id, .Doubt("tool outcome unknown")) {
        Ok(_) => false
        Err(problem) => "unknown effect outcome" in problem.message
      }
      assert doubt_failed
      let submit_doubt_failed = match step.settle(pending_state, "submit:0", .Doubt("provider outcome unknown")) {
        Ok(_) => false
        Err(problem) => "effect mismatch" in problem.message or "unknown effect outcome" in problem.message
      }
      assert submit_doubt_failed
      let _ = checkpoint.abort(unknown_home, unknown_session)?
      let reset = checkpoint.load(unknown_home, unknown_session, false)?
      assert reset.messages.is_empty() and reset.committed.is_empty() and reset.checkpoint.pending == "none"
    }
  }
}

test continuation_pending_approval_and_cancellation {
  tempdir dir {
    cd (dir) {
      let work = dir.resolve()?
      (work / "note.txt").write("note body")
      let policy: Map[Any] = {read: "ask", "*": "deny"}
      let l1 = net.listen("127.0.0.1", 0)?
      let l2 = net.listen("127.0.0.1", 0)?
      let p1 = l1.port
      let p2 = l2.port
      let calls = [step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")]
      let responses1 = [tool_sse(calls)?, final_sse("approved reply", 8, 2)?]
      let responses2 = [tool_sse(calls)?, final_sse("denied reply", 8, 2)?]
      let home1 = dir / "approval-crash"
      let home2 = dir / "approval-deny"
      home1.mkdir()
      home2.mkdir()
      let jobs = [0, 1, 2, 3] |> par-map(jobs: 4) { |index|
        if index == 0 {
          "SERVER:" + json.encode(serve_script(l1, responses1)?)?
        } else if index == 1 {
          "SERVER:" + json.encode(serve_script(l2, responses2)?)?
        } else if index == 2 {
          let config = make_config(policy, ["read_file"], 4, true, p1)?
          let session = "ffffffffffffffffffffffffffffffff"
          checkpoint.create(home1, session, config)
          var state = step.begin(config, [], "approve note")?
          let submit_advance = step.advance(state)?
          state = submit_advance.state
          let submit_effect = expect_submit(submit_advance.action)?
          let _ = checkpoint.save(home1, session, state, "turn_pending")?
          let finding = exec.run_submit(submit_effect, null, null, null)?
          state = step.settle(state, submit_effect.id, finding)?
          let permission_advance = step.advance(state)?
          state = permission_advance.state
          let request = expect_permission(permission_advance.action)?
          let _ = checkpoint.save(home1, session, state, "effect_pending")?
          let crashed_blocked = match checkpoint.load(home1, session, false) {
            Ok(_) => false
            Err(problem) => "pending session state" in problem.message
          }
          assert crashed_blocked
          let reloaded = checkpoint.load(home1, session, true)?
          let restored = checkpoint.restore(reloaded)?
          assert restored.permission_id == request.id and restored.permission_decision == null
          let next_advance = step.advance(restored)?
          assert next_advance.state.permission_id == request.id
          let resumed_request = expect_permission(next_advance.action)?
          assert resumed_request.id == request.id
          let bypass_result = step.settle(next_advance.state, "tool:call-1", step.Applied(step.ToolOutcome({path: "note.txt"}, true, "bypass")))
          let bypass_failed = match bypass_result {
            Ok(_) => false
            Err(problem) => "permission request pending" in problem.message
          }
          assert bypass_failed
      var resumed = step.resolve_permission(next_advance.state, resumed_request.id, allow_decision())?
          let tool_advance = step.advance(resumed)?
          resumed = tool_advance.state
          let tool_effect = expect_tool(tool_advance.action)?
          let _ = checkpoint.save(home1, session, resumed, "effect_pending")?
          let host = children.prepare([], 8)?
          let tool_outcome = exec.run_tool(tool_effect, host)?
          children.close(host)
          resumed = step.settle(resumed, tool_effect.id, applied_finding(tool_outcome))?
          let submit_after = step.advance(resumed)?
          resumed = submit_after.state
          let second_submit = expect_submit(submit_after.action)?
          let _ = checkpoint.save(home1, session, resumed, "turn_pending")?
          let second_finding = exec.run_submit(second_submit, null, null, null)?
          resumed = step.settle(resumed, second_submit.id, second_finding)?
          let final_advance = step.advance(resumed)?
          resumed = final_advance.state
          let final_outcome = expect_finish(final_advance.action)?
          assert stop_label(final_outcome.stop) == "end_turn"
          let _ = checkpoint.commit(home1, session, resumed)?
          let loaded = checkpoint.load(home1, session, false)?
          let history_text = json.encode(loaded.committed)?
          assert loaded.committed.len() == 4 and "note body" in history_text
          "APPROVAL:" + json.encode({history: loaded.committed.len(), stop: stop_label(final_outcome.stop), permission: request.id})?
        } else {
          let config = make_config(policy, ["read_file"], 4, true, p2)?
          let result = drive(home2, "99999999999999999999999999999999", config, "deny note", true, true, ["deny"])?
          let text = json.encode(result)?
          assert "tool_permission_denied" in text
          "DENY:" + json.encode({permissions: result.get("permissions")?, stop: result.get("stop")?})?
        }
      } |> collect()
      let approval = json.decode(jobs[2][9..])?.require(Map[Any])?
      assert approval.get("history")? == 4 and approval.get("stop")? == "end_turn"
      let denied = json.decode(jobs[3][5..])?.require(Map[Any])?
      assert denied.get("permissions")? == 1 and denied.get("stop")? == "end_turn"

      let cancel_home = dir / "cancel"
      cancel_home.mkdir()
      let cancel_config = make_config(policy, ["read_file"], 4, true, 1)?
      let cancel_session = "77777777777777777777777777777777"
      checkpoint.create(cancel_home, cancel_session, cancel_config)
      var cancel_state = step.begin(cancel_config, [], "cancel me")?
      let _ = checkpoint.save(cancel_home, cancel_session, cancel_state, "turn_pending")?
      let cancelled = step.cancel(cancel_state)
      let cancel_advance = step.advance(cancelled)?
      let cancel_outcome = expect_finish(cancel_advance.action)?
      assert cancel_outcome.stop == .Cancelled
      let _ = checkpoint.abort(cancel_home, cancel_session)?
      let cancel_loaded = checkpoint.load(cancel_home, cancel_session, false)?
      assert cancel_loaded.messages.is_empty() and cancel_loaded.checkpoint.pending == "none"
      let _ = cancel_state
    }
  }
}


test continuation_validation_and_denial_regressions {
  tempdir dir {
    cd (dir) {
      let work = dir.resolve()?
      (work / "note.txt").write("note body")
      let host = children.prepare([], 8)?
      defer { children.close(host) }
      let deny_policy: Map[Any] = {read: "deny", "*": "deny"}
      let permissive = make_config({read: "allow", "*": "deny"}, ["read_file"], 4, false, 1)?
      let config = {...permissive, policy: deny_policy}
      var state = step.begin(config, [], "read note")?
      let submit_advance = step.advance(state)?
      state = submit_advance.state
      let submit_effect = expect_submit(submit_advance.action)?
      let call = step.ToolCall(id: "call-1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let reply = step.Reply(text: "", calls: [call], inputs: 1, outputs: 1, accounted: true, limited: false)
      state = step.settle(state, submit_effect.id, .Applied(reply))?
      let tool_advance = step.advance(state)?
      let tool_effect = expect_tool(tool_advance.action)?
      assert tool_effect.payload.get("decision")?.require(Str)? == "deny"
      let outcome = exec.run_tool(tool_effect, host)?
      assert !outcome.success and "tool_permission_denied" in outcome.text
      assert "note body" not in outcome.text

      let edit_policy: Map[Any] = {edit: "allow", shell: "allow", "*": "deny"}
      let tools_config = make_config(edit_policy, ["write_file", "shell"], 4, false, 1)?
      let malformed_calls = [
        step.ToolCall(id: "bad-edit", name: "write_file", arguments: "not-json"),
        step.ToolCall(id: "bad-shell", name: "shell", arguments: "not-json"),
      ]
      let malformed_reply = step.Reply(text: "", calls: malformed_calls, inputs: 1, outputs: 1, accounted: true, limited: false)
      var malformed = step.begin(tools_config, [], "bad")?
      let mal_advance = step.advance(malformed)?
      malformed = mal_advance.state
      let mal_submit = expect_submit(mal_advance.action)?
      malformed = step.settle(malformed, mal_submit.id, .Applied(malformed_reply))?
      let mal_tool = step.advance(malformed)?
      let mal_effect = expect_tool(mal_tool.action)?
      let mal_outcome = exec.run_tool(mal_effect, host)?
      assert !mal_outcome.success and "write_file arguments must be valid JSON" in mal_outcome.text
      malformed = step.settle(mal_tool.state, mal_effect.id, .Applied(mal_outcome))?
      let mal_tool_two = step.advance(malformed)?
      let mal_effect_two = expect_tool(mal_tool_two.action)?
      let mal_outcome_two = exec.run_tool(mal_effect_two, host)?
      assert !mal_outcome_two.success and "shell arguments must be valid JSON" in mal_outcome_two.text

      let history_config = make_config({read: "allow", "*": "deny"}, ["read_file"], 6, false, 1)?
      let home = dir / "history"
      home.mkdir()
      let session = "abababababababababababababababab"
      checkpoint.create(home, session, history_config)
      var first = step.begin(history_config, [], "first")?
      let first_submit_advance = step.advance(first)?
      first = first_submit_advance.state
      let first_submit = expect_submit(first_submit_advance.action)?
      let first_call = step.ToolCall(id: "call-h1", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let first_reply = step.Reply(text: "", calls: [first_call], inputs: 1, outputs: 1, accounted: true, limited: false)
      first = step.settle(first, first_submit.id, .Applied(first_reply))?
      let first_tool_advance = step.advance(first)?
      let first_tool = expect_tool(first_tool_advance.action)?
      let first_outcome = exec.run_tool(first_tool, host)?
      first = step.settle(first_tool_advance.state, first_tool.id, .Applied(first_outcome))?
      let first_final_advance = step.advance(first)?
      first = first_final_advance.state
      let first_final_submit = expect_submit(first_final_advance.action)?
      let first_final_reply = step.Reply(text: "first done", calls: [], inputs: 1, outputs: 1, accounted: true, limited: false)
      first = step.settle(first, first_final_submit.id, .Applied(first_final_reply))?
      let first_finish_advance = step.advance(first)?
      first = first_finish_advance.state
      let first_outcome_final = expect_finish(first_finish_advance.action)?
      assert stop_label(first_outcome_final.stop) == "end_turn"
      let _ = checkpoint.commit(home, session, first)?
      let committed = checkpoint.load(home, session, false)?
      assert committed.committed.len() == 4
      var second = step.begin(history_config, committed.committed, "second")?
      let second_submit_advance = step.advance(second)?
      second = second_submit_advance.state
      let second_submit = expect_submit(second_submit_advance.action)?
      let _ = checkpoint.save(home, session, second, "turn_pending")?
      let second_saved = checkpoint.load(home, session, true)?
      let second_restored = checkpoint.restore(second_saved)?
      assert second_restored.messages.len() == 5 and second_restored.calls.is_empty()
      assert second_restored.inflight == second_submit.id
      let second_replay_failed = match step.advance(second_restored) {
        Ok(_) => false
        Err(problem) => "effect in flight" in problem.message
      }
      assert second_replay_failed
      let _ = checkpoint.abort(home, session)?
      let committed_after = checkpoint.load(home, session, false)?
      let third = step.begin(history_config, committed_after.committed, "third")?
      let third_submit_advance = step.advance(third)?
      let third_submit = expect_submit(third_submit_advance.action)?
      let third_call = step.ToolCall(id: "call-h2", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let third_reply = step.Reply(text: "", calls: [third_call], inputs: 1, outputs: 1, accounted: true, limited: false)
      var third_state = step.settle(third_submit_advance.state, third_submit.id, .Applied(third_reply))?
      let third_tool_advance = step.advance(third_state)?
      let third_tool = expect_tool(third_tool_advance.action)?
      let _ = checkpoint.save(home, session, third_tool_advance.state, "effect_pending")?
      let third_saved = checkpoint.load(home, session, true)?
      let third_restored = checkpoint.restore(third_saved)?
      assert third_restored.messages.len() == 6 and third_restored.pending.len() == 1
      assert third_restored.calls.is_empty()
      assert third_restored.inflight == third_tool.id
      let _ = checkpoint.abort(home, session)?
      let third_tool_result = exec.run_tool(third_tool, host)?
      third_state = step.settle(third_tool_advance.state, third_tool.id, .Applied(third_tool_result))?
      let round_call = step.ToolCall(id: "call-h3", name: "read_file", arguments: "{\"path\":\"note.txt\"}")
      let round_reply = step.Reply(text: "", calls: [round_call], inputs: 1, outputs: 1, accounted: true, limited: false)
      let round_submit_advance = step.advance(third_state)?
      let round_submit_effect = expect_submit(round_submit_advance.action)?
      third_state = step.settle(round_submit_advance.state, round_submit_effect.id, .Applied(round_reply))?
      let third_tool_advance2 = step.advance(third_state)?
      let third_tool2 = expect_tool(third_tool_advance2.action)?
      let _ = checkpoint.save(home, session, third_tool_advance2.state, "effect_pending")?
      let round_saved = checkpoint.load(home, session, true)?
      let round_restored = checkpoint.restore(round_saved)?
      assert round_restored.calls.len() == 1 and round_restored.calls[0] is Map[Any]
      assert round_restored.pending.len() == 1 and round_restored.pending[0].id == round_call.id
      assert round_restored.inflight == third_tool2.id
      let replay_blocked = match step.advance(round_restored) {
        Ok(_) => false
        Err(problem) => "effect in flight" in problem.message
      }
      assert replay_blocked
      let round_result = exec.run_tool(third_tool2, host)?
      let round_settled = step.settle(round_restored, third_tool2.id, .Applied(round_result))?
      assert round_settled.phase == .NeedSubmit and round_settled.step == 2 and round_settled.calls.len() == 2
      let _ = checkpoint.abort(home, session)?
    }
  }
}
