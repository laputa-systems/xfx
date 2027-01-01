##! Scoped worktree admission for delegated children: admission input, linked
##! worktree creation, writable-path scope, lease name and enforcement checks.
##!
##! A scoped child runs in its own linked Git worktree at an admitted base revision on
##! an admitted branch. The worktree is the scope root: write_file and edit_file paths
##! must match `writable_paths` (a relative file path or a directory prefix ending `/`),
##! shell commands run with the worktree as cwd, and after each step the worktree is
##! compared with the base revision; any change outside `writable_paths` is reverted and
##! ends the turn as `stopped_on`. The lease name matches XD's `delegate.lease_name`:
##! `w_` and the first 48 hex digits of the SHA-256 of the resolved worktree path.

use bytes
use fs
use hash
use json
use process

## Most writable paths one admission may name.
export const MAX_WRITABLE = 20
## Longest writable path entry in characters.
export const MAX_WRITABLE_CHARS = 512
## Longest acceptance proof or stop condition in characters.
export const MAX_NOTE_CHARS = 2000
## Longest worktree path in characters.
export const MAX_WORKTREE_CHARS = 4096
## Longest branch name in characters.
export const MAX_BRANCH_CHARS = 128

const GIT_LIMIT = 20s
const GIT_OUTPUT = 4194304

type GitOut = {ok: Bool, code: Int?, out: Str, err: Str}

## Validated `admission` object of one `subagent` `start` call.
export type Input = {
  base_revision: Str? = null,
  writable_paths: List[Str],
  branch: Str? = null,
  worktree: Str? = null,
  attempt_limit: Int = 1,
  acceptance_proof: Str = "",
  stop_on: Str = "",
}

## Resolved admission plan: the new or reused linked worktree, its branch and lease.
export type Plan = {
  root: Str,
  worktree: Str,
  branch: Str,
  base_revision: Str,
  writable_paths: List[Str],
  attempt_limit: Int,
  acceptance_proof: Str,
  stop_on: Str,
  lease: Str,
  reused: Bool,
}

## Runtime enforcement view of one scoped child turn.
export type Scope = {worktree: Str, base_revision: Str, writable_paths: List[Str]}

## Paths that differ from the base revision in a scope's worktree, and those outside the scope.
export type Tree = {changed: List[Str], out_of_scope: List[Str]}

## Whether a writable path entry is a relative file path or a directory prefix ending `/`.
export pure valid_writable(candidate: Str) -> Bool {
  return false when candidate.is_empty() or candidate.starts_with("/") or candidate.find("\0") != null
  return false when candidate.count_chars() > MAX_WRITABLE_CHARS
  let body = if candidate.ends_with("/") { candidate[0..candidate.count_chars() - 1] } else { candidate }
  return false when body.is_empty()
  for part in body.split("/") {
    return false when part.is_empty() or part == "." or part == ".." or part == ".git" or part == ".work"
    return false when part.find("*") != null or part.find("?") != null or part.find("[") != null or part.find("]") != null or part.find("\\") != null
  }
  true
}

## Whether a branch name is a plain Git branch name accepted by admission.
export pure valid_branch(name: Str) -> Bool {
  return false when name.is_empty() or name.count_chars() > MAX_BRANCH_CHARS
  return false unless rx"^[A-Za-z0-9][A-Za-z0-9._/-]*$".matches(name)
  return false when name.find("..") != null or name.find("//") != null or name.find("@{") != null
  return false when name.ends_with("/") or name.ends_with(".") or name.ends_with(".lock")
  for part in name.split("/") {
    return false when part.is_empty() or part.starts_with(".") or part.ends_with(".lock")
  }
  true
}

## Whether a validated relative path is owned by one entry of `writable_paths`: an exact file or a directory prefix.
export pure owns(writable: List[Str], candidate: Str) -> Bool {
  for owned in writable {
    return true when candidate == owned
    return true when owned.ends_with("/") and candidate.starts_with(owned)
  }
  false
}

## Whether a write to a validated relative path stays inside the admitted writable paths.
export pure allowed_write(scope: Scope, candidate: Str) -> Bool {
  !scope.writable_paths.is_empty() and owns(scope.writable_paths, candidate)
}

