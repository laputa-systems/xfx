type Scope = {base_revision: Str, writable_paths: List[Str]}
type Run = {output: Str}
type Execution = {run: Run}
type Session = {id: Str, tier: Str, scope: Scope, execution: Execution}
type Review = {termination: Str, stop_reason: Str, final_text: Str, policy_violation: Any}
type Frame = {payload_type: Str, payload: Any}
type ModelIdentity = {provider_id: Str, model_id: Str}
type UsageModel = {model: Str}
type UsageChildren = {models: List[UsageModel]}
type Usage = {models: List[UsageModel], calls: Int, completed_calls: Int, failed_calls: Int, cancelled_calls: Int, children_included: Bool, children: UsageChildren}
type WorkspaceRecord = {commit: Str}
type WorkspaceObserved = {record: WorkspaceRecord}
type ToolFacts = {tool_name: Str}
type ToolResult = {correlation_facts: ToolFacts}
type Terminal = {terminal: Str, text: Str}

let root = e"X1_ROOT"?
let id = e"X1_REVIEW"?
let base = args[1]
let head = args[2]
let controller = args[3]

if rx"^usrw_[0-9a-f-]{36}$".matches(id) {
  let bridge = fp"{root}/.work/worker-bridge"
  let session = json.read(bridge / f"{id}.json")?.require(Session)?
  assert session.id == id and session.tier == "scout"
  assert session.scope.base_revision == head and session.scope.writable_paths.is_empty()
  let output = fp"{session.execution.run.output}"
  assert output.parent() == bridge
  let review = json.read(output)?.require(Review)?
  assert review.termination == "verified" and review.stop_reason == "end_turn" and review.policy_violation == null
  assert f"APPROVE {head} {controller}" in review.final_text.lines()
  print (json.encode({base, head, controller, approved: true, reviewer: id, evidence: hash.sha256(output)?.hex()})?)
} else {
  assert rx"^\.work/muse/[A-Za-z0-9][A-Za-z0-9._-]*\.jsonl$".matches(id)
  let muse = fp"{root}/.work/muse"
  let transcript = fp"{root}/{id}"
  assert transcript.parent() == muse
  let content = transcript.read_text()?
  var model_identities: List[ModelIdentity] = []
  var usages: List[Usage] = []
  var workspace_commits: List[Str] = []
  var tool_names: List[Str] = []
  var terminals: List[Terminal] = []
  for line in content.lines() {
    let frame = json.decode(line)?.require(Frame)?
    if frame.payload_type == "run.model.configured" {
      model_identities += [frame.payload.require(ModelIdentity)?]
    }
    if frame.payload_type == "run.usage" {
      usages += [frame.payload.require(Usage)?]
    }
    if frame.payload_type == "session.workspace_branch.observed" {
      workspace_commits += [frame.payload.require(WorkspaceObserved)?.record.commit]
    }
    if frame.payload_type == "tool.result" {
      tool_names += [frame.payload.require(ToolResult)?.correlation_facts.tool_name]
    }
    if frame.payload_type.starts_with("run.terminal.") {
      assert frame.payload_type == "run.terminal.completed"
      let terminal = frame.payload.require(Terminal)?
      assert terminal.terminal == "completed"
      terminals += [terminal]
    }
  }
  assert !model_identities.is_empty()
  for identity in model_identities {
    assert identity.provider_id == "meta" and identity.model_id == "muse-ember-1.1"
  }
  assert !usages.is_empty()
  for usage in usages {
    assert !usage.models.is_empty()
    for model in usage.models {
      assert model.model == "muse-ember-1.1"
    }
    assert usage.children_included and usage.children.models.is_empty()
    assert usage.failed_calls == 0 and usage.cancelled_calls == 0
    assert usage.completed_calls == usage.calls
  }
  assert !workspace_commits.is_empty()
  let expected = head[0..12]
  for commit in workspace_commits {
    assert commit == expected
  }
  for tool in tool_names {
    assert tool == "read_file" or tool == "search"
  }
  assert terminals.len() == 1
  let terminal = terminals[0]
  assert f"APPROVE {head} {controller}" in terminal.text.lines()
  print (json.encode({base, head, controller, approved: true, reviewer: f"muse-ember-1.1:{id}", evidence: hash.sha256(bytes.from_text(content)).hex()})?)
}
