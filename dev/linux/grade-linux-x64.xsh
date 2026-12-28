use loopback-linux as loopback

type Scope = {cases: List[Str]}
type Plan = {version: Int, units: Map[Scope]}
type One = {version: Int, units: Map[Scope]}

const ARCHIVE_SHA = "96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a"
const FX_SHA = "4671032e17054153e7bef80e51d191e8f3994d35c156d9d4a5e158825f853cc5"
const NODE_SHA = "53c16a51d14c5d1fcb5d15cd64056afdf83ed352cc45b08763c80fdec5acafb4"

cli main(tree: Path, head: Str, focus: Str) {
  let here = process.script_path()?.parent()
  let dev = here.parent()
  let root = e"X1_ROOT"?
  let units = json.read(dev / "units.json")?.require(Plan)?.units
  let order = ["vertical", "foundation", "provider", "storage", "reducer", "permission", "tools", "cli", "mcp", "acp", "consumer"]
  let ids: List[Str] = collect {
    for name in order {
      yield @units[name].cases
    }
  }
  assert ids.len() == 100
  let plan = json.read(dev / "plan.json")?.require(One)?
  assert plan.version == 1 and plan.units.len() == 1
  assert plan.units["x3"].cases == ids
  let prior = units["vertical"].cases
  assert prior.len() == 8
  assert ids[0..8] == prior
  assert focus.is_empty() or focus in ids
  let source = fp"{root}/.work/wt/fx/zig-out/bin/fx"
  let installed = fp"{e"HOME"?}/.local/bin/fx"
  let uname = system.uname()?
  if uname.sysname != "Linux" or uname.machine != "x86_64" {
    fail f"grade-linux-x64.xsh requires a Linux x86_64 host: {uname.sysname} {uname.machine}"
  }
  let target = "x86_64-linux-musl"
  let built = hash.sha256(source)?.hex()
  let release = hash.sha256(installed)?.hex()
  assert built == FX_SHA
  assert release == FX_SHA
  let runtime_path = fp"{root}/.work/tmp/xsh-release-12ec751eb459b63b7dc98f3336f4f07507a530ba-{target}".resolve()?
  let immutable = hash.sha256(runtime_path)?.hex()
  let runtime_name = runtime_path.name()
  var runtime_sha = ""
  for line in fp"{root}/bootstrap/buildlib-tasks.lock".lines()? {
    let parts = line.split(" ")
    if parts.len() == 5 and parts[1].ends_with(runtime_name) { runtime_sha = parts[3] }
  }
  assert immutable == runtime_sha and !runtime_sha.is_empty()
  let archive = fp"{root}/conformance/x3/xmcp-modules.zip".resolve()?
  assert hash.sha256(archive)?.hex() == ARCHIVE_SHA
  let evaluator = hash.sha256(bytes.from_text(immutable + hash.sha256(here / "grade-linux-x64.xsh")?.hex() + hash.sha256(here / "verify-linux-x64.xsh")?.hex())).hex()
  let node = fp"{e"HOME"?}/.local/bin/node"
  let interpreter = hash.sha256(node)?.hex()
  assert interpreter == NODE_SHA
  var inputs = built + release + interpreter + immutable
  for file in ["loopback.xsh", "plan.json", "units.json", "fixture.sb", "headless.ts", "observations.ts", "consumer.ts", "consumer-run", "projections.json", "x3.ts", "x3.sb", "consumer.sb", "modules.xsh", "hillclimb.xsh", "x3-projections.json", "verify.xsh", "review.xsh", "campaign.xsh", "controls.xsh"] {
    inputs += hash.sha256(dev / file)?.hex()
  }
  for file in ["grade-linux-x64.xsh", "verify-linux-x64.xsh", "loopback-linux.xsh", "headless-linux-x64.ts", "x3-linux.ts", "consumer-linux.ts", "consumer-run-linux", "sandbox-exec-linux", "sandbox-exec-linux.c", "build-sandbox.sh"] {
    inputs += hash.sha256(here / file)?.hex()
  }
  for file in ["bootstrap/buildlib-tasks", "bootstrap/buildlib-tasks.lock", "conformance/x3/xmcp-modules.zip", "xsht-config.ini", "sources.lock.json"] {
    inputs += hash.sha256(fp"{root}/{file}")?.hex()
  }
  let corpus = hash.sha256(bytes.from_text(inputs)).hex()
  let tmpdir = fp"{e"TMPDIR"?}"
  assert tmpdir.exists()?
  let cache = tmpdir / "x3-grade-modules-cache"
  let modules_script = dev / "modules.xsh"
  let builder = run.text --timeout=120s $runtime_path $modules_script -- $tree $archive $runtime_path $cache
  let modules = fp"{builder.trim()}"
  assert modules.exists()?
  let expected = loopback.vertical(source)?
  assert expected.len() == prior.len() and expected == loopback.vertical(installed)?
  let main = tree / "src/main.xsh"
  let ready = main.exists()?
  let x3ready = (tree / "src/acp/server.xsh").exists()? and (tree / "src/mcp/children.xsh").exists()?
  let entry = if ready { main } else { tree / "src/vertical/main.xsh" }
  let files = run.text git -C $tree ls-tree -r HEAD -- src
  for line in files.lines() {
    assert line.ends_with(".xsh")
    if line.ends_with("\tsrc/main.xsh") { assert line.starts_with("100755 blob ") } else { assert line.starts_with("100644 blob ") }
  }
  let observed = loopback.vertical(here / "sandbox-exec-linux", entry, runtime_path, modules)?
  fail "vertical projection mismatch" unless expected == observed
  let frozen = json.read(dev / "projections.json")?.require(Map[Str])?
  assert frozen.len() + prior.len() == 65
  let x3frozen = json.read(dev / "x3-projections.json")?.require(Map[Str])?
  assert x3frozen.len() == 35
  var results: Map[Str] = {}
  if ready {
    let driver = here / "headless-linux-x64.ts"
    let usr = fp"{e"HOME"?}/usr"
    let output = run.text --timeout=240s $node $driver $tree $runtime_path $source $installed $usr $modules
    results = json.decode(output)?.require(Map[Str])?
    fail "headless projection mismatch" unless results == frozen
  }
  var x3results: Map[Str] = {}
  if x3ready {
    let driver = here / "x3-linux.ts"
    let usr = fp"{e"HOME"?}/usr"
    let output = run.text --timeout=240s $node $driver $tree $runtime_path $modules $usr
    x3results = json.decode(output)?.require(Map[Str])?
    fail "x3 projection mismatch" unless x3results == x3frozen
  }
  let cases = collect {
    for i in range(ids.len()) {
      let name = ids[i]
      let parts = name.split(":")
      let present = if i < 65 { ready } else { x3ready }
      var oracle = ""
      if i < 8 {
        oracle = expected[i]
      } else if i < 65 {
        oracle = name + frozen[name]
      } else {
        oracle = name + x3frozen[name]
      }
      var actual = ""
      if present {
        if i < 8 {
          actual = observed[i]
        } else if i < 65 {
          actual = name + results[name]
        } else {
          actual = name + x3results[name]
        }
      }
      let reference = hash.sha256(bytes.from_text(oracle)).hex()
      if name == focus { eprint f"{head} {name} {reference} executed={present}" }
      let reason = if present { "" } else if i < 65 { "missing executable" } else { "missing X3 implementation" }
      yield {profile: parts[0], id: parts[1], reference, expected: "matched", applicable: true,
             artifact: if present { hash.sha256(bytes.from_text(actual)).hex() } else { "" }, observed: if present { "matched" } else { "" },
             outcome: if present { "native" } else { "unsupported" }, reason: reason}
    }
  }
  print (json.encode({version: 1, subject: head, evaluator, corpus, cases})?)
}
