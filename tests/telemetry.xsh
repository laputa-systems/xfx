use bytes
use json
use net
use permission.mode as pmode
use permission.rules as permission
use session.checkpoint
use session.observe
use session.store
use turn.exec
use turn.step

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

proc sse(rows: List[Any]) -> Result[Str, Error] {
  let parts = [f"data: {json.encode(row)?}" for row in rows]
  Ok(parts.join("\n\n") + "\n\ndata: [DONE]\n\n")
}

proc final_stream(id: Str, text: Str, usage: Map[Any]) -> Result[Str, Error] {
  sse([
    {id: id, model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: text}, finish_reason: null}]},
    {id: id, model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
    {id: id, model: "local-model", choices: [], usage: usage},
  ])
}

proc config_for(port: Int, model: Str, system: Str, effort: Str) -> step.Config {
  let policy: Map[Any] = {read: "allow", "*": "deny"}
  let rules = permission.decode(policy.get("read") ?? "deny")
  step.Config(session: "11111111111111111111111111111111", workspace: "/workspace", provider: "omlx", route: "local",
    url: f"http://127.0.0.1:{port}/v1", model:, effort:, timeout_ms: 10000, steps: 4, interactive: true, system:,
    tools: [], policy:, permission_mode: pmode.Ask, rules:, extra_tools: [])
}

proc expect_submit(action: step.Action) -> Result[step.Effect, Error] {
  if let .Submit(effect) = action {
    Ok(effect)
  } else {
    Err(error.failure("expected submit action"))
  }
}

proc turn(home: Path, session: Str, config: step.Config, prompt: Str) -> Result[step.State, Error] {
  let opened = checkpoint.load(home, session, false)?
  var state = step.begin(config, opened.committed, prompt)?
  loop {
    let advanced = step.advance(state)?
    state = advanced.state
    match advanced.action {
      step.Submit(effect) => {
        let _ = checkpoint.save(home, session, state, "turn_pending")?
        let finding = exec.run_submit(effect, null, null, null)?
        state = step.settle(state, effect.id, finding)?
      }
      step.Permission(_) => fail "unexpected permission"
      step.Tool(_) => fail "unexpected tool"
      step.Finish(_) => {
        let _ = checkpoint.commit(home, session, state)?
        return Ok(state)
      }
    }
  }
}

test cache_epoch_tracks_prefix_identity {
  let base = config_for(1, "model-a", "system-a", "low")
  let epoch = step.cache_epoch(base)
  assert epoch.starts_with("e1-") and epoch.count_chars() == 15
  assert step.cache_epoch(config_for(1, "model-a", "system-a", "low")) == epoch
  assert step.cache_epoch(config_for(1, "model-b", "system-a", "low")) != epoch
  assert step.cache_epoch(config_for(1, "model-a", "system-b", "low")) != epoch
  assert step.cache_epoch(config_for(1, "model-a", "system-a", "high")) != epoch
  let changed = {...base, tools: ["read_file"]}
  assert step.cache_epoch(changed) != epoch
  let digest = step.prefix_hash(base)
  assert digest.count_chars() == 64 and digest.starts_with(epoch.byte_slice(3, length: 12))
  assert step.prefix_hash(config_for(1, "model-a", "system-a", "low")) == digest
  assert step.prefix_hash(config_for(1, "model-a", "system-a", "high")) != digest
  assert step.prefix_hash(changed) != digest
}

