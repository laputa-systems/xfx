use fs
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

test continuation_discards_pending_submission_at_ready_boundary {
  tempdir dir {
    let id = "22222222222222222222222222222222"
    let workspace = f"{dir}/work"
    (dir / "work").mkdir()
    let first = store.begin(dir, workspace, id, "fixture", "loopback-model", false)?
    store.pending(first, messages("pending"))
    assert store.begin(dir, workspace, id, "fixture", "loopback-model", true) is Err(_)
    store.abort(first)
    let resumed = store.begin(dir, workspace, id, "fixture", "loopback-model", true)?
    let history = store.history(resumed)?
    assert history.is_empty()
    store.pending(resumed, messages("second"))
    store.finish(resumed, [{role: "user", content: "second"}, {role: "assistant", content: "done"}])
    assert store.history(resumed)?.len() == 2
  }
}

test continuation_discards_pending_effect_at_committed_boundary {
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
    store.abort(first)
    let resumed = store.begin(dir, workspace, id, "fixture", "loopback-model", true)?
    let history = store.history(resumed)?
    assert history.len() == 2
    assert json.encode(history[0])? == json.encode({role: "user", content: "first"})?
  }
}
