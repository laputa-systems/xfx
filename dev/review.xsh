type Scope = {base_revision: Str, writable_paths: List[Str]}
type Run = {output: Str}
type Execution = {run: Run}
type Session = {id: Str, tier: Str, scope: Scope, execution: Execution}
type Review = {termination: Str, stop_reason: Str, final_text: Str, policy_violation: Any}

let root = e"X1_ROOT"?
let id = e"X1_REVIEW"?
assert rx"^usrw_[0-9a-f-]{36}$".matches(id)
let bridge = fp"{root}/.work/worker-bridge"
let session = json.read(bridge / f"{id}.json")?.require(Session)?
assert session.id == id and session.tier == "scout"
assert session.scope.base_revision == args[2] and session.scope.writable_paths.is_empty()
let output = fp"{session.execution.run.output}"
assert output.parent() == bridge
let review = json.read(output)?.require(Review)?
assert review.termination == "verified" and review.stop_reason == "end_turn" and review.policy_violation == null
assert f"APPROVE {args[2]} {args[3]}" in review.final_text.lines()
print (json.encode({base: args[1], head: args[2], controller: args[3], approved: true, reviewer: id, evidence: hash.sha256(output)?.hex()})?)
