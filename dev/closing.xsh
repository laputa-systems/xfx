##! X4/X6 closing-set runner: every frozen case bound to an exact native test plus the prior grade.

use composition.environment
use fs
use json

type Case = {id: Str, profile: Str, test: Str, note: Str}
type Unmet = {id: Str, reason: Str}
type Prior = {manifest: Str, grade: Str, cases: Int, note: Str}
type Manifest = {version: Int, milestone: Str, prior: Prior?, cases: List[Case], unmet: List[Unmet]}
type ReportCase = {profile: Str, id: Str, reference: Str, expected: Str, applicable: Bool, artifact: Str, observed: Str, outcome: Str, reason: Str}
type Captured = {status: Status, stdout: Bytes, stderr: Bytes}

proc doc_hashes(files: List[Path]) -> Result[Str, Error] {
  let parts = collect {
    for file in files {
      yield f"{file.name()}\n{hash.sha256(file)?.hex()}"
    }
  }
  Ok(hash.sha256(bytes.from_text(parts.join("\n"))).hex())
}

proc case_reference(item: Case) -> Str {
  hash.sha256(bytes.from_text(f"{item.id}\n{item.profile}\n{item.note}")).hex()
}

proc parse_events(path: Path) -> Map[Str] {
  var found: Map[Str] = {}
  return found unless path.exists() ?? false
  let text = path.read_text() ?? { |_| return found }
  for line in text.lines() {
    let trimmed = line.trim()
    continue when trimmed.is_empty()
    let decoded = json.decode(trimmed) ?? { |_| continue }
    if let Ok(fields) = decoded.require(Map[Any]) {
      let event = (fields.get("event") ?? null).require(Str) ?? ""
      if event == "case_finished" {
        let id = (fields.get("case_id") ?? null).require(Str) ?? ""
        let outcome = (fields.get("outcome") ?? null).require(Str) ?? "unknown"
        if !id.is_empty() { found[id] = outcome }
      }
    }
  }
  found
}

proc test_plan(xsht: Path, cases: List[Case], events: Path, tree: Path, env_map: Map[Bytes]) -> Result[Captured, Error] {
  let argv: List[Str] = collect {
    yield f"{xsht}"
    yield "test"
    for item in cases {
      yield "--exact-id"
      yield item.test
    }
    yield "--jobs"
    yield "4"
    yield "--events-jsonl"
    yield f"{events}"
  }
  let plan = process.command_argv(f"{xsht}", argv, cwd: tree, env: env_map, env_clear: true, timeout: 900s)
  Ok(process.capture(plan, max_output: 8388608)?)
}

proc closing_cases(manifest: Manifest, outcomes: Map[Str], focus: Str) -> List[ReportCase] {
  collect {
    for item in manifest.cases {
      let outcome = outcomes.get(item.test) ?? "missing"
      let passed = outcome == "passed"
      let observed = if passed { "matched" } else { outcome }
      let artifact = if passed { hash.sha256(bytes.from_text(f"{item.test}\n{outcome}")).hex() } else { "" }
      let reason = if passed { "" } else if outcome == "missing" { "test not discovered or not run" } else { f"test outcome {outcome}" }
      if item.id == focus { eprint f"closing {item.id} test={item.test} outcome={outcome}" }
      yield ReportCase(profile: item.profile, id: item.id, reference: case_reference(item), expected: "matched", applicable: true,
        artifact:, observed:, outcome: if passed { "native" } else { "unsupported" }, reason:)
    }
  }
}

