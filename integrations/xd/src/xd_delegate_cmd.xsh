#!/usr/bin/env -S xsh --
##! Command-line entry for the XD delegation adapter (`xd_delegate`), invoked by XFX's opt-in
##! seam (`session.child_process.xd_call`) and usable directly: one short owner process per call.
##!
##!   xd_delegate_cmd.xsh -- admit STORE HOME CHILD
##!   xd_delegate_cmd.xsh -- spawn STORE HOME CHILD [POLL_MS]
##!   xd_delegate_cmd.xsh -- release STORE HOME CHILD [EPOCH]
##!   xd_delegate_cmd.xsh -- takeover STORE HOME CHILD NEW_HOLDER [EPOCH]
##!   xd_delegate_cmd.xsh -- status STORE HOME CHILD
##!   xd_delegate_cmd.xsh -- cancel-worker STORE HOME CHILD [REASON]
##!   xd_delegate_cmd.xsh -- cancel STORE TARGET REASON
##!   xd_delegate_cmd.xsh -- drive STORE NAME
##!
##! Prints one JSON result on stdout and exits 0; a failure prints `xd delegate: ...` on stderr
##! and exits 1.

use json
use session.child
use xd.delegate
use xd.model
use xd_delegate

proc need(words: List[Str], count: Int, usage: Str) {
  if words.len() < count {
    eprint f"usage: xd_delegate_cmd.xsh -- {usage}"
    exit 2
  }
}

proc optional_int(words: List[Str], index: Int, label: Str) -> Result[Int?, Error] {
  return Ok(null) if words.len() <= index
  guard let parsed = words[index].parse_int() else { fail f"{label} must be an integer" }
  Ok(parsed)
}

proc report_body(report: delegate.Report) -> Result[Map[Any], Error] {
  var status_text = "idle"
  if report.status == .Done { status_text = "done" }
  var verdict_text: Any = null
  if let verdict = report.verdict {
    verdict_text = "faulted"
    if verdict == model.Completed { verdict_text = "completed" }
    if verdict == model.Failed { verdict_text = "failed" }
    if verdict == model.Cancelled { verdict_text = "cancelled" }
  }
  var due_value: Any = null
  if let due = report.due { due_value = due }
  let body: Map[Any] = {status: status_text, kind: report.kind, verdict: verdict_text, outcome: report.outcome, due: due_value}
  Ok(body)
}

proc dispatch(words: List[Str]) -> Result[Str, Error] {
  if words.is_empty() {
    eprint "usage: xd_delegate_cmd.xsh -- <op> ..."
    exit 2
  }
  let op = words[0]
  let rest = words[1..]
  if op == "admit" {
    need(rest, 3, "admit STORE HOME CHILD")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    guard let record = child.load(home, id)? else { fail "unknown child session" }
    return Ok(json.encode(xd_delegate.admit(home, id, record, store: store)?)?)
  }
  if op == "spawn" {
    need(rest, 3, "spawn STORE HOME CHILD [POLL_MS]")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    let poll_ms = (optional_int(rest, 3, "POLL_MS")?) ?? 1000
    return Ok(json.encode(xd_delegate.spawn_child(home, id, store: store, poll_ms: poll_ms)?)?)
  }
  if op == "release" {
    need(rest, 3, "release STORE HOME CHILD [EPOCH]")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    let epoch = optional_int(rest, 3, "EPOCH")?
    let released = xd_delegate.release(home, id, store: store, epoch: epoch)?
    if let state = released { return Ok(json.encode(state)?) }
    return Ok("null")
  }
  if op == "takeover" {
    need(rest, 4, "takeover STORE HOME CHILD NEW_HOLDER [EPOCH]")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    let holder = rest[3]
    let expected = optional_int(rest, 4, "EPOCH")?
    return Ok(json.encode(xd_delegate.takeover(home, id, holder, store: store, expected: expected)?)?)
  }
  if op == "status" {
    need(rest, 3, "status STORE HOME CHILD")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    return Ok(json.encode(xd_delegate.status(home, id, store: store)?)?)
  }
  if op == "cancel-worker" {
    need(rest, 3, "cancel-worker STORE HOME CHILD [REASON]")
    let store = fp"{rest[0]}"
    let home = fp"{rest[1]}"
    let id = rest[2]
    var reason = "child cancelled"
    if rest.len() > 3 { reason = rest[3] }
    return Ok(json.encode(xd_delegate.cancel_child(home, id, reason, store: store)?)?)
  }
  if op == "cancel" {
    need(rest, 3, "cancel STORE TARGET REASON")
    let store = fp"{rest[0]}"
    let target = rest[1]
    let reason = rest[2]
    return Ok(json.encode(xd_delegate.cancel(store, target, reason)?)?)
  }
  if op == "drive" {
    need(rest, 2, "drive STORE NAME")
    let store = fp"{rest[0]}"
    let report = xd_delegate.drive(store, rest[1])?
    return Ok(json.encode(report_body(report)?)?)
  }
  fail f"unknown xd delegate operation {op}"
}

match dispatch(args) {
  Ok(body) => print $body
  Err(cause) => {
    eprint f"xd delegate: {cause.message}"
    exit 1
  }
}
