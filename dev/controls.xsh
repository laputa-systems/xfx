use hillclimb
use loopback

type Claim = {nonce: Str}
type State = {claims: Map[Claim]}
type LedgerCase = {outcome: Str}
type Ledger = {cases: List[LedgerCase]}

proc rejects(tree: Path, store: Path, trust: Path, head: Str, lease: Str) {
  let result = cd (tree) {
    run.capture --text --timeout=60s sh bootstrap/xsh-run aarch64-apple-darwin bootstrap/xsh-runtime.lock tools/hillclimb/runner.xsh -- $store $trust land --unit x3 --head $head --lease $lease
  }?
  assert !result.status.ok
}

tempdir dir {
  let root = dir / "src/vertical"
  root.mkdir()
  (dir / "xsht-config.ini").write("module_path = .\n")
  let entry = root / "main.xsh"
  let note = dir / "note.txt"
  note.write("unchanged")
  (dir / ".fx").mkdir()
  let flags = loopback.sandbox(entry, dir, note, 1, true, applet.current_exe()?, dir)?
  for bad in [f"run \"{e"HOME"?}/.local/bin/fx\" --version", "p\"note.txt\".write(\"bad\")", "print (p\"note.txt\".read_text()?)"] {
    entry.write(bad)
    let result = cd (dir) {
      run.capture --text --timeout=5s env -i HOME=$dir TMPDIR=$dir /usr/bin/sandbox-exec @flags
    }?
    assert result.status.signal_number()? == 9, result.stderr
    assert note.read_text()? == "unchanged"
  }
  let tree = hillclimb.resolve()?
  let store = dir / "control.git"
  run git clone -q --mirror --ref-format=reftable .work/tmp/x3.git $store
  let trust = p".work/tmp/x3-trust.git".resolve()?
  let initial = run.text git -C $store rev-parse refs/heads/main
  let base = initial.trim()
  let state = run.text git -C $store rev-parse refs/hillclimb/state
  let report = run.text git -C $store cat-file blob refs/hillclimb/reports/$base
  let accepted = dir / "accepted.json"
  let altered = dir / "altered.json"
  accepted.write(report)
  let ledger = json.read(accepted)?.require(Ledger)?
  var pending = -1
  for index in range(ledger.cases.len()) {
    if pending < 0 and ledger.cases[index].outcome != "native" { pending = index }
  }
  var filters = ["del(.cases[0])", ".corpus = (\"a\" * 64)"]
  if pending >= 0 {
    filters += [f".cases[{pending}].outcome = \"native\""]
  }
  for filter in filters {
    let changed = run.text jaq $filter $accepted
    altered.write(changed)
    let compare = cd (tree) {
      run.capture --text sh bootstrap/xsh-run aarch64-apple-darwin bootstrap/xsh-runtime.lock tools/hillclimb/compare.xsh -- $accepted $base $altered $base
    }?
    assert !compare.status.ok
  }
  let worker = dir / "worker"
  run git clone -q $store $worker
  let lane = worker / "src/main.xsh"
  lane.write("print \"wrong answer\"\n")
  run git -C $worker add src/main.xsh
  run git -C $worker -c user.name=Fixture -c "user.email=fixture@example.invalid" -c commit.gpgsign=false commit -qm wrong
  let tip = run.text git -C $worker rev-parse HEAD
  run git -C $store fetch -q $worker main
  let claims = run.text git -C $store cat-file blob refs/hillclimb/state
  let lease = json.decode(claims)?.require(State)?.claims["x3"]
  let outcome = cd (tree) {
    run.capture --text --timeout=60s sh bootstrap/xsh-run aarch64-apple-darwin bootstrap/xsh-runtime.lock tools/hillclimb/runner.xsh -- $store $trust run --head tip.trim()
  }?
  assert !outcome.status.ok
  rejects(tree, store, trust, tip.trim(), lease.nonce)
  let after = run.text git -C $store rev-parse refs/heads/main
  let saved = run.text git -C $store rev-parse refs/hillclimb/state
  assert initial == after and saved == state
  print "fallback, write, denied read, dropped ID, corpus drift, forged pass and incorrect landing rejected"
}
