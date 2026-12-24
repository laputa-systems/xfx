use loopback

type Scope = {cases: List[Str]}
type Plan = {version: Int, units: Map[Scope]}

cli main(tree: Path, head: Str, focus: Str) {
  let here = process.script_path()?.parent()
  let plan = json.read(here / "plan.json")?.require(Plan)?
  let ids = plan.units["headless"].cases
  let units = json.read(here / "units.json")?.require(Plan)?.units
  let prior = units["vertical"].cases
  assert ids.len() == 65
  assert prior == ["fx:ask-json", "omlx:stream-low", "sessions:resume-history", "permissions:read-note", "permissions:deny-note", "tools:invalid-arguments", "fx:cancel-before-response", "fx:unsupported-command"]
  assert focus.is_empty() or focus in ids
  let root = e"X1_ROOT"?
  let source = fp"{root}/.work/wt/fx/zig-out/bin/fx"
  let installed = fp"{e"HOME"?}/.local/bin/fx"
  let built = hash.sha256(source)?.hex()
  let release = hash.sha256(installed)?.hex()
  assert built == "6f7d2cdffa520492f4d9286189deed46c286c855e2ac23f0fd871c2ddaad8c10"
  assert release == "dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597"
  let runtime = hash.sha256(applet.current_exe()?)?.hex()
  let evaluator = hash.sha256(bytes.from_text(runtime + hash.sha256(here / "grade.xsh")?.hex() + hash.sha256(here / "verify.xsh")?.hex())).hex()
  let node = fp"{e"HOME"?}/.local/bin/node"
  let interpreter = hash.sha256(node)?.hex()
  assert interpreter == "dd4bddbcbdb164dad81b35c610223711f43b3ff77c6c93115eb1dfa54aed1c13"
  var inputs = built + release + interpreter
  for file in ["loopback.xsh", "plan.json", "units.json", "fixture.sb", "headless.ts", "observations.ts", "consumer.ts", "consumer-run", "projections.json"] {
    inputs += hash.sha256(here / file)?.hex()
  }
  let corpus = hash.sha256(bytes.from_text(inputs)).hex()
  let expected = loopback.vertical(source)?
  assert expected.len() == prior.len() and expected == loopback.vertical(installed)?
  let main = tree / "src/main.xsh"
  let ready = main.exists()?
  let entry = if ready { main } else { tree / "src/vertical/main.xsh" }
  let files = run.text git -C $tree ls-tree -r HEAD -- src
  for line in files.lines() {
    assert line.ends_with(".xsh")
    if line.ends_with("\tsrc/main.xsh") { assert line.starts_with("100755 blob ") } else { assert line.starts_with("100644 blob ") }
  }
  let observed = loopback.vertical(p"/usr/bin/sandbox-exec", entry)?
  fail "vertical projection mismatch" unless expected == observed
  let frozen = json.read(here / "projections.json")?.require(Map[Str])?
  assert frozen.len() + prior.len() == ids.len()
  var results: Map[Str] = {}
  if ready {
    let driver = here / "headless.ts"
    let usr = fp"{e"HOME"?}/usr"
    let engine = applet.current_exe()?
    let output = run.text --timeout=240s $node $driver $tree $engine $source $installed $usr
    results = json.decode(output)?.require(Map[Str])?
    fail "headless projection mismatch" unless results == frozen
  }
  let cases = collect {
    for i in range(ids.len()) {
      let name = ids[i]
      let parts = name.split(":")
      let present = i < prior.len() or ready
      let oracle = if i < prior.len() { assert prior[i] == name; expected[i] } else { name + frozen[name] }
      let actual = if i < prior.len() { observed[i] } else if ready { name + results[name] } else { "" }
      let reference = hash.sha256(bytes.from_text(oracle)).hex()
      if name == focus { eprint f"{head} {name} {reference} executed={present}" }
      yield {profile: parts[0], id: parts[1], reference, expected: "matched", applicable: true,
             artifact: if present { hash.sha256(bytes.from_text(actual)).hex() } else { "" }, observed: if present { "matched" } else { "" },
             outcome: if present { "native" } else { "unsupported" }, reason: if present { "" } else { "missing executable" }}
    }
  }
  print (json.encode({version: 1, subject: head, evaluator, corpus, cases})?)
}