## The paths no writable entry owns.
export pure outside(paths: List[Str], writable: List[Str]) -> List[Str] {
  [name for name in paths if !owns(writable, name)]
}

## The lease record name of a worktree: `w_` and the first 48 hex digits of its path digest.
export pure lease_name(worktree: Str) -> Str {
  let digest = hash.sha256(bytes.from_text(worktree)).hex()
  f"w_{digest[..48]}"
}

## A readable description of the writable paths for messages and prompts.
export pure writable_text(writable: List[Str]) -> Str {
  return "none (read-only)" when writable.is_empty()
  json.encode(writable) ?? "[]"
}

## Validate the model's `admission` object strictly and return its typed input.
export proc parse_input(raw: Any) -> Result[Input, Error] {
  guard let fields = raw.require(Map[Any]) else { fail "admission must be an object" }
  let allowed = ["base_revision", "writable_paths", "branch", "worktree", "attempt_limit", "acceptance_proof", "stop_on"]
  for {key, value} in fields {
    let _ = value
    fail f"admission: unknown field \"{key}\"" unless key in allowed
  }
  let requirement = "an array of at most 20 unique relative path strings, each a file or a directory prefix ending /, with no leading /, no ., .., .git or .work segments, no wildcard characters and at most 512 characters, such as [\"src/\"]"
  fail f"admission needs writable_paths: {requirement} ([] for read-only)" unless "writable_paths" in fields
  guard let raw_paths = (fields.get("writable_paths") ?? null).require(List[Any]) else {
    fail f"admission writable_paths must be {requirement}"
  }
  fail f"admission writable_paths: {requirement}" when raw_paths.len() > MAX_WRITABLE
  var writable = []
  for item in raw_paths {
    guard let name = item.require(Str) else { fail f"admission writable_paths: {requirement}" }
    let shown = json.encode(name) ?? name
    fail f"admission writable path {shown}: {requirement}" unless valid_writable(name)
    fail f"admission writable path {shown} is duplicated" when name in writable
    writable += [name]
  }
  var base = null
  if "base_revision" in fields {
    guard let text = (fields.get("base_revision") ?? null).require(Str) else {
      fail "admission base_revision must be a 40-character lowercase hex commit id"
    }
    fail "admission base_revision must be a 40-character lowercase hex commit id" unless rx"^[0-9a-f]{40}$".matches(text)
    base = text
  }
  var branch = null
  if "branch" in fields {
    guard let text = (fields.get("branch") ?? null).require(Str) else { fail "admission branch must be a string" }
    let clean = text.trim()
    let shown = json.encode(clean) ?? clean
    fail f"admission branch {shown} is not a plain Git branch name (for example child/<short id>)" unless valid_branch(clean)
    branch = clean
  }
  var worktree = null
  if "worktree" in fields {
    guard let text = (fields.get("worktree") ?? null).require(Str) else { fail "admission worktree must be a string" }
    let clean = text.trim()
    fail "admission worktree must be an absolute path" unless clean.starts_with("/")
    fail "admission worktree must not contain NUL" when clean.find("\0") != null
    fail "admission worktree must be at most 4096 characters" when clean.count_chars() > MAX_WORKTREE_CHARS
    for part in clean.split("/") {
      fail "admission worktree must be an absolute path without . or .. components" when part == "." or part == ".."
    }
    worktree = clean
  }
  var limit = 1
  if "attempt_limit" in fields {
    guard let value = (fields.get("attempt_limit") ?? null).require(Int) else { fail "admission attempt_limit must be 1 or 2" }
    fail "admission attempt_limit must be 1 or 2" unless value == 1 or value == 2
    limit = value
  }
  var proof = ""
  if "acceptance_proof" in fields {
    guard let text = (fields.get("acceptance_proof") ?? null).require(Str) else { fail "admission acceptance_proof must be a string" }
    proof = text.trim()
    fail "admission acceptance_proof must be 1 to 2000 characters" when proof.is_empty() or proof.count_chars() > MAX_NOTE_CHARS
  }
  var stop_on = ""
  if "stop_on" in fields {
    guard let text = (fields.get("stop_on") ?? null).require(Str) else { fail "admission stop_on must be a string" }
    stop_on = text.trim()
    fail "admission stop_on must be 1 to 2000 characters" when stop_on.is_empty() or stop_on.count_chars() > MAX_NOTE_CHARS
  }
  Ok(Input(base_revision: base, writable_paths: writable, branch:, worktree:, attempt_limit: limit, acceptance_proof: proof, stop_on:))
}

