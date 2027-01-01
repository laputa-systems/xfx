use json
use session.observe
use session.store
use tui.screen

proc seed_two_turns(dir: Path, id: Str, workspace: Str) -> Result[List[Any], Error] {
  let s = store.begin(dir, workspace, id, "omlx", "local-model", false)?
  let first: List[Any] = [{role: "user", content: "first"}, {role: "assistant", content: "first reply"}]
  store.pending(s, [first[0]])
  store.finish(s, first, [{prompt_tokens: 12, output_tokens: 3}])
  let second: List[Any] = [@first, {role: "user", content: "second"}, {role: "assistant", content: "second reply"}]
  store.pending(s, [@first, second[2]])
  store.finish(s, second, [{prompt_tokens: 14, output_tokens: 4}])
  Ok(second)
}

proc compaction_row(prompt_tokens: Int, output_tokens: Int) -> List[Any] {
  let row: Map[Any] = {prompt_tokens: prompt_tokens, output_tokens: output_tokens, input_tokens: prompt_tokens, model: "local-model", purpose: "compaction"}
  [row]
}

test compaction_record_projects_effective_history_and_usage {
  tempdir dir {
    let id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let second = seed_two_turns(dir, id, workspace)?
    assert second.len() == 4
    let s = store.Store(home: dir, id:, workspace:, provider: "omlx", model: "local-model")
    assert store.history(s)?.len() == 4
    store.compact(s, store.CompactionRecord(summary: "SUMMARY TEXT", summarized: 4, model: "local-model", provider: "omlx", usage: compaction_row(20, 5)))
    let compacted = store.history(s)?
    assert compacted.len() == 1
    let summary = compacted[0].require(Map[Any])?
    assert summary.get("role")? == "user"
    let content = summary.get("content")?.require(Str)?
    assert content.starts_with(store.SUMMARY_PREFIX)
    assert "SUMMARY TEXT" in content
    let totals = store.committed(s)?
    assert totals.history.len() == 1
    assert totals.inputs == 46 and totals.outputs == 12
    # The statusline's totals leave the compaction request's tokens out.
    let shown = store.totals(s)?
    assert shown.inputs == 26 and shown.outputs == 7
    let log = (dir / f"sessions/v2/{id}/log.jsonl").read_text()?
    assert "\"kind\":\"turn_compacted\"" in log
    assert "first reply" in log and "second reply" in log
    let records = [json.decode(line)?.require(Map[Any])? for line in log.trim().lines()]
    let record = records[-1]
    assert record.get("kind")? == "turn_compacted"
    assert record.get("summary")? == "SUMMARY TEXT"
    assert record.get("summarized")? == 4
    assert record.get("through_seq")? == 5
    assert record.get("model")? == "local-model"
    assert record.get("provider")? == "omlx"
    let usage = record.get("usage")?.require(List[Any])?
    assert usage.len() == 1 and usage[0].require(Map[Any])?.get("purpose")? == "compaction"
    let next: List[Any] = [@compacted, {role: "user", content: "after"}, {role: "assistant", content: "after reply"}]
    store.pending(s, [@compacted, next[1]])
    store.finish(s, next, [{prompt_tokens: 8, output_tokens: 2}])
    let after = store.history(s)?
    assert after.len() == 3
    assert after[0].require(Map[Any])?.get("content")? == content
    assert after[1].require(Map[Any])?.get("content")? == "after"
    assert after[2].require(Map[Any])?.get("content")? == "after reply"
    let encoded = json.encode(after)?
    assert "first reply" not in encoded and "second reply" not in encoded
    let later = store.committed(s)?
    assert later.inputs == 54 and later.outputs == 14
    let shown_later = store.totals(s)?
    assert shown_later.inputs == 34 and shown_later.outputs == 9
  }
}

test compaction_can_keep_messages_after_the_summarized_prefix {
  tempdir dir {
    let id = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "omlx", "local-model", false)?
    let messages: List[Any] = [
      {role: "user", content: "one"},
      {role: "assistant", content: "two"},
      {role: "user", content: "three"},
      {role: "assistant", content: "four"},
    ]
    store.pending(s, [messages[0]])
    store.finish(s, messages)
    store.compact(s, store.CompactionRecord(summary: "PREFIX SUMMARY", summarized: 2, model: "local-model", provider: "omlx", usage: compaction_row(9, 1)))
    let history = store.history(s)?
    assert history.len() == 3
    assert history[0].require(Map[Any])?.get("role")? == "user"
    assert "PREFIX SUMMARY" in history[0].require(Map[Any])?.get("content")?.require(Str)?
    assert history[1].require(Map[Any])?.get("content")? == "three"
    assert history[2].require(Map[Any])?.get("content")? == "four"
  }
}

