##! Segmented session journals: rolling, identity, compaction, crash windows and fail-closed reads.

use bytes
use fs
use hash
use json
use session.observe
use session.store
use time
use tui.sessions

type SealedFile = {name: Str, text: Str}
type Sums = {inputs: Int, outputs: Int}
type Stats = {segments: Int, records: Int, commits: Int, compacted: Int, turns: Int, inputs: Int, outputs: Int, bytes: Int, created: Int, updated: Int}

proc sealed_dir(home: Path, id: Str) -> Path {
  home / f"sessions/v2/{id}/segments"
}

proc active_path(home: Path, id: Str) -> Path {
  home / f"sessions/v2/{id}/log.jsonl"
}

proc sealed_names(home: Path, id: Str) -> Result[List[Str], Error] {
  let dir = sealed_dir(home, id)
  return Ok([]) unless dir.exists() ?? false
  Ok([entry.name for entry in fs.children(dir, ordered: true)?])
}

proc sealed_files(home: Path, id: Str) -> Result[List[SealedFile], Error] {
  let dir = sealed_dir(home, id)
  Ok([SealedFile(name:, text: (dir / name).read_text()?) for name in sealed_names(home, id)?])
}

proc journal_texts(home: Path, id: Str) -> Result[List[Str], Error] {
  var texts = [item.text for item in sealed_files(home, id)?]
  let active = active_path(home, id)
  if active.exists() ?? false {
    texts += [active.read_text()?]
  }
  Ok(texts)
}

