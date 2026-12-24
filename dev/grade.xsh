use loopback

type Scope = {cases: List[Str]}
type Plan = {version: Int, units: Map[Scope]}

cli main(tree: Path, head: Str, focus: Str) {
  let here = process.script_path()?.parent()
  let plan = json.read(here / "plan.json")?.require(Plan)?
  let ids = plan.units["vertical"].cases
  assert ids == ["fx:ask-json", "omlx:stream-low", "sessions:resume-history", "permissions:read-note", "permissions:deny-note", "tools:invalid-arguments", "fx:cancel-before-response", "fx:unsupported-command"]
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
  let corpus = hash.sha256(bytes.from_text(built + release + hash.sha256(here / "loopback.xsh")?.hex() + hash.sha256(here / "plan.json")?.hex())).hex()
  let expected = loopback.vertical(source)?
  assert expected.len() == ids.len() and expected == loopback.vertical(installed)?
  let entry = tree / "src/vertical/main.xsh"
  let present = entry.exists()?
  let observed = if present {
    let files = run.text git -C $tree ls-tree -r HEAD -- src/vertical
    for line in files.lines() { assert line.starts_with("100644 blob ") and line.ends_with(".xsh") }
    loopback.vertical(p"/usr/bin/sandbox-exec", entry)?
  } else { [] }
  fail "projection mismatch" if present and expected != observed
  let cases = collect {
    for i in range(ids.len()) {
      let name = ids[i]
      let parts = name.split(":")
      let reference = hash.sha256(bytes.from_text(expected[i])).hex()
      if name == focus { eprint f"{head} {name} {reference} executed={present}" }
      yield {profile: parts[0], id: parts[1], reference, expected: "matched", applicable: true,
             artifact: if present { hash.sha256(bytes.from_text(observed[i])).hex() } else { "" }, observed: if present { "matched" } else { "" },
             outcome: if present { "native" } else { "unsupported" }, reason: if present { "" } else { "missing executable" }}
    }
  }
  print (json.encode({version: 1, subject: head, evaluator, corpus, cases})?)
}