test compaction_refuses_empty_pending_and_invalid_counts {
  tempdir dir {
    let id = "cccccccccccccccccccccccccccccccc"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "omlx", "local-model", false)?
    assert store.compact(s, store.CompactionRecord(summary: "S", summarized: 1, model: "local-model", provider: "omlx", usage: [])) is Err(_)
    let messages: List[Any] = [{role: "user", content: "one"}, {role: "assistant", content: "two"}]
    store.pending(s, [messages[0]])
    assert store.compact(s, store.CompactionRecord(summary: "S", summarized: 1, model: "local-model", provider: "omlx", usage: [])) is Err(_)
    store.finish(s, messages)
    assert store.compact(s, store.CompactionRecord(summary: "S", summarized: 3, model: "local-model", provider: "omlx", usage: [])) is Err(_)
    assert store.compact(s, store.CompactionRecord(summary: "   ", summarized: 1, model: "local-model", provider: "omlx", usage: [])) is Err(_)
    store.pending(s, [@messages, {role: "user", content: "still pending"}])
    assert store.compact(s, store.CompactionRecord(summary: "S", summarized: 2, model: "local-model", provider: "omlx", usage: [])) is Err(_)
    store.abort(s)
    store.compact(s, store.CompactionRecord(summary: "S", summarized: 2, model: "local-model", provider: "omlx", usage: []))
    assert store.history(s)?.len() == 1
  }
}

test compaction_malformed_record_fails_closed {
  tempdir dir {
    let id = "dddddddddddddddddddddddddddddddd"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let s = store.begin(dir, workspace, id, "omlx", "local-model", false)?
    let messages: List[Any] = [{role: "user", content: "one"}, {role: "assistant", content: "two"}]
    store.pending(s, [messages[0]])
    store.finish(s, messages)
    let path = dir / f"sessions/v2/{id}/log.jsonl"
    let base = path.read_text()?
    let too_many: Map[Any] = {v: 1, seq: 4, ts: 1000, kind: "turn_compacted", summarized: 5, summary: "too many"}
    path.write_atomic(base + json.encode(too_many)? + "\n")
    assert store.history(s) is Err(_)
    let bad_sequence: Map[Any] = {v: 1, seq: 4, ts: 1000, kind: "turn_compacted", summarized: 1, through_seq: 9, summary: "bad sequence"}
    path.write_atomic(base + json.encode(bad_sequence)? + "\n")
    assert store.history(s) is Err(_)
    let missing_summary: Map[Any] = {v: 1, seq: 4, ts: 1000, kind: "turn_compacted", summarized: 1}
    path.write_atomic(base + json.encode(missing_summary)? + "\n")
    assert store.history(s) is Err(_)
    let empty_summary: Map[Any] = {v: 1, seq: 4, ts: 1000, kind: "turn_compacted", summarized: 1, summary: "  "}
    path.write_atomic(base + json.encode(empty_summary)? + "\n")
    assert store.history(s) is Err(_)
  }
}

test compaction_observation_reports_original_entries_summary_and_usage {
  tempdir dir {
    let id = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let second = seed_two_turns(dir, id, workspace)?
    let s = store.Store(home: dir, id:, workspace:, provider: "omlx", model: "local-model")
    store.compact(s, store.CompactionRecord(summary: "OBSERVED SUMMARY", summarized: 4, model: "local-model", provider: "omlx", usage: compaction_row(20, 5)))
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == 6
    assert entries[0].require(Map[Any])?.get("text")? == "first"
    assert entries[1].require(Map[Any])?.get("text")? == "first reply"
    assert entries[2].require(Map[Any])?.get("text")? == "second"
    assert entries[3].require(Map[Any])?.get("text")? == "second reply"
    let marker = entries[4].require(Map[Any])?
    assert marker.get("kind")? == "compaction"
    assert marker.get("text")? == "compacted 4 messages into a summary"
    assert marker.get("committed")? == true and marker.get("timestamp")? != null
    let summary = entries[5].require(Map[Any])?
    assert summary.get("kind")? == "summary"
    assert summary.get("text")? == "OBSERVED SUMMARY"
    assert summary.get("committed")? == true and summary.get("text_digest")? != null
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == 3
    let compact_row = usage[2].require(Map[Any])?
    assert compact_row.get("purpose")? == "compaction"
    assert compact_row.get("prompt_tokens")? == 20 and compact_row.get("output_tokens")? == 5
    let summary_message = store.summary_message("OBSERVED SUMMARY")
    let next: List[Any] = [summary_message, {role: "user", content: "after"}, {role: "assistant", content: "after reply"}]
    store.pending(s, [summary_message, next[1]])
    store.finish(s, next, [{prompt_tokens: 8, output_tokens: 2}])
    let observed_after = observe.observe_session(dir, id, null)?
    guard let updated = observed_after else { fail "missing observation" }
    let all = updated.get("entries")?.require(List[Any])?
    assert all.len() == 8
    assert all[4].require(Map[Any])?.get("kind")? == "compaction"
    assert all[5].require(Map[Any])?.get("kind")? == "summary"
    assert all[6].require(Map[Any])?.get("text")? == "after"
    assert all[7].require(Map[Any])?.get("text")? == "after reply"
    assert updated.get("usage")?.require(List[Any])?.len() == 4
    let _ = second
  }
}

test compaction_screen_applies_marker_and_usage {
  var state = screen.empty()
  state = screen.apply(state, .Settled(screen.EndTurn, 0, 20, 5, ""))
  state = screen.apply(state, .ContextCompacted(0))
  assert state.entries[-1] == screen.SuccessLine("Context compacted (0s)")
  # FX keeps the session totals and forgets the context size until the next turn.
  assert state.usage == screen.Usage(inputs: 20, outputs: 5, context: 0, known: true)
  assert !state.busy
  let single = screen.apply(screen.empty(), .ContextCompacted(1))
  assert single.entries == [screen.SuccessLine("Context compacted (1s)")]
  assert single.usage == screen.Usage(inputs: 0, outputs: 0, context: 0)
}