# Run one Git command in a directory and return its exit status and trimmed output.
proc run_git(cwd: Str, argv: List[Str]) -> Result[GitOut, Error] {
  let command = process.command_argv("git", ["git", "-C", cwd, @argv], stdin: p"/dev/null", timeout: GIT_LIMIT)
  let label = argv.join(" ")
  let captured = process.capture(command, max_output: GIT_OUTPUT) ?? { return Err(error.failure(f"git {label} could not run ({.message})")) }
  let out = captured.stdout.decode_lossy().trim()
  let err = captured.stderr.decode_lossy().trim()
  var code = null
  if captured.status.exited() { code = captured.status.exit_code() ?? 1 }
  Ok(GitOut(ok: code == 0, code:, out:, err:))
}

# Run one Git command that must succeed and return its trimmed output.
proc git_ok(cwd: Str, argv: List[Str]) -> Result[Str, Error] {
  let ran = run_git(cwd, argv)?
  return Ok(ran.out) when ran.ok
  let detail = if ran.err.is_empty() { f"exit {ran.code ?? -1}" } else { ran.err }
  Err(error.failure(f"git {argv[0]} failed: {detail}"))
}

## Resolve the repository root that contains a workspace, with symlinks resolved.
export proc repo_root(workspace: Str) -> Result[Str, Error] {
  let top = git_ok(workspace, ["rev-parse", "--path-format=absolute", "--show-toplevel"])?
  let resolved = fp"{top}".resolve() ?? { |_| return Ok(top) }
  Ok(resolved.display())
}

# Canonical path of a worktree that may not exist yet.
proc planned_path(text: Str) -> Result[Str, Error] {
  match fp"{text}".resolve_lenient() {
    Ok(resolved) => Ok(resolved.display())
    Err(cause) => Err(error.failure(f"worktree {text} cannot be resolved ({cause.message})"))
  }
}