proc digest_text(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

proc active_size(home: Path, id: Str) -> Result[Int, Error] {
  let info = active_path(home, id).metadata()?
  Ok(info.size)
}

proc usage_sums(rows: List[Any]) -> Result[Sums, Error] {
  var inputs = 0
  var outputs = 0
  for value in rows {
    let row = value.require(Map[Any])?
    inputs += row.get("prompt_tokens")?.require(Int)?
    outputs += row.get("output_tokens")?.require(Int)?
  }
  Ok(Sums(inputs:, outputs:))
}

proc inspect_journal(home: Path, id: Str, workspace: Str) -> Result[Stats, Error] {
  let texts = journal_texts(home, id)?
  var seq = 0
  var commits = 0
  var compacted = 0
  var turns = 0
  var inputs = 0
  var outputs = 0
  var total = 0
  var created = 0
  var updated = 0
  var segments = 0
  for text in texts {
    segments += 1
    assert text.ends_with("\n"), "segment is not newline terminated"
    total += text.byte_len()
    assert text.byte_len() <= store.MAX_LOG, f"segment {segments} is {text.byte_len()} bytes"
    let lines = text.trim().lines()
    let head = json.decode(lines[0])?.require(Map[Any])?
    assert head.get("v")? == 1 and head.get("kind")? == "session_created"
    assert head.get("id")? == id and head.get("workspace")? == workspace
    assert head.get("role")? == "root" and head.get("provider")? == "omlx" and head.get("model")? == "local-model"
    for line in lines {
      let record = json.decode(line)?.require(Map[Any])?
      seq += 1
      let actual_seq = record.get("seq")?.require(Int)?
      assert actual_seq == seq, f"sequence gap in segment {segments}: expected {seq}, got {actual_seq}"
      let kind = record.get("kind")?.require(Str)?
      let stamp = record.get("ts")?.require(Int)?
      if segments == 1 and seq == 1 { created = stamp }
      updated = stamp
      if kind == "turn_committed" {
        commits += 1
        turns += 1
        let actual_turn = record.get("turn")?.require(Int)?
        assert actual_turn == turns, f"turn {actual_turn} after {turns}"
        let sums = usage_sums(record.get("usage")?.require()?)?
        inputs += sums.inputs
        outputs += sums.outputs
      } else if kind == "turn_compacted" {
        compacted += 1
        let sums = usage_sums(record.get("usage")?.require()?)?
        inputs += sums.inputs
        outputs += sums.outputs
      }
    }
  }
  Ok(Stats(segments:, records: seq, commits:, compacted:, turns:, inputs:, outputs:, bytes: total, created:, updated:))
}

proc commit_turn(s: store.Store, history: List[Any], prompt_content: Str, reply_content: Str, usage_in: Int, usage_out: Int) -> Result[List[Any], Error] {
  let prompt: Map[Any] = {role: "user", content: prompt_content}
  let reply: Map[Any] = {role: "assistant", content: reply_content}
  store.pending(s, [@history, prompt])
  let next = [@history, prompt, reply]
  store.finish(s, next, [{prompt_tokens: usage_in, output_tokens: usage_out, purpose: "primary"}])
  Ok(next)
}

proc compact_turn(s: store.Store, summarized: Int, label: Str) {
  store.compact(s, store.CompactionRecord(summary: f"summary {label}", summarized:, model: "local-model", provider: "omlx", usage: [{prompt_tokens: 5, output_tokens: 1, purpose: "compaction"}]))
  Ok(())
}

proc restore_files(home: Path, id: Str, files: List[SealedFile], active: Str) {
  let dir = sealed_dir(home, id)
  if !(dir.exists() ?? false) {
    dir.mkdir()
  }
  let keep = [item.name for item in files]
  for entry in fs.children(dir, ordered: true)? {
    if !(entry.name in keep) {
      let _ = (dir / entry.name).remove()
    }
  }
  for item in files {
    (dir / item.name).write(item.text)
  }
  active_path(home, id).write(active)
  Ok(())
}

test journal_segments_roll_preserve_identity_and_history {
  tempdir home {
    let workspace = f"{home}/work"
    (home / "work").mkdir()
    let id = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
    let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
    let chunk = "A".repeat(120000)?
    var history = []
    var sealed_digests: Map[Any] = {}
    for turn in range(1, 7) {
      let next = commit_turn(s, history, f"{turn}:{chunk}", f"reply {turn}", 100 + turn, 10 + turn)?
      assert active_size(home, id)? <= store.MAX_LOG, f"active segment exceeds MAX_LOG at turn {turn}"
      compact_turn(s, next.len(), f"of turn {turn}")
      assert active_size(home, id)? <= store.MAX_LOG
      history = [store.summary_message(f"summary of turn {turn}")]
      for name in sealed_names(home, id)? {
        let digest = digest_text((sealed_dir(home, id) / name).read_text()?)
        if name in sealed_digests {
          assert sealed_digests.get(name)? == digest, f"sealed segment {name} changed"
        } else {
          sealed_digests[name] = digest
        }
      }
    }
    let names = sealed_names(home, id)?
    assert names.len() > 1, f"expected several sealed segments, got {names.len()}"
    assert names[0] == "000001.jsonl" and names[-1] == f"{names.len():06}.jsonl"
    let stats = inspect_journal(home, id, workspace)?
    assert stats.segments == names.len() + 1
    assert stats.commits == 6 and stats.compacted == 6 and stats.turns == 6
    assert stats.turns == stats.commits
    let committed = store.committed(s)?
    assert committed.inputs == stats.inputs and committed.outputs == stats.outputs
    assert committed.bytes == stats.bytes
    assert committed.history.len() == 1
    let summary_text = committed.history[0].require(Map[Any])?.get("content")?.require(Str)?
    assert summary_text.starts_with(store.SUMMARY_PREFIX) and "summary of turn 6" in summary_text
    assert store.history(s)?.len() == 1
    let inspected = store.inspect(home, id)?
    assert inspected.id == id and inspected.workspace == workspace
    assert inspected.provider == "omlx" and inspected.model == "local-model"
    assert inspected.created == stats.created and inspected.updated == stats.updated
    assert inspected.turns == 6 and inspected.messages == 1 and inspected.life is .Settled
    let observed = observe.observe_session(home, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    let entry_kinds = [entry.require(Map[Any])?.get("kind")?.require(Str)? for entry in entries]
    let expected = collect {
      for _ in range(1, 7) {
        yield "message"
        yield "message"
        yield "compaction"
        yield "summary"
      }
    }
    assert entry_kinds == expected, entry_kinds.join(",")
    assert entries[0].require(Map[Any])?.get("truncated")? == true
    assert entries[0].require(Map[Any])?.get("text")?.require(Str)?.starts_with("1:AAA") == true
    assert entries[2].require(Map[Any])?.get("text")? == "compacted 2 messages into a summary"
    assert entries[3].require(Map[Any])?.get("text")? == "summary of turn 1"
    assert entries[6].require(Map[Any])?.get("text")? == "compacted 3 messages into a summary"
    assert entries[7].require(Map[Any])?.get("text")? == "summary of turn 2"
    let usage = doc.get("usage")?.require(List[Any])?
    let purposes = [row.require(Map[Any])?.get("purpose")?.require(Str)? for row in usage]
    let expected_purposes = collect {
      for _ in range(1, 7) {
        yield "primary"
        yield "compaction"
      }
    }
    assert purposes == expected_purposes, purposes.join(",")
    let sums = usage_sums(usage)?
    assert sums.inputs == stats.inputs and sums.outputs == stats.outputs
    let session = doc.get("session")?.require(Map[Any])?
    assert session.get("id")? == id and session.get("provenance")? == "legacy"
    assert session.get("created_at")? == stats.created and session.get("updated_at")? == stats.updated
    assert doc.get("tool_calls")?.require(List[Any])?.is_empty() == true
    assert doc.get("lifecycle")?.require(List[Any])?.is_empty() == true
    let resumed = store.begin(home, workspace, id, "omlx", "local-model", true)?
    let resumed_totals = store.committed(resumed)?
    assert resumed_totals.inputs == committed.inputs and resumed_totals.outputs == committed.outputs
    assert resumed_totals.history.len() == 1
    let follow_up: List[Any] = [@resumed_totals.history, {role: "user", content: "after roll"}]
    assert store.project_submit(resumed, follow_up)? <= store.MAX_LOG
    assert store.project_turn(resumed, follow_up)? <= store.MAX_LOG
    let after = commit_turn(resumed, resumed_totals.history, "after roll", "after reply", 7, 2)?
    assert after.len() == 3
    assert active_size(home, id)? <= store.MAX_LOG
    for name in names {
      assert digest_text((sealed_dir(home, id) / name).read_text()?) == sealed_digests.get(name)?, f"sealed segment {name} changed after resume"
    }
    let final_stats = inspect_journal(home, id, workspace)?
    assert final_stats.commits == 7 and final_stats.turns == 7
    assert store.inspect(home, id)?.turns == 7
  }
}

test journal_segments_span_megabytes_of_activity {
  tempdir home {
    let workspace = f"{home}/work"
    (home / "work").mkdir()
    let id = "b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2"
    let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
    let chunk = "M".repeat(128000)?
    let turns = 48
    var history = []
    var content_bytes = 0
    var max_active = 0
    var sealed_digests: Map[Any] = {}
    var names_seen = []
    let started = time.monotonic()?
    for turn in range(1, turns + 1) {
      let prompt = f"{turn}:{chunk}"
      content_bytes += prompt.byte_len()
      let next = commit_turn(s, history, prompt, f"short reply {turn}", 100 + turn, 10 + turn)?
      assert active_size(home, id)? <= store.MAX_LOG, f"active segment exceeds MAX_LOG at turn {turn}"
      compact_turn(s, next.len(), f"of turn {turn}")
      let active = active_size(home, id)?
      assert active <= store.MAX_LOG, f"active segment {active} exceeds MAX_LOG after compaction at turn {turn}"
      if active > max_active { max_active = active }
      history = [store.summary_message(f"summary of turn {turn}")]
      for name in sealed_names(home, id)? {
        if !(name in names_seen) {
          names_seen += [name]
          sealed_digests[name] = digest_text((sealed_dir(home, id) / name).read_text()?)
        }
      }
    }
    let elapsed_ms = (time.monotonic()? - started) / 1000000
    let names = sealed_names(home, id)?
    let texts = journal_texts(home, id)?
    var journal_bytes = 0
    for text in texts { journal_bytes += text.byte_len() }
    assert content_bytes > 6000000, f"content only {content_bytes} bytes"
    assert journal_bytes > 8388608, f"journal only {journal_bytes} bytes"
    assert names.len() > 8, f"expected many sealed segments, got {names.len()}"
    assert max_active <= store.MAX_LOG and max_active > 300000
    for name in names {
      assert digest_text((sealed_dir(home, id) / name).read_text()?) == sealed_digests.get(name)?, f"sealed segment {name} changed"
    }
    let stats = inspect_journal(home, id, workspace)?
    assert stats.segments == names.len() + 1
    assert stats.commits == turns and stats.turns == turns and stats.compacted == turns
    assert stats.bytes == journal_bytes
    let committed = store.committed(s)?
    assert committed.inputs == stats.inputs and committed.outputs == stats.outputs
    assert committed.bytes == journal_bytes
    assert committed.history.len() == 1
    assert "summary of turn 48" in committed.history[0].require(Map[Any])?.get("content")?.require(Str)?
    let inspected = store.inspect(home, id)?
    assert inspected.turns == turns and inspected.messages == 1
    assert inspected.life is .Settled and inspected.created == stats.created and inspected.updated == stats.updated
    let observed = observe.observe_session(home, id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    assert entries.len() == turns * 4, f"entries {entries.len()}"
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == turns * 2, f"usage rows {usage.len()}"
    let sums = usage_sums(usage)?
    assert sums.inputs == stats.inputs and sums.outputs == stats.outputs
    assert sums.inputs == committed.inputs and sums.outputs == committed.outputs
    let session = doc.get("session")?.require(Map[Any])?
    assert session.get("created_at")? == stats.created and session.get("updated_at")? == stats.updated
    assert doc.get("lifecycle")?.require(List[Any])?.is_empty() == true
    print f"journal_segments megabytes elapsed_ms={elapsed_ms} journal_bytes={journal_bytes} content_bytes={content_bytes} segments={names.len()} max_active={max_active}"
  }
}

test journal_segments_compaction_spans_segments_and_rolls_before_the_record {
  tempdir home {
    let workspace = f"{home}/work"
    (home / "work").mkdir()
    let id = "c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3"
    let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
    let big_one = "P".repeat(100000)?
    let big_two = "Q".repeat(100000)?
    let first: List[Any] = [{role: "user", content: big_one}, {role: "assistant", content: "first reply"}]
    store.pending(s, [first[0]])
    store.finish(s, first, [{prompt_tokens: 11, output_tokens: 2, purpose: "primary"}])
    assert sealed_names(home, id)?.is_empty() == true
    let second = commit_turn(s, first, big_two, "second reply", 12, 3)?
    let names = sealed_names(home, id)?
    assert names.len() == 1, f"expected one sealed segment, got {names.len()}"
    assert names[0] == "000001.jsonl"
    let sealed_text = (sealed_dir(home, id) / names[0]).read_text()?
    assert big_one in sealed_text and "first reply" in sealed_text
    assert !(big_two in sealed_text)
    # The compaction summarizes messages committed in the sealed segment and keeps the
    # tail committed in the active segment.
    store.compact(s, store.CompactionRecord(summary: "cross segment summary", summarized: 2, model: "local-model", provider: "omlx", usage: [{prompt_tokens: 5, output_tokens: 1, purpose: "compaction"}]))
    let history = store.history(s)?
    assert history.len() == 3
    let head_text = history[0].require(Map[Any])?.get("content")?.require(Str)?
    assert head_text.starts_with(store.SUMMARY_PREFIX) and "cross segment summary" in head_text
    assert history[1].require(Map[Any])?.get("content")? == big_two
    assert history[2].require(Map[Any])?.get("content")? == "second reply"
    let active_records = [json.decode(line)?.require(Map[Any])? for line in active_path(home, id).read_text()?.trim().lines()]
    let compact_record = active_records[-1]
    assert compact_record.get("kind")? == "turn_compacted" and compact_record.get("summarized")? == 2
    let compact_seq = compact_record.get("seq")?.require(Int)?
    let compact_through = compact_record.get("through_seq")?.require(Int)?
    assert compact_through == compact_seq - 1
    assert (sealed_dir(home, id) / names[0]).read_text()? == sealed_text
    let resumed = store.begin(home, workspace, id, "omlx", "local-model", true)?
    let resumed_totals = store.committed(resumed)?
    assert resumed_totals.history.len() == 3
    assert resumed_totals.inputs == 11 + 12 + 5 and resumed_totals.outputs == 2 + 3 + 1
    let stats = inspect_journal(home, id, workspace)?
    assert stats.compacted == 1 and stats.commits == 2

    # Rolling before a compaction record: fill the active segment close to MAX_LOG and
    # append a summary that no longer fits.
    let id_two = "c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4c4"
    let t = store.begin(home, workspace, id_two, "omlx", "local-model", false)?
    var current = []
    let filler = "x".repeat(3000)?
    loop {
      break when active_size(home, id_two)? > store.MAX_LOG - 12000
      let next = commit_turn(t, current, "p" + filler, "r", 1, 1)?
      store.compact(t, store.CompactionRecord(summary: "s", summarized: next.len(), model: "local-model", provider: "omlx", usage: []))
      current = [store.summary_message("s")]
    }
    assert sealed_names(home, id_two)?.is_empty() == true
    let before_text = active_path(home, id_two).read_text()?
    let before_stats = inspect_journal(home, id_two, workspace)?
    let large_summary = "T".repeat(8000)?
    store.compact(t, store.CompactionRecord(summary: large_summary, summarized: current.len(), model: "local-model", provider: "omlx", usage: [{prompt_tokens: 9, output_tokens: 1, purpose: "compaction"}]))
    let rolled = sealed_names(home, id_two)?
    assert rolled == ["000001.jsonl"]
    assert (sealed_dir(home, id_two) / rolled[0]).read_text()? == before_text
    let fresh_active = active_path(home, id_two).read_text()?
    assert fresh_active.byte_len() <= store.MAX_LOG
    let fresh_lines = fresh_active.trim().lines()
    assert fresh_lines.len() == 2
    let header = json.decode(fresh_lines[0])?.require(Map[Any])?
    let record = json.decode(fresh_lines[1])?.require(Map[Any])?
    assert header.get("kind")? == "session_created" and record.get("kind")? == "turn_compacted"
    assert header.get("seq")? == before_stats.records + 1
    assert record.get("seq")? == before_stats.records + 2
    assert record.get("through_seq")? == before_stats.records
    assert record.get("summary")? == large_summary
    let rolled_history = store.history(t)?
    assert rolled_history.len() == 1
    assert "T".repeat(100)? in rolled_history[0].require(Map[Any])?.get("content")?.require(Str)?
    let rolled_stats = inspect_journal(home, id_two, workspace)?
    assert rolled_stats.commits == before_stats.commits and rolled_stats.compacted == before_stats.compacted + 1
    assert store.inspect(home, id_two)?.turns == before_stats.commits
    let follow = commit_turn(t, rolled_history, "post roll", "post roll reply", 4, 1)?
    assert follow.len() == 3
    assert store.history(t)?.len() == 3
  }
}

test journal_segments_crash_windows_self_heal_or_fail_closed {
  tempdir home {
    let workspace = f"{home}/work"
    (home / "work").mkdir()
    let id = "d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4"
    let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
    let chunk = "W".repeat(80000)?
    var history = []
    var turns = 0
    loop {
      break when sealed_names(home, id)?.len() >= 2 and turns >= 8
      turns += 1
      let next = commit_turn(s, history, f"{turns}:{chunk}", f"reply {turns}", 10 + turns, 2 + turns)?
      compact_turn(s, next.len(), f"of turn {turns}")
      history = [store.summary_message(f"summary of turn {turns}")]
    }
    let committed_before = store.committed(s)?
    let inspected_before = store.inspect(home, id)?
    let files_before = sealed_files(home, id)?
    let active_before = active_path(home, id).read_text()?
    let names_before = sealed_names(home, id)?
    assert names_before.len() == 2

    # Crash before the seal rename: the journal is the pre-roll state and is readable.
    let root = fs.open_root(home)?
    let sealed_three = fp"sessions/v2/{id}/segments/000003.jsonl".require(RelPath)?
    root.rename(from: fp"sessions/v2/{id}/log.jsonl".require()?, to: sealed_three)
    # Crash after the seal rename and before the new active log is created: the sealed
    # segments hold the settled history and reads succeed.
    assert !(active_path(home, id).exists() ?? false)
    let sealed_only = store.committed(s)?
    assert sealed_only.history.len() == committed_before.history.len()
    assert sealed_only.inputs == committed_before.inputs and sealed_only.outputs == committed_before.outputs
    assert sealed_only.bytes == committed_before.bytes
    let inspected_sealed = store.inspect(home, id)?
    assert inspected_sealed.turns == inspected_before.turns and inspected_sealed.life is .Settled
    let observed_sealed = observe.observe_session(home, id, null)?
    guard let sealed_doc = observed_sealed else { fail "observation failed in the roll window" }
    assert sealed_doc.get("usage")?.require(List[Any])?.len() == turns * 2
    let reopened = store.begin(home, workspace, id, "omlx", "local-model", true)?
    let reopened_totals = store.committed(reopened)?
    assert reopened_totals.inputs == committed_before.inputs and reopened_totals.history.len() == 1
    let sealed_only_stats = inspect_journal(home, id, workspace)?
    # The next write heals the roll window: a continuation header at the next sequence
    # plus the new record, with the sealed segments untouched.
    store.pending(reopened, [@reopened_totals.history, {role: "user", content: "after window"}])
    assert active_path(home, id).exists() ?? false
    let healed_text = active_path(home, id).read_text()?
    let healed_lines = healed_text.trim().lines()
    assert healed_lines.len() == 2
    let healed_header = json.decode(healed_lines[0])?.require(Map[Any])?
    let healed_pending = json.decode(healed_lines[1])?.require(Map[Any])?
    assert healed_header.get("kind")? == "session_created" and healed_header.get("seq")? == sealed_only_stats.records + 1
    assert healed_pending.get("kind")? == "turn_pending" and healed_pending.get("seq")? == sealed_only_stats.records + 2
    store.finish(reopened, [@reopened_totals.history, {role: "user", content: "after window"}, {role: "assistant", content: "healed"}], [{prompt_tokens: 1, output_tokens: 1}])
    let healed = store.committed(reopened)?
    assert healed.history.len() == 3
    assert store.inspect(home, id)?.turns == inspected_before.turns + 1
    for item in files_before {
      assert (sealed_dir(home, id) / item.name).read_text()? == item.text, f"sealed segment {item.name} changed"
    }
    # Restore the pre-window shape for the remaining windows.
    restore_files(home, id, files_before, active_before)
    assert sealed_names(home, id)? == names_before

    # Crash after the new active log was created with its header and before the next record:
    # seal the active segment and publish a continuation header only.
    let sealed_records_now = inspect_journal(home, id, workspace)?
    root.rename(from: fp"sessions/v2/{id}/log.jsonl".require()?, to: sealed_three)
    let header_record: Map[Any] = {v: 1, seq: sealed_records_now.records + 1, ts: time.now(), kind: "session_created", id: id, workspace: workspace, role: "root", provider: "omlx", model: "local-model"}
    let header_text = json.encode(header_record, field_order: ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"])? + "\n"
    active_path(home, id).write(header_text)
    let header_only = store.committed(s)?
    assert header_only.history.len() == 1 and header_only.inputs == committed_before.inputs
    assert store.inspect(home, id)?.turns == inspected_before.turns
    let resumed_header = store.begin(home, workspace, id, "omlx", "local-model", true)?
    let header_history = store.history(resumed_header)?
    let after_header = commit_turn(resumed_header, header_history, "after header", "header reply", 3, 1)?
    assert after_header.len() == 3
    let header_records = [json.decode(line)?.require(Map[Any])? for line in active_path(home, id).read_text()?.trim().lines()]
    assert header_records[0].get("kind")? == "session_created"
    assert header_records[0].get("seq")? == sealed_records_now.records + 1
    assert header_records[1].get("kind")? == "turn_pending" and header_records[1].get("seq")? == sealed_records_now.records + 2

    # A duplicated active segment (the old active log reappearing next to its own seal after
    # a power-loss reordering) reads as the sealed history and is replaced on the next write.
    restore_files(home, id, files_before, active_before)
    let last_sealed_text = (sealed_dir(home, id) / names_before[-1]).read_text()?
    let last_sealed_record = json.decode(last_sealed_text.trim().lines()[-1])?.require(Map[Any])?
    let last_sealed_seq = last_sealed_record.get("seq")?.require(Int)?
    active_path(home, id).write(last_sealed_text)
    let deduped = store.committed(s)?
    assert deduped.history.len() == committed_before.history.len()
    # The duplicate active segment is the stale pre-roll copy: it adds nothing to the sealed history.
    let stale_turns = turns - 2
    assert store.inspect(home, id)?.turns == stale_turns, f"expected {stale_turns} durable turns"
    let healed_resume = store.begin(home, workspace, id, "omlx", "local-model", true)?
    let healed_history = store.history(healed_resume)?
    store.pending(healed_resume, [@healed_history, {role: "user", content: "after duplicate"}])
    let replaced = active_path(home, id).read_text()?
    assert replaced != last_sealed_text and replaced.byte_len() <= store.MAX_LOG
    let replaced_lines = replaced.trim().lines()
    let replaced_header = json.decode(replaced_lines[0])?.require(Map[Any])?
    assert replaced_header.get("kind")? == "session_created" and replaced_header.get("seq")? == last_sealed_seq + 1
    store.finish(healed_resume, [@healed_history, {role: "user", content: "after duplicate"}, {role: "assistant", content: "deduped"}], [{prompt_tokens: 1, output_tokens: 1}])
    assert store.inspect(home, id)?.turns == stale_turns + 1
    for item in files_before {
      assert (sealed_dir(home, id) / item.name).read_text()? == item.text
    }

    # A sealed segment that ends mid-turn is refused: rolling only happens at a settled boundary.
    restore_files(home, id, files_before, active_before)
    let last_sealed_path = sealed_dir(home, id) / names_before[-1]
    let last_text = last_sealed_path.read_text()?
    let last_lines = last_text.trim().lines()
    var last_seq = 0
    var last_turn = 0
    for line in last_lines {
      let record = json.decode(line)?.require(Map[Any])?
      last_seq = record.get("seq")?.require(Int)?
      if "turn" in record {
        last_turn = record.get("turn")?.require(Int)?
      }
    }
    let stray: Map[Any] = {v: 1, seq: last_seq + 1, ts: time.now(), kind: "turn_pending", turn: last_turn + 1, messages: [{role: "user", content: "sealed pending"}]}
    last_sealed_path.write(last_text + json.encode(stray, field_order: ["v", "seq", "ts", "kind", "turn", "messages"])? + "\n")
    match store.history(s) {
      Ok(_) => fail "pending sealed segment was accepted"
      Err(cause) => assert cause.message == "pending session segment", cause.message
    }
    assert store.inspect(home, id) is Err(_)
    restore_files(home, id, files_before, active_before)
    assert store.history(s)?.len() == 1
  }
}

test journal_segments_fail_closed_on_gaps_corruption_and_oversized_records {
  tempdir home {
    let workspace = f"{home}/work"
    (home / "work").mkdir()
    let id = "e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5"
    let s = store.begin(home, workspace, id, "omlx", "local-model", false)?
    let chunk = "F".repeat(80000)?
    var history = []
    var turns = 0
    loop {
      break when sealed_names(home, id)?.len() >= 2 and turns >= 6
      turns += 1
      let next = commit_turn(s, history, f"{turns}:{chunk}", f"reply {turns}", 10 + turns, 2 + turns)?
      compact_turn(s, next.len(), f"of turn {turns}")
      history = [store.summary_message(f"summary of turn {turns}")]
    }
    let files = sealed_files(home, id)?
    let active = active_path(home, id).read_text()?
    let expected_history = store.history(s)?
    let names = sealed_names(home, id)?
    assert names.len() == 2

    let first_path = sealed_dir(home, id) / names[0]
    let first_text = first_path.read_text()?
    # Segment gap: remove the first sealed segment.
    let _ = first_path.remove()
    match store.history(s) {
      Ok(_) => fail "gap in segment numbering was accepted"
      Err(cause) => assert cause.message == "missing session segment", cause.message
    }
    assert store.inspect(home, id) is Err(_)
    assert observe.observe_session(home, id, null) is Err(_)
    restore_files(home, id, files, active)

    # Unexpected entry in the segments directory.
    (sealed_dir(home, id) / "notes.txt").write("stray")
    match store.history(s) {
      Ok(_) => fail "unexpected segment entry was accepted"
      Err(cause) => assert cause.message == "invalid session segment", cause.message
    }
    restore_files(home, id, files, active)

    # Corrupt record in a sealed segment.
    first_path.write("{\"v\":1,\"seq\":1,\"kind\":\n")
    match store.history(s) {
      Ok(_) => fail "malformed sealed record was accepted"
      Err(cause) => assert cause.message == "malformed session record", cause.message
    }
    assert observe.observe_session(home, id, null) is Err(_)
    restore_files(home, id, files, active)

    # Torn sealed segment without its final newline.
    first_path.write(first_text.trim())
    match store.history(s) {
      Ok(_) => fail "torn sealed segment was accepted"
      Err(cause) => assert cause.message == "torn session log", cause.message
    }
    assert observe.observe_session(home, id, null) is Err(_)
    restore_files(home, id, files, active)

    # Mismatched identity in a continuation header.
    let second_path = sealed_dir(home, id) / names[1]
    let second_text = second_path.read_text()?
    let second_lines = second_text.trim().lines()
    let second_head = json.decode(second_lines[0])?.require(Map[Any])?
    let wrong_id: Map[Any] = {v: 1, seq: second_head.get("seq")?.require(Int)?, ts: second_head.get("ts")?.require(Int)?, kind: "session_created", id: "ffffffffffffffffffffffffffffffff", workspace: workspace, role: "root", provider: "omlx", model: "local-model"}
    let rest_lines = second_lines[1..second_lines.len()]
    second_path.write(json.encode(wrong_id, field_order: ["v", "seq", "ts", "kind", "id", "workspace", "role", "provider", "model"])? + "\n" + rest_lines.join("\n") + "\n")
    match store.history(s) {
      Ok(_) => fail "mismatched continuation identity was accepted"
      Err(cause) => assert cause.message == "mismatched session id", cause.message
    }
    restore_files(home, id, files, active)

    # Oversized sealed segment file.
    second_path.write("z".repeat(store.MAX_LOG + 1)?)
    match store.history(s) {
      Ok(_) => fail "oversized sealed segment was accepted"
      Err(cause) => assert cause.message == "session log exceeds limit", cause.message
    }
    restore_files(home, id, files, active)

    # Torn active tail.
    active_path(home, id).write(active.trim())
    match store.history(s) {
      Ok(_) => fail "torn active segment was accepted"
      Err(cause) => assert cause.message == "torn session log", cause.message
    }
    restore_files(home, id, files, active)
    assert store.history(s)? == expected_history

    # Oversized single record: a turn whose submission cannot fit a fresh segment fails
    # closed before writing anything.
    let before = active_path(home, id).read_text()?
    let huge = "H".repeat(300000)?
    let blocked: List[Any] = [@expected_history, {role: "user", content: huge}, {role: "assistant", content: huge}]
    assert store.project_turn(s, blocked)? > store.MAX_LOG
    match store.pending(s, blocked) {
      Ok(_) => fail "oversized submission was accepted"
      Err(cause) => assert cause.message == "session log exceeds limit", cause.message
    }
    assert active_path(home, id).read_text()? == before
    assert sealed_names(home, id)? == names
    # A committed record larger than the segment fails closed mid-turn and abort clears it.
    let small_submission: List[Any] = [@expected_history, {role: "user", content: "small"}]
    let oversized = "H".repeat(store.MAX_LOG)?
    let small_commit: List[Any] = [@small_submission, {role: "assistant", content: oversized}]
    store.pending(s, small_submission)
    match store.finish(s, small_commit, [{prompt_tokens: 1, output_tokens: 1}]) {
      Ok(_) => fail "oversized commit was accepted"
      Err(cause) => assert cause.message == "session log exceeds limit", cause.message
    }
    store.abort(s)
    assert store.history(s)? == expected_history
    let after_abort = active_path(home, id).read_text()?
    assert after_abort.byte_len() <= store.MAX_LOG
    for item in files {
      assert (sealed_dir(home, id) / item.name).read_text()? == item.text
    }
  }
}

test journal_segments_observe_inspect_and_session_listing {
  tempdir home {
    let fx_home = home / ".fx"
    fx_home.mkdir()
    let work = home / "work"
    work.mkdir()
    let workspace = f"{work}"
    let rolled_id = "11111111111111111111111111111111"
    let s = store.begin(fx_home, workspace, rolled_id, "omlx", "local-model", false)?
    let chunk = "L".repeat(90000)?
    var history = []
    var turns = 0
    loop {
      break when sealed_names(fx_home, rolled_id)?.len() >= 1 and turns >= 4
      turns += 1
      let prompt: Map[Any] = {role: "user", content: f"{turns}:{chunk}"}
      let call: Map[Any] = {role: "assistant", content: "", tool_calls: [{id: f"call-{turns}", type: "function", function: {name: "read_file", arguments: "{\"path\":\"note.txt\"}"}}]}
      let result: Map[Any] = {role: "tool", tool_call_id: f"call-{turns}", content: f"result {turns}"}
      let reply: Map[Any] = {role: "assistant", content: f"reply {turns}"}
      let pending_messages = [@history, prompt]
      store.pending(s, pending_messages)
      let next = [@history, prompt, call, result, reply]
      store.finish(s, next, [{prompt_tokens: 30 + turns, output_tokens: 4 + turns, purpose: "primary"}])
      store.compact(s, store.CompactionRecord(summary: f"listing summary {turns}", summarized: next.len(), model: "local-model", provider: "omlx", usage: [{prompt_tokens: 6, output_tokens: 2, purpose: "compaction"}]))
      history = [store.summary_message(f"listing summary {turns}")]
    }
    assert sealed_names(fx_home, rolled_id)?.len() >= 1
    let observed = observe.observe_session(fx_home, rolled_id, null)?
    guard let doc = observed else { fail "missing observation" }
    let entries = doc.get("entries")?.require(List[Any])?
    let kinds = [entry.require(Map[Any])?.get("kind")?.require(Str)? for entry in entries]
    let expected_kinds = collect {
      for _ in range(1, turns + 1) {
        yield "message"
        yield "tool_call"
        yield "tool_result"
        yield "message"
        yield "compaction"
        yield "summary"
      }
    }
    assert kinds == expected_kinds, kinds.join(",")
    assert entries[1].require(Map[Any])?.get("call_id")? == "call-1"
    assert entries[1].require(Map[Any])?.get("tool")? == "read_file"
    let calls = doc.get("tool_calls")?.require(List[Any])?
    assert calls.len() == turns
    assert calls[0].require(Map[Any])?.get("call_id")? == "call-1"
    assert calls[0].require(Map[Any])?.get("result_text")? == "result 1"
    assert calls[0].require(Map[Any])?.get("committed")? == true
    let usage = doc.get("usage")?.require(List[Any])?
    assert usage.len() == turns * 2
    let committed = store.committed(s)?
    let sums = usage_sums(usage)?
    assert sums.inputs == committed.inputs and sums.outputs == committed.outputs
    let summary = store.inspect(fx_home, rolled_id)?
    assert summary.life is .Settled and summary.turns == turns
    assert summary.messages == 1 and summary.id == rolled_id
    assert summary.prompt.starts_with(store.SUMMARY_PREFIX)

    # A second, newer session orders ahead of the rolled one in navigation.
    time.sleep(20ms)
    let fresh_id = "22222222222222222222222222222222"
    let fresh = store.begin(fx_home, workspace, fresh_id, "omlx", "local-model", false)?
    let fresh_messages: List[Any] = [{role: "user", content: "fresh prompt"}, {role: "assistant", content: "fresh reply"}]
    store.pending(fresh, [fresh_messages[0]])
    store.finish(fresh, fresh_messages, [{prompt_tokens: 2, output_tokens: 1}])
    let listing = sessions.list(fx_home, workspace)?
    assert listing.rows.len() == 2
    assert listing.rows[0].id == fresh_id and listing.rows[1].id == rolled_id
    assert listing.rows[1].messages == 1 and listing.rows[1].updated == summary.updated
    assert listing.rows[1].prompt.starts_with("Conversation summary (compacted")
    assert listing.unusable == 0 and listing.pending == 0 and listing.empty == 0
    # Resolving the rolled session restores its committed history and totals.
    if let .Switched(found, found_history, found_inputs, found_outputs) = sessions.resume(fx_home, workspace, "omlx", "local-model", fresh_id, rolled_id[0..8])? {
      assert found == rolled_id
      assert found_history.len() == 1 and found_inputs == committed.inputs and found_outputs == committed.outputs
    } else {
      fail "resolving the rolled session did not switch"
    }
  }
}