test provider_identity_and_cache_telemetry_flow_through_checkpoint_and_observation {
  tempdir dir {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let session = "11111111111111111111111111111111"
    let config = config_for(port, "local-model", "system prompt", "low")
    checkpoint.create(dir, session, config)
    let first_usage: Map[Any] = {prompt_tokens: 20, completion_tokens: 5, prompt_tokens_details: {cached_tokens: 12}, completion_tokens_details: {reasoning_tokens: 2}}
    let second_usage: Map[Any] = {prompt_tokens: 30, completion_tokens: 4, prompt_tokens_details: {cached_tokens: 18, cache_write_tokens: 4}, prompt_cache_hit_tokens: 99}
    let first = final_stream("resp-1", "first answer", first_usage)?
    let second = final_stream("resp-2", "second answer", second_usage)?
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let _ = answer(listener, first)?
        let _ = answer(listener, second)?
        "served"
      } else {
        let one = turn(dir, session, config, "first prompt")?
        let two = turn(dir, session, config, "second prompt")?
        json.encode({first_rows: one.usage.len(), second_rows: two.usage.len()})?
      }
    }
    let client = jobs[1]?
    assert "\"first_rows\":1" in client and "\"second_rows\":1" in client
    let saved = checkpoint.load(dir, session, false)?
    assert saved.checkpoint.usage.len() == 2
    assert saved.checkpoint.request_id == "resp-2" and saved.checkpoint.committed_request_id == "resp-2"
    assert saved.checkpoint.cache_epoch == step.cache_epoch(config)
    assert saved.checkpoint.aborted_usage.is_empty() and saved.checkpoint.pending_usage.is_empty()
    let row = saved.checkpoint.usage[0].require(Map[Any])?
    assert row.get("request_id")? == "resp-1"
    assert row.get("model")? == "local-model" and row.get("effort")? == "low"
    assert row.get("model_observed")? == "local-model" and row.get("effort_observed")? == null
    assert row.get("purpose")? == "primary" and row.get("status")? == "completed"
    assert row.get("input_tokens")? == 8 and row.get("prompt_tokens")? == 20 and row.get("output_tokens")? == 5
    assert row.get("cache_read_tokens")? == 12 and row.get("reasoning_tokens")? == 2
    assert row.get("cache_write_tokens")? == null
    assert row.get("cache_epoch")? == step.cache_epoch(config)
    assert row.get("prefix_hash")? == step.prefix_hash(config)
    let unknown = row.get("unknown")?.require(List[Any])?
    assert "cache_write_tokens" in unknown and "effort_observed" in unknown
    assert "cache_read_tokens" not in unknown and "request_id" not in unknown and "model_observed" not in unknown
    let second_row = saved.checkpoint.usage[1].require(Map[Any])?
    assert second_row.get("request_id")? == "resp-2" and second_row.get("cache_read_tokens")? == 18
    assert second_row.get("input_tokens")? == 12 and second_row.get("prompt_tokens")? == 30 and second_row.get("cache_write_tokens")? == 4
    let observed = observe.observe_session(dir, session, null)?
    guard let doc = observed else { fail "missing observation" }
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 2
    assert usage[0].require(Map[Any])?.get("request_id")? == "resp-1"
    assert usage[1].require(Map[Any])?.get("cache_read_tokens")? == 18
    assert doc.get("entries")?.require(List[Any])?.len() == 4
  }
}

test pending_usage_is_marked_interrupted_and_abort_keeps_it_aborted {
  tempdir dir {
    let listener = net.listen("127.0.0.1", 0)?
    let port = listener.port
    let session = "22222222222222222222222222222222"
    let config = config_for(port, "local-model", "", "low")
    checkpoint.create(dir, session, config)
    let response_text = final_stream("resp-pending", "answer", {prompt_tokens: 9, completion_tokens: 2})?
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let _ = answer(listener, response_text)?
        "served"
      } else {
        let opened = checkpoint.load(dir, session, false)?
        var state = step.begin(config, opened.committed, "prompt")?
        let advanced = step.advance(state)?
        state = advanced.state
        let effect = expect_submit(advanced.action)?
        let _ = checkpoint.save(dir, session, state, "turn_pending")?
        let finding = exec.run_submit(effect, null, null, null)?
        state = step.settle(state, effect.id, finding)?
        let pending_save = checkpoint.save(dir, session, state, "turn_pending")?
        let pending_marks = json.encode(pending_save.checkpoint.pending_usage)?
        guard let pending_doc = observe.observe_session(dir, session, null)? else { fail "missing pending observation" }
        let pending_usage = pending_doc.get("usage")?.require(List[Any])?
        let pending_row = pending_usage[0].require(Map[Any])?
        assert pending_row.get("purpose")? == "interrupted" and pending_row.get("status")? == "interrupted"
        assert pending_row.get("request_id")? == "resp-pending"
        assert pending_save.checkpoint.usage.is_empty() and "resp-pending" in pending_marks
        let aborted = checkpoint.abort(dir, session)?
        assert aborted.checkpoint.usage.is_empty()
        assert aborted.checkpoint.pending_usage.is_empty()
        assert aborted.checkpoint.aborted_usage.len() == 1
        assert aborted.checkpoint.request_id == null and aborted.checkpoint.committed_request_id == null
        let row = aborted.checkpoint.aborted_usage[0].require(Map[Any])?
        assert row.get("purpose")? == "aborted" and row.get("status")? == "aborted"
        assert row.get("input_tokens")? == 9 and row.get("prompt_tokens")? == 9 and row.get("output_tokens")? == 2
        assert row.get("cache_read_tokens")? == null and row.get("model_observed")? == "local-model"
        let pending_unknown = row.get("unknown")?.require(List[Any])?
        assert "cache_read_tokens" in pending_unknown and "effort_observed" in pending_unknown
        guard let after_doc = observe.observe_session(dir, session, null)? else { fail "missing aborted observation" }
        let after_usage = after_doc.get("usage")?.require(List[Any])?
        assert after_usage.len() == 1 and after_usage[0].require(Map[Any])?.get("status")? == "aborted"
        "checked"
      }
    }
    assert jobs[1]? == "checked"
  }
}