# Read the three absolute Git locations of a worktree: top level, common dir and git dir.
proc worktree_places(worktree: Str) -> Result[List[Str], Error] {
  let ran = run_git(worktree, ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--git-dir"])?
  return Err(error.failure(f"not a Git worktree: {worktree}")) unless ran.ok
  let lines = [line for line in ran.out.split("\n") if !line.is_empty()]
  return Err(error.failure(f"not a Git worktree: {worktree}")) unless lines.len() == 3
  let places = [fp"{line}".resolve_lenient() ?? { |_| fp"{line}" } for line in lines]
  Ok([place.display() for place in places])
}

## Resolve the admission input of one new child into a plan: adopt a clean released linked worktree,
## or plan a new branch and worktree at the base revision.
export proc plan(workspace: Str, child_id: Str, input: Input) -> Result[Plan, Error] {
  let root = repo_root(workspace)?
  let short = child_id[..12]
  let default_branch = f"child/{short}"
  let default_worktree = f"{root}/.work/wt/child-{short}"
  var requested = default_worktree
  if let given = input.worktree { requested = given }
  let real = planned_path(requested)?
  let path = fp"{real}"
  let common_raw = git_ok(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?
  let common = fp"{common_raw}".resolve_lenient() ?? { |_| fp"{common_raw}" }
  let common_text = common.display()
  return Err(error.failure(f"admission worktree {real} must not be inside the repository's Git directory")) when real == common_text or real.starts_with(common_text + "/") or real == root + "/.git" or real.starts_with(root + "/.git/")
  let present = path.exists(follow_symlinks: false) ?? false
  var branch = ""
  var base = ""
  var reused = false
  if present {
    let places = worktree_places(real)?
    return Err(error.failure(f"admission worktree {real} is the primary checkout, not a linked worktree")) when places[1] == places[2]
    return Err(error.failure(f"admission worktree {real} belongs to another repository")) unless places[1] == common_text
    return Err(error.failure(f"admission worktree {real} exists and is not a linked Git worktree at that path")) unless places[0] == real
    let current = run_git(real, ["symbolic-ref", "--quiet", "--short", "HEAD"])?
    return Err(error.failure(f"admission worktree {real} is on a detached HEAD; a released worktree is re-admitted on its branch")) unless current.ok and !current.out.is_empty()
    branch = current.out
    base = git_ok(real, ["rev-parse", "HEAD"])?
    if let wanted = input.branch {
      return Err(error.failure(f"admission worktree {real} is on branch {branch}, not {wanted}")) unless branch == wanted
    }
    if let wanted = input.base_revision {
      return Err(error.failure(f"admission worktree {real} is at {base}, not {wanted}")) unless base == wanted
    }
    let status = git_ok(real, ["status", "--porcelain", "--untracked-files=all"])?
    return Err(error.failure(f"admission worktree {real} has uncommitted or untracked changes")) unless status.is_empty()
    reused = true
  } else {
    base = if let wanted = input.base_revision { wanted } else { git_ok(root, ["rev-parse", "HEAD"])? }
    let known = run_git(root, ["rev-parse", "--verify", "--quiet", f"{base}^{{commit}}"])?
    return Err(error.failure(f"admission base_revision {base} is not a known commit in {root}")) unless known.ok
    branch = if let wanted = input.branch { wanted } else { default_branch }
    return Err(error.failure(f"admission branch {branch} is not a plain Git branch name")) unless valid_branch(branch)
    let existing = run_git(root, ["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"])?
    return Err(error.failure(f"admission branch {branch} already exists in {root}")) when existing.ok
  }
  Ok(Plan(root:, worktree: real, branch:, base_revision: base, writable_paths: input.writable_paths, attempt_limit: input.attempt_limit, acceptance_proof: input.acceptance_proof, stop_on: input.stop_on, lease: lease_name(real), reused:))
}

# Keep a worktree that lives inside the repository out of the parent checkout's untracked set.
proc exclude_inside(root: Str, worktree: Str) -> Result[Unit, Error] {
  let prefix = root + "/"
  return Ok(()) unless worktree.starts_with(prefix)
  let rel = worktree[prefix.count_chars()..]
  let parts = rel.split("/")
  return Ok(()) if parts.is_empty()
  let entry = f"/{parts[0]}/"
  let ignored = run_git(root, ["check-ignore", "-q", rel])?
  return Ok(()) when ignored.ok
  let common = git_ok(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"])?
  let path = fp"{common}" / "info" / "exclude"
  path.parent().mkdir()
  var text = ""
  if path.exists() ?? false {
    if let Ok(found) = path.read_text() { text = found }
  }
  return Ok(()) when text.find(entry) != null
  let sep = if text.is_empty() or text.ends_with("\n") { "" } else { "\n" }
  path.write_atomic(f"{text}{sep}{entry}\n")
  Ok(())
}

## Create the planned linked worktree and branch; a reused worktree is left as it is.
export proc create(plan: Plan) -> Result[Unit, Error] {
  return Ok(()) when plan.reused
  exclude_inside(plan.root, plan.worktree)
  fp"{plan.worktree}".parent().mkdir()
  let _ = run_git(plan.root, ["worktree", "prune"])
  let added = run_git(plan.root, ["worktree", "add", "-b", plan.branch, plan.worktree, plan.base_revision])?
  return Ok(()) when added.ok
  let detail = if added.err.is_empty() { f"exit {added.code ?? -1}" } else { added.err }
  Err(error.failure(f"git worktree add failed: {detail}"))
}

## Make sure an admitted child's worktree exists again before a resumed attempt: an existing
## worktree is reused; a missing one is recreated from its branch, or at the base revision on a new branch.
export proc ensure(workspace: Str, worktree: Str, branch: Str, base: Str) -> Result[Unit, Error] {
  let path = fp"{worktree}"
  if path.exists(follow_symlinks: false) ?? false {
    let places = worktree_places(worktree)?
    let real = planned_path(worktree)?
    return Err(error.failure(f"child worktree {worktree} exists but is not a Git worktree root")) unless places[0] == real
    return Ok(())
  }
  let root = repo_root(workspace)?
  exclude_inside(root, worktree)
  fp"{worktree}".parent().mkdir()
  let _ = run_git(root, ["worktree", "prune"])
  let existing = run_git(root, ["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"])?
  if existing.ok {
    let added = run_git(root, ["worktree", "add", worktree, branch])?
    return Ok(()) when added.ok
    let detail = if added.err.is_empty() { f"exit {added.code ?? -1}" } else { added.err }
    return Err(error.failure(f"git worktree add failed: {detail}"))
  }
  let added = run_git(root, ["worktree", "add", "-b", branch, worktree, base])?
  return Ok(()) when added.ok
  let detail = if added.err.is_empty() { f"exit {added.code ?? -1}" } else { added.err }
  Err(error.failure(f"git worktree add failed: {detail}"))
}

## Every path in the scope's worktree that differs from the base revision, and those outside the scope.
export proc check_tree(scope: Scope) -> Result[Tree, Error] {
  let changed = git_ok(scope.worktree, ["diff", "--no-renames", "--name-only", "-z", scope.base_revision, "--"])?
  let untracked = git_ok(scope.worktree, ["ls-files", "--others", "--exclude-standard", "--full-name", "-z", "--", ":/"])?
  let names = [name for name in changed.split("\0") + untracked.split("\0") if name != ""] |> sort() |> unique-by .
  let bad = outside(names, scope.writable_paths)
  Ok(Tree(changed: names, out_of_scope: bad))
}

## Revert out-of-scope paths in the worktree to the base revision, keeping in-scope changes.
export proc restore(scope: Scope, paths: List[Str]) -> Result[Unit, Error] {
  let _ = git_ok(scope.worktree, ["reset", "-q", "--mixed", scope.base_revision])?
  for name in paths {
    let known = run_git(scope.worktree, ["cat-file", "-e", f"{scope.base_revision}:{name}"])?
    if known.ok {
      let restored = run_git(scope.worktree, ["restore", f"--source={scope.base_revision}", "--staged", "--worktree", "--", name])?
      return Err(error.failure(f"cannot restore out-of-scope path {name}: {restored.err}")) unless restored.ok
    } else {
      let _ = run_git(scope.worktree, ["rm", "-q", "-f", "--cached", "--ignore-unmatch", "--", name])
      let _ = fp"{scope.worktree}/{name}".remove()
    }
  }
  Ok(())
}

## The typed tool error for a write outside the admitted scope.
export pure denied_text(tool_name: Str, path: Str, scope: Scope) -> Str {
  let message = if scope.writable_paths.is_empty() {
    f"{tool_name} path \"{path}\" is refused: this child is read-only (writable_paths is empty; worktree {scope.worktree})"
  } else {
    let listed = writable_text(scope.writable_paths)
    f"{tool_name} path \"{path}\" is outside the admitted writable_paths {listed} (worktree {scope.worktree})"
  }
  let body: Map[Any] = {error: {type: "tool_scope_error", reason: "out_of_scope", denied: true, tool_name: tool_name, message: message}}
  json.encode(body) ?? "{}"
}

## The message recorded when shell changes outside the scope stop a child.
export pure violation_text(scope: Scope, paths: List[Str]) -> Str {
  let listed = writable_text(scope.writable_paths)
  let encoded = json.encode(paths) ?? "[]"
  f"scope violation: out-of-scope changes {encoded} were reverted (writable_paths: {listed}; worktree {scope.worktree})"
}

## The admission block appended to a scoped child's system prompt.
export pure brief(worktree: Str, branch: Str, base_revision: Str, writable_paths: List[Str], attempt_limit: Int, acceptance_proof: Str, stop_on: Str) -> Str {
  let listed = writable_text(writable_paths)
  let proof = if acceptance_proof.is_empty() { "not specified" } else { acceptance_proof }
  let stop = if stop_on.is_empty() { "not specified" } else { stop_on }
  let limit = if attempt_limit > 0 { f"{attempt_limit}" } else { "unbounded" }
  "[Worktree admission]\n" + f"You work only in the linked Git worktree {worktree} (branch {branch}, base {base_revision}).\n" + f"Writable paths: {listed}. write_file and edit_file paths outside them are refused; reads are allowed.\n" + "Shell commands run in the worktree; any change outside the writable paths is detected after each step, reverted and ends the run as stopped_on.\n" + f"Acceptance proof: {proof}\nAttempt limit: {limit}\nStop on: {stop}"
}
