use fs
use session.observe
use session.store

proc messages(label: Str) -> List[Any] {
  [{role: "user", content: label}]
}

test continuation_round_trip_at_committed_boundary {
  tempdir dir {
    let id = "11111111111111111111111111111111"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let first = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(first, messages("first"))
    store.finish(first, [{role: "user", content: "first"}, {role: "assistant", content: "reply"}])
    let reopened = store.begin(dir, workspace, id, "fixture", "loopback-model", true)?
    let history = store.history(reopened)?
    assert history.len() == 2
    assert json.encode(history[0])? == json.encode({role: "user", content: "first"})?
    assert json.encode(history[1])? == json.encode({role: "assistant", content: "reply"})?
  }
}

test continuation_resume_interrupts_pending_submission_at_ready_boundary {
  tempdir dir {
    let id = "22222222222222222222222222222222"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let first = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(first, messages("pending"))
    assert store.begin(dir, workspace, id, "fixture", "loopback-model", true) is Err(_)
    let resumed = store.begin(dir, workspace, id, "fixture", "loopback-model", true, true)?
    let history = store.history(resumed)?
    assert history.is_empty()
    let log = (dir / f"sessions/v2/{id}/log.jsonl").read_text()?
    assert "\"kind\":\"turn_interrupted\"" in log and "pending" in log and "\"reason\":\"interrupted\"" in log
    store.pending(resumed, messages("second"))
    store.finish(resumed, [{role: "user", content: "second"}, {role: "assistant", content: "done"}])
    assert store.history(resumed)?.len() == 2
    let reopened = store.begin(dir, workspace, id, "fixture", "loopback-model", true)?
    let settled = store.history(reopened)?
    assert settled.len() == 2 and settled[0].require(Map[Any])?.get("content")? == "second"
  }
}

test continuation_resume_interrupts_pending_effect_at_committed_boundary {
  tempdir dir {
    let id = "33333333333333333333333333333333"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let first = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(first, messages("first"))
    store.finish(first, [{role: "user", content: "first"}, {role: "assistant", content: "reply"}])
    store.pending(first, messages("second"))
    store.effect(first, [{role: "user", content: "first"}, {role: "assistant", content: "reply"}, {role: "user", content: "second"}, {role: "assistant", content: "", tool_calls: [{id: "call-1", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]}])
    assert store.begin(dir, workspace, id, "fixture", "loopback-model", true) is Err(_)
    let resumed = store.begin(dir, workspace, id, "fixture", "loopback-model", true, true)?
    let history = store.history(resumed)?
    assert history.len() == 2
    assert json.encode(history[0])? == json.encode({role: "user", content: "first"})?
    let observed = observe.observe_session(dir, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let lifecycle = doc.get("lifecycle")?.require(List[Any])?
    assert lifecycle.len() == 1 and lifecycle[0].require(Map[Any])?.get("kind")? == "interrupted"
    assert lifecycle[0].require(Map[Any])?.get("turn_id")? == 2
    let entries = doc.get("entries")?.require(List[Any])?
    let committed = [entry for entry in entries if entry.require(Map[Any])?.get("committed")? == true]
    let uncommitted = [entry for entry in entries if entry.require(Map[Any])?.get("committed")? == false]
    assert committed.len() == 2 and uncommitted.len() == 2
    assert uncommitted[0].require(Map[Any])?.get("text")? == "second"
    assert uncommitted[1].require(Map[Any])?.get("kind")? == "tool_call"
    assert uncommitted[1].require(Map[Any])?.get("call_id")? == "call-1"
  }
}