test conflicting_response_identity_and_cache_usage_are_rejected {
  let listener = net.listen("127.0.0.1", 0)?
  let port = listener.port
  let config = config_for(port, "local-model", "", "low")
    let conflicting_ids = sse([
      {id: "resp-a", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "hi"}, finish_reason: null}]},
      {id: "resp-b", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
      {id: "resp-b", model: "local-model", choices: [], usage: {prompt_tokens: 3, completion_tokens: 1}},
    ])?
    let conflicting_cache = sse([
      {id: "resp-c", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "hi"}, finish_reason: null}]},
      {id: "resp-c", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}], usage: {prompt_tokens: 3, completion_tokens: 1, prompt_tokens_details: {cached_tokens: 2}}},
      {id: "resp-c", model: "local-model", choices: [], usage: {prompt_tokens: 3, completion_tokens: 1, prompt_tokens_details: {cached_tokens: 1}}},
    ])?
    let excessive_cache = sse([
      {id: "resp-d", model: "local-model", choices: [{index: 0, delta: {role: "assistant", content: "hi"}, finish_reason: null}]},
      {id: "resp-d", model: "local-model", choices: [{index: 0, delta: {}, finish_reason: "stop"}]},
      {id: "resp-d", model: "local-model", choices: [], usage: {prompt_tokens: 3, completion_tokens: 1, prompt_tokens_details: {cached_tokens: 5}}},
    ])?
    let jobs = [0, 1] |> par-map(jobs: 2) { |index|
      if index == 0 {
        let _ = answer(listener, conflicting_ids)?
        let _ = answer(listener, conflicting_cache)?
        let _ = answer(listener, excessive_cache)?
        "served"
      } else {
        var state = step.begin(config, [], "prompt")?
        let first = step.advance(state)?
        state = first.state
        let first_effect = expect_submit(first.action)?
        let id_result = exec.run_submit(first_effect, null, null, null)
        assert id_result is Err(_)
        var second_state = step.begin(config, [], "prompt")?
        let second = step.advance(second_state)?
        second_state = second.state
        let second_effect = expect_submit(second.action)?
        let cache_result = exec.run_submit(second_effect, null, null, null)
        assert cache_result is Err(_)
        var third_state = step.begin(config, [], "prompt")?
        let third = step.advance(third_state)?
        third_state = third.state
        let third_effect = expect_submit(third.action)?
        let third_finding = exec.run_submit(third_effect, null, null, null)?
        let settled = step.settle(third_state, third_effect.id, third_finding)
        assert settled is Err(_)
        "rejected"
      }
    }
  assert jobs[1]? == "rejected"
}

test legacy_session_log_records_per_request_usage {
  tempdir dir {
    let session = "33333333333333333333333333333333"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, session, "fixture", "local-model", false)?
    let row: Map[Any] = {request_id: "resp-legacy", model: "local-model", model_observed: "local-model", effort: "low", effort_observed: null,
      purpose: "primary", turn_id: null, timestamp: null, input_tokens: 4, prompt_tokens: 7, output_tokens: 2,
      reasoning_tokens: null, cache_read_tokens: 3, cache_write_tokens: null, cache_epoch: "e1-000000000000", status: "completed",
      unknown: ["reasoning_tokens", "cache_write_tokens", "effort_observed"]}
    store.pending(s, [{role: "user", content: "go"}])
    store.finish(s, [{role: "user", content: "go"}, {role: "assistant", content: "ok"}], [row])
    let observed = observe.observe_session(dir, session, null)?
    guard let doc = observed else { fail "missing observation" }
    assert doc.get("session")?.require(Map[Any])?.get("provenance")? == "legacy"
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 1
    let found = usage[0].require(Map[Any])?
    assert found.get("request_id")? == "resp-legacy" and found.get("cache_read_tokens")? == 3
    assert found.get("cache_epoch")? == "e1-000000000000"
    let history = store.history(s)?
    assert history.len() == 2
  }
}
