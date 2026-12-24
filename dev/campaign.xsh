type Scope = {cases: List[Str]}
type Units = {units: Map[Scope]}
type Delta = {remaining: List[Str]}
const STORE = p".work/tmp/x2.git"
const TRUST = p".work/tmp/x2-trust.git"

cli main(operation: Str, unit: Str, head: Str, lease: Str, focus: Str) {
  let usr = fp"{e"X1_USR"?}"
  let revision = run.text git -C $usr rev-parse HEAD
  let dirty = run.text git -C $usr status --porcelain
  assert revision.trim() == "faa7bfd9fe6e23779552e608a4607b66e3117f02" and dirty.is_empty()
  let root = e"X1_ROOT"?
  if operation == "init" {
    let changes = run.text git status --porcelain
    fail "initialize from a clean controller" unless changes.is_empty()
    let base = run.text git rev-parse HEAD
    let main = run.text git rev-parse refs/heads/main
    assert base == main
    run git clone -q --bare --no-local --ref-format=reftable --single-branch -b main . $STORE
    run git clone -q --bare --no-local --single-branch -b main . $TRUST
    let tree = run.text git -C $TRUST rev-parse HEAD:dev
    let controller = run.text git -C $TRUST commit-tree tree.trim() -m "XFX headless controller"
    run git -C $TRUST update-ref HEAD controller.trim() base.trim()
  }
  let action = if operation == "unit" { "run" } else { operation }
  if !head.is_empty() {
    assert rx"^[0-9a-f]{40}$".matches(head)
    run git -C $STORE fetch -q $root $head
  }
  let flags = collect {
    if !unit.is_empty() { yield "--unit"; yield unit }
    if !head.is_empty() { yield "--head"; yield head }
    if !lease.is_empty() { yield "--lease"; yield lease }
    if !focus.is_empty() { yield "--focus"; yield focus }
  }
  let store = STORE.resolve()?
  let trust = TRUST.resolve()?
  let output = cd (usr) {
    run.text sh bootstrap/xsh-run aarch64-apple-darwin bootstrap/xsh-runtime.lock tools/hillclimb/runner.xsh -- $store $trust $action @flags
  }?
  if !output.is_empty() { print (output.trim()) }
  if operation == "unit" {
    let units = json.read(p"dev/units.json")?.require(Units)?.units
    fail "unknown unit" unless unit in units
    let delta = json.decode(output)?.require(Delta)?
    for id in units[unit].cases { fail f"missing {id}" if id in delta.remaining }
  }
}