cli main(milestone: Str, tree: Path, head: Str, focus: Str, mode: Str) {
  let here = process.script_path()?.parent()
  let root = e"X1_ROOT"?
  let manifest_path = here / f"{milestone}-closing.json"
  let manifest = json.read(manifest_path)?.require(Manifest)?
  assert manifest.version == 1
  assert manifest.milestone == milestone
  assert !manifest.cases.is_empty()
  let xsh = fp"{root}/.work/tmp/xsh/target/debug/xsh"
  let xsht = fp"{root}/.work/tmp/xsh/target/debug/xsht"
  let tmpdir = fp"{e"TMPDIR"?}"
  assert tmpdir.exists()?
  let cache = tmpdir / "x4-grade-modules-cache"
  let archive = fp"{root}/conformance/x3/xmcp-modules.zip"
  let uname = system.uname()?
  let target = if uname.sysname == "Darwin" and uname.machine == "arm64" {
    "aarch64-apple-darwin"
  } else if uname.sysname == "Linux" and uname.machine == "aarch64" {
    "aarch64-linux-musl"
  } else if uname.sysname == "Linux" and uname.machine == "x86_64" {
    "x86_64-linux-musl"
  } else {
    fail f"unsupported host for closing set: {uname.sysname} {uname.machine}"
  }
  let runtime_path = fp"{root}/.work/tmp/xsh-release-52c07face589edfd1638557c3671e714f11185bc-{target}".resolve()?
  let module_script = here / "modules.xsh"
  let builder = run.text --timeout=120s $runtime_path $module_script -- $tree $archive $runtime_path $cache
  let modules = fp"{builder.trim()}"
  assert modules.exists()?
  var env_map = environment.scrubbed_env() ?? { |_| return Err(error.failure("environment unavailable")) }
  env_map["XSH_PREPARED_CACHE"] = bytes.from_text("off")
  env_map["XSH_MODULE_PATH"] = bytes.from_text(f"{modules}")
  env_map["TMPDIR"] = bytes.from_text(f"{tmpdir}")
  env_map["X1_ROOT"] = bytes.from_text(root)
  let events = tmpdir / f"{milestone}-events-{head[0..12]}.jsonl"
  let _ = events.remove()
  let tests = if mode == "prior-only" { [] } else { manifest.cases }
  var outcomes: Map[Str] = {}
  var test_status = 0
  if !tests.is_empty() {
    let captured = test_plan(xsht, tests, events, tree, env_map)?
    test_status = captured.status.exit_code() ?? 1
    outcomes = parse_events(events)
  }
  var prior_cases: List[Any] = []
  var prior_native = 0
  if manifest.prior != null and mode != "tests-only" {
    let grade = here / "grade.xsh"
    let plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{grade}", "--", f"{tree}", head, ""], cwd: tree, env: env_map, env_clear: true, timeout: 900s)
    let graded = process.capture(plan, max_output: 8388608)?
    assert graded.status.exited_with(0), f"prior grade failed: {(graded.stderr.utf8() ?? "").byte_slice(0, length: 400)}"
    let graded_text = graded.stdout.utf8() ?? ""
    let report = json.decode(graded_text.trim())?.require(Map[Any])?
    prior_cases = report.get("cases")?.require(List[Any])?
    for row in prior_cases {
      let fields = row.require(Map[Any])?
      if fields.get("outcome")? == "native" { prior_native += 1 }
    }
  }
  let closing_rows = closing_cases(manifest, outcomes, focus)
  var native = 0
  for item in closing_rows {
    if item.outcome == "native" { native += 1 }
  }
  let cases: List[Any] = collect {
    for row in closing_rows { yield row }
  }
  let tests_files = collect {
    if (tree / "tests").exists() ?? false {
      for entry in fs.children(tree / "tests", ordered: true)? {
        yield entry.path
      }
    }
  }
  let inputs = [@tests_files, manifest_path, here / "closing.xsh", here / "grade.xsh", here / "units.json"]
  let corpus = if let Ok(value) = doc_hashes(inputs) { value } else { "" }
  let evaluator = hash.sha256(bytes.from_text(f"{hash.sha256(here / "closing.xsh")?.hex()}\n{hash.sha256(manifest_path)?.hex()}")).hex()
  let summary: Map[Any] = {
    version: 1,
    milestone: milestone,
    subject: head,
    evaluator: evaluator,
    corpus: corpus,
    prior: if prior_cases.is_empty() { null } else { {cases: prior_cases.len(), native: prior_native} },
    cases: [@prior_cases, @cases],
    unmet: manifest.unmet,
    closing: {cases: closing_rows.len(), native: native, test_status: test_status},
  }
  print (json.encode(summary)?)
}
