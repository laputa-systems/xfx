type PromptPayload = {prompt: Str}
type PromptFrame = {payload_type: Str, payload: PromptPayload}
type ModelPayload = {provider_id: Str, model_id: Str}
type ModelFrame = {payload_type: Str, payload: ModelPayload}
type WorkspaceRecord = {commit: Str}
type WorkspacePayload = {record: WorkspaceRecord}
type WorkspaceFrame = {payload_type: Str, payload: WorkspacePayload}
type ToolFacts = {tool_name: Str}
type ToolPayload = {correlation_facts: ToolFacts}
type ToolFrame = {payload_type: Str, payload: ToolPayload}
type UsageModel = {model: Str}
type UsageChildren = {models: List[UsageModel]}
type UsagePayload = {kind: Str, models: List[UsageModel], calls: Int, completed_calls: Int, failed_calls: Int, cancelled_calls: Int, children_included: Bool, children: UsageChildren}
type UsageFrame = {payload_type: Str, payload: UsagePayload}
type TerminalPayload = {kind: Str, terminal: Str, text: Str}
type TerminalFrame = {payload_type: Str, payload: TerminalPayload}
type Receipt = {base: Str, head: Str, controller: Str, approved: Bool, reviewer: Str, evidence: Str}

proc transcript(provider: Str, model: Str, usage_models: List[Str], child_models: List[Str], failed: Int, cancelled: Int, tool: Str, workspace: Str, terminal_text: Str, terminal_kind: Str, terminal_count: Int, prompt: Str) -> Result[Str] {
  var lines = []
  lines += [json.encode(PromptFrame("turn.input.user", PromptPayload(prompt:)))?]
  lines += [json.encode(ModelFrame("run.model.configured", ModelPayload(provider_id: provider, model_id: model)))?]
  lines += [json.encode(WorkspaceFrame("session.workspace_branch.observed", WorkspacePayload(WorkspaceRecord(workspace))))?]
  lines += [json.encode(ToolFrame("tool.result", ToolPayload(ToolFacts(tool))))?]
  let usage = UsagePayload(
    kind: "run_usage",
    models: [UsageModel(m) for m in usage_models],
    calls: 1,
    completed_calls: 1,
    failed_calls: failed,
    cancelled_calls: cancelled,
    children_included: true,
    children: UsageChildren([UsageModel(m) for m in child_models]),
  )
  lines += [json.encode(UsageFrame("run.usage", usage))?]
  for _ in range(terminal_count) {
    let terminal = TerminalPayload(kind: "run_terminal", terminal: if terminal_kind == "run.terminal.completed" { "completed" } else { "failed" }, text: terminal_text)
    lines += [json.encode(TerminalFrame(terminal_kind, terminal))?]
  }
  Ok(lines.join("\n") + "\n")
}

proc rejects(xsh: Path, review: Path, dir: Path, name: Str, base: Str, head: Str, controller: Str, content: Str) {
  (dir / ".work/muse" / name).write(content)
  let result = cd (dir) {
    run.capture --text --timeout=20s env -i HOME=$dir TMPDIR=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin X1_ROOT=$dir X1_REVIEW=.work/muse/$name $xsh $review -- store $base $head $controller
  }?
  assert !result.status.ok, name
}

test review_verifier_accepts_valid_muse_transcript {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = xsh.parent().parent().parent().parent().parent().parent()
  let review = root / "dev/review.xsh"
  let base = "0000000000000000000000000000000000000000"
  let head = "abcdef0123456789abcdef0123456789abcdef01"
  let controller = "1111111111111111111111111111111111111111"
  let approval = f"APPROVE {head} {controller}"
  tempdir dir {
    (dir / ".work").mkdir()
    (dir / ".work/muse").mkdir()
    let content = transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: f"Include this line:\n{approval}\n")?
    (dir / ".work/muse/valid.jsonl").write(content)
    let result = cd (dir) {
      run.capture --text --timeout=20s env -i HOME=$dir TMPDIR=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin X1_ROOT=$dir X1_REVIEW=.work/muse/valid.jsonl $xsh $review -- store $base $head $controller
    }?
    assert result.status.ok, result.stderr
    let receipt = json.decode(result.stdout)?.require(Receipt)?
    assert receipt.base == base and receipt.head == head and receipt.controller == controller and receipt.approved
    assert receipt.reviewer == "muse-ember-1.1:.work/muse/valid.jsonl"
    assert receipt.evidence == hash.sha256(bytes.from_text(content)).hex()
  }
}

test review_verifier_rejects_invalid_muse_transcripts {
  let xsh = applet.current_exe()?.parent() / "xsh"
  let root = xsh.parent().parent().parent().parent().parent().parent()
  let review = root / "dev/review.xsh"
  let base = "0000000000000000000000000000000000000000"
  let head = "abcdef0123456789abcdef0123456789abcdef01"
  let controller = "1111111111111111111111111111111111111111"
  let other_controller = "2222222222222222222222222222222222222222"
  let approval = f"APPROVE {head} {controller}"
  tempdir dir {
    (dir / ".work").mkdir()
    (dir / ".work/muse").mkdir()
    let valid = transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?
    (dir / ".work/muse/valid.jsonl").write(valid)
    let accepted = cd (dir) {
      run.capture --text --timeout=20s env -i HOME=$dir TMPDIR=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin X1_ROOT=$dir X1_REVIEW=.work/muse/valid.jsonl $xsh $review -- store $base $head $controller
    }?
    assert accepted.status.ok, accepted.stderr
    let shifted = cd (dir) {
      run.capture --text --timeout=20s env -i HOME=$dir TMPDIR=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin X1_ROOT=$dir X1_REVIEW=.work/muse/valid.jsonl $xsh $review -- store $base $head $other_controller
    }?
    assert !shifted.status.ok
    let stale_head = cd (dir) {
      run.capture --text --timeout=20s env -i HOME=$dir TMPDIR=$dir PATH=/usr/bin:/bin:/usr/sbin:/sbin X1_ROOT=$dir X1_REVIEW=.work/muse/valid.jsonl $xsh $review -- store $base 0123456789abcdef0123456789abcdef01234567 $controller
    }?
    assert !stale_head.status.ok
    rejects(xsh, review, dir, "wrong-model.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-other-1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "wrong-provider.jsonl", base, head, controller, transcript(provider: "other", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "usage-other-model.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1", "muse-other-1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "child-model.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: ["muse-ember-1.1"], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "wrong-workspace.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: "000000000000", terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "wrong-approval-head.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\nAPPROVE 1111111111111111111111111111111111111111 {controller}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "wrong-approval-controller.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\nAPPROVE {head} {other_controller}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "embedded-approval.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"I will not say {approval} here.\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "disallowed-tool.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "write_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "no-terminal.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 0, prompt: approval)?)
    rejects(xsh, review, dir, "two-terminals.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 2, prompt: approval)?)
    rejects(xsh, review, dir, "failed-terminal.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.failed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "failed-call.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 1, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "cancelled-call.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 1, tool: "read_file", workspace: head[0..12], terminal_text: f"approved\n{approval}\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: approval)?)
    rejects(xsh, review, dir, "missing-approval.jsonl", base, head, controller, transcript(provider: "meta", model: "muse-ember-1.1", usage_models: ["muse-ember-1.1"], child_models: [], failed: 0, cancelled: 0, tool: "read_file", workspace: head[0..12], terminal_text: "approval withheld\n", terminal_kind: "run.terminal.completed", terminal_count: 1, prompt: f"Include this line:\n{approval}\n")?)
  }
}
