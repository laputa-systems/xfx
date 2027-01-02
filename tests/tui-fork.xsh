##! Forking a session with subagents: `store.fork` pins the fork's origin and
##! `session.child.fork_children` copies the source's subagents at the fork point.

use json
use session.child
use session.store as store
use time

test fork_copies_subagents_at_the_fork_point {
  let workspace = "/tmp/fork-child-workspace"
  let source_id = "a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3a3"
  tempdir home {
    let source = store.begin(home, workspace, source_id, "omlx", "local-model", false)?
    # A completed child of the source, recorded before the source's first turn commits.
    let kid = "b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1"
    let kid_store = store.begin(home, workspace, kid, "omlx", "local-model", false)?
    store.pending(kid_store, [{role: "user", content: "child task"}])
    store.finish(kid_store, [{role: "user", content: "child task"}, {role: "assistant", content: "child answer"}], [{prompt_tokens: 2, output_tokens: 3}])
    let created = time.now()
    child.save(home, kid, child.ChildRecord(parent: source_id, owner: source_id, workspace: workspace, prompt: "child task",
      created_at: created, updated_at: created, model: "local-model", effort: "high", state: child.STATE_COMPLETED, mode: child.MODE_BACKGROUND,
      attempts: 1, result: child.make_result("child answer", 1, 2, 3), route: child.RouteTarget(provider: "omlx", model: "local-model", effort: "high"),
      route_status: child.ROUTE_SELECTED))?
    # A background child still running at the fork point: its open turn is copied as cancelled.
    let running = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
    let running_store = store.begin(home, workspace, running, "omlx", "local-model", false)?
    store.pending(running_store, [{role: "user", content: "long task"}])
    child.save(home, running, child.ChildRecord(parent: source_id, owner: source_id, workspace: workspace, prompt: "long task",
      created_at: time.now(), updated_at: time.now(), model: "local-model", effort: "low", state: child.STATE_RUNNING, mode: child.MODE_BACKGROUND,
      attempts: 1, run: child.ChildRun(pid: 1, start: "0", start_ms: 1), question: child.ChildQuestion(id: "q1", text: "which?", asked_at: 1),
      steers: [child.ChildSteer(id: "s1", text: "more", at: 1)], lease: "lease-x", worker: "w-1"))?
    # The source's turn commits after the children were recorded: the fork point includes them.
    store.pending(source, [{role: "user", content: "source prompt"}])
    store.finish(source, [{role: "user", content: "source prompt"}, {role: "assistant", content: "source answer"}], [{prompt_tokens: 4, output_tokens: 5}])
    # A child with no session journal has nothing to copy (FX's lost child).
    let lost = "b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3b3"
    child.save(home, lost, child.ChildRecord(parent: source_id, owner: source_id, workspace: workspace, prompt: "lost task",
      created_at: created, updated_at: created, model: "local-model", effort: "low", state: child.STATE_COMPLETED, mode: child.MODE_SYNC, attempts: 1))?

    let fork_id = "c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1"
    let source_store = store.Store(home: home, id: source_id, workspace: workspace, provider: "omlx", model: "local-model")
    let forked = store.fork(home, source_store, 1, fork_id, "source prompt", "local-model")?
    let kid_log = (home / f"sessions/v2/{kid}/log.jsonl").read_text()?
    let running_log = (home / f"sessions/v2/{running}/log.jsonl").read_text()?
    let copies = child.fork_children(home, source_id, fork_id, forked.cut_ts)?
    assert copies.len() == 2, f"expected the two copyable children, got {copies.len()}"
    # The source's children and their journals are untouched.
    assert (home / f"sessions/v2/{kid}/log.jsonl").read_text()? == kid_log
    assert (home / f"sessions/v2/{running}/log.jsonl").read_text()? == running_log
    guard let kept = child.load(home, kid)? else { fail "the source's completed child is gone" }
    assert kept.parent == source_id and kept.state == child.STATE_COMPLETED
    guard let kept_running = child.load(home, running)? else { fail "the source's running child is gone" }
    assert kept_running.state == child.STATE_RUNNING
    var done = ""
    var open = ""
    for copy in copies {
      assert copy.record.parent == fork_id and copy.record.owner == fork_id
      if copy.record.prompt == "child task" { done = copy.id }
      if copy.record.prompt == "long task" { open = copy.id }
    }
    assert !done.is_empty() and !open.is_empty(), "the copies do not name both children"
    let done_record = child.load(home, done)?
    guard let finished = done_record else { fail "copied child record is missing" }
    assert finished.state == child.STATE_COMPLETED and finished.mode == child.MODE_BACKGROUND and finished.effort == "high"
    assert finished.created_at == created and finished.attempts == 1
    if let result = finished.result { assert result.text == "child answer" and result.inputs == 2 } else { fail "the copy lost the child's result" }
    let copied_done = store.Store(home: home, id: done, workspace: workspace, provider: "omlx", model: "local-model")
    assert store.history(copied_done)?.len() == 2
    # The copy's first line names the source child and its last copied journal line.
    let kid_seq = kid_log.trim().lines().len()
    if let found = store.fork_origin(home, done)? {
      assert found.id == kid and found.seq == kid_seq, f"origin {found.id}@{found.seq} != {kid}@{kid_seq}"
    } else { fail "the copied child has no origin" }
    let open_record = child.load(home, open)?
    guard let stopped = open_record else { fail "copied running child is missing" }
    assert stopped.state == child.STATE_CANCELLED and stopped.error == null
    assert stopped.question == null and stopped.steers.len() == 0 and stopped.steer_count == 0
    assert stopped.lease == null and stopped.worker == null and stopped.run == null
    if let found = store.fork_origin(home, open)? {
      assert found.id == running and found.seq == 2, f"origin {found.id}@{found.seq} != {running}@2"
    } else { fail "the copied running child has no origin" }
    # The open turn ends cancelled, with its prompt, like FX's interrupted child copy; it is
    # not part of the child's committed history (`store.history`), as any cancelled turn is not.
    let open_turns = store.turns_of(home, open)?
    assert open_turns.len() == 1 and open_turns[0].status == "cancelled", f"open turns {open_turns.len()}"
    assert open_turns[0].messages.len() == 1
    let open_store = store.Store(home: home, id: open, workspace: workspace, provider: "omlx", model: "local-model")
    assert store.history(open_store)?.len() == 0
    # The fork's own children are its copies; the source keeps its own.
    assert child.children_at(home, fork_id, forked.cut_ts)?.len() == 2
    assert child.children_at(home, source_id, forked.cut_ts)?.len() == 3
    # A child created after the fork point stays out, and a fork of the fork copies its copies.
    time.sleep(time.millis(3))
    let late = "b4b4b4b4b4b4b4b4b4b4b4b4b4b4b4b4"
    child.save(home, late, child.ChildRecord(parent: fork_id, owner: fork_id, workspace: workspace, prompt: "late task",
      created_at: time.now(), updated_at: time.now(), model: "local-model", effort: "low", state: child.STATE_COMPLETED, mode: child.MODE_SYNC, attempts: 1))?
    let fork2_id = "c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2"
    let fork_store = store.Store(home: home, id: fork_id, workspace: workspace, provider: "omlx", model: "local-model")
    let again = store.fork(home, fork_store, 1, fork2_id, "source prompt (fork)", "local-model")?
    let copies2 = child.fork_children(home, fork_id, fork2_id, again.cut_ts)?
    assert copies2.len() == 2, f"expected the fork's two copies, got {copies2.len()}"
    var seen_done = false
    for copy in copies2 {
      assert copy.record.parent == fork2_id
      if copy.record.prompt == "child task" {
        seen_done = true
        if let found = store.fork_origin(home, copy.id)? { assert found.id == done } else { fail "the fork of the fork lost the copy's origin" }
      }
    }
    assert seen_done, "the fork of the fork did not copy the copied child"
  }
}
