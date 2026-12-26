##! Build a relocatable release artifact for one pinned XSH runtime target.

use archive
use composition.environment
use fs
use hash
use json
use process
use random

type TargetRow = {url: Str, size: Int, sha256: Str}

type Build = {target: Str, runtime_sha256: Str, archive: Str, bytes: Int, sha256: Str, files: List[Any]}

proc lock_rows(tree: Path) -> Result[Map[TargetRow], Error> {
  var rows: Map[TargetRow] = {}
  for line in (tree / "bootstrap/buildlib-tasks.lock").lines()? {
    let parts = line.split(" ")
    guard parts.len() == 5 else { continue }
    let name = parts[0]
    let url = parts[1]
    let size = parts[2] as Int
    let digest = parts[3]
    return Err(error.failure("invalid runtime lock row")) unless rx"^[0-9a-f]{64}$".matches(digest) and size > 0
    rows[name] = TargetRow(url:, size:, sha256: digest)
  }
  Ok(rows)
}

pure lock_name(target: Str) -> Str {
  return "aarch64-apple-darwin" when target == "darwin-arm64"
  return "aarch64-unknown-linux-musl" when target == "linux-arm64"
  return "x86_64-unknown-linux-musl" when target == "linux-x64"
  target
}

proc select_target(tree: Path, target: Str, runtime: Path) -> Result[TargetRow, Error] {
  let rows = lock_rows(tree)?
  let name = lock_name(target)
  guard let row = rows.get(name) else { return Err(error.failure(f"no pinned runtime for {target}")) }
  let runtime_sha = hash.sha256(runtime)?.hex()
  fail "runtime digest mismatch" unless runtime_sha == row.sha256
  let size = fs.stat(runtime, follow_symlinks: true)?.size
  fail "runtime size mismatch" unless size == row.size
  Ok(row)
}

proc module_rows(tree: Path, archive_sha: Str) -> Result[Map[Str], Error> {
  var rows: Map[Str] = {}
  var expected_archive = ""
  for line in (tree / "bootstrap/buildlib-tasks.lock").lines()? {
    let parts = line.split(" ")
    if parts.len() == 4 and parts[0] == "archive" {
      expected_archive = parts[3]
    }
    if parts.len() == 3 and parts[0] == "module" {
      rows[parts[1]] = parts[2]
    }
  }
  fail "runtime archive digest mismatch" unless expected_archive == archive_sha
  Ok(rows)
}

proc staged_modules(tree: Path, destination: Path) -> Result[List[Any], Error> {
  let archive_path = tree / "conformance/x3/xmcp-modules.zip"
  let digest = hash.sha256(archive_path)?.hex()
  let rows = module_rows(tree, digest)?
  archive.extract(archive_path, destination, .Zip, collision: .Refuse, links: .Refuse, special: .Refuse)
  var seen = 0
  for entry in fs.walk(destination, gitignore: false, hidden: true, stat: true)? {
    let relative = f"{entry.path.relative_to(destination)}"
    continue when relative == "." or entry.kind == "dir"
    guard entry.kind == "file" else { fail f"unexpected {entry.kind} in module archive: {relative}" }
    guard let expected = rows.get(relative) else { fail f"unexpected module: {relative}" }
    fail f"module digest mismatch: {relative}" unless hash.sha256(entry.path)?.hex() == expected
    seen += 1
  }
  fail f"incomplete module archive: {seen} of {rows.len()}" unless seen == rows.len()
  Ok([{path: "modules", files: seen, archive_sha256: digest}])
}

proc launcher_triple(target: Str) -> Result[Str, Error] {
  return Ok("aarch64-macos") when target == "darwin-arm64"
  return Ok("aarch64-linux-musl") when target == "linux-arm64"
  return Ok("x86_64-linux-musl") when target == "linux-x64"
  Err(error.failure(f"no launcher target for {target}"))
}

## Compile dev/launcher.c for one target into the artifact root as `xfx`.
proc build_launcher(tree: Path, root: Path, target: Str) {
  guard let zig = process.which("zig") else { fail "zig is required to build the xfx launcher" }
  let triple = launcher_triple(target)?
  let temp = fp"{e"TMPDIR"?}".resolve()?
  let scratch = temp / f"xfx-launcher-{target}-{random.secure_bytes(4)?.hex()}"
  scratch.mkdir()
  var env_map = environment.scrubbed_env() ?? { |_| return Err(error.failure("environment unavailable")) }
  env_map["ZIG_LOCAL_CACHE_DIR"] = bytes.from_text(f"{scratch}/local")
  env_map["ZIG_GLOBAL_CACHE_DIR"] = bytes.from_text(f"{scratch}/global")
  let output = f"{root / "xfx"}"
  let argv = [f"{zig}", "cc", "-O2", "-target", triple, "-s", "-fno-sanitize=all", "-o", output, f"{tree / "dev/launcher.c"}"]
  let plan = process.command_argv(f"{zig}", argv, cwd: temp, env: env_map, timeout: 120s)?
  let captured = process.capture(plan, max_output: 65536)?
  let message = (captured.stderr.utf8() ?? "").trim()
  let _ = run rm -rf -- $scratch
  guard captured.status.ok else { fail f"launcher build failed: {message}" }
  Ok(())
}

proc staging(tree: Path, target: Str, runtime: Path) -> Result[Path, Error> {
  let temp = fp"{e"TMPDIR"?}".resolve()?
  let root = temp / f"xfx-artifact-{target}-{random.secure_bytes(4)?.hex()}"
  (root / "bin").mkdir()
  let _ = fs.copy_file(runtime, root / "bin/xsh", overwrite: false, mode: 0o755)?
  let copied = fs.copy_tree(tree / "src", root / "src", parents: false, overwrite: false, follow_symlinks: false)?
  fail "unexpected symlinks in src" unless copied.symlinks == 0
  let module_info = staged_modules(tree, root / "modules")?
  (root / "xsht-config.ini").write("module_path = src\n  modules\n")
  build_launcher(tree, root, target)
  Ok(root)
}

proc collect_files(root: Path) -> Result[List[Any], Error> {
  let entries: List[Any] = collect {
    for entry in fs.walk(root, gitignore: false, hidden: true, stat: true)? {
      let relative = f"{entry.path.relative_to(root)}"
      continue when relative == "."
      continue when entry.kind == "dir"
      guard entry.kind == "file" else { fail f"unexpected {entry.kind} in artifact staging: {relative}" }
      let digest = hash.sha256(entry.path)?.hex()
      yield {path: relative, size: entry.size, sha256: digest}
    }
  }
  Ok(entries)
}

proc build(tree: Path, target: Str, runtime: Path, output: Path) -> Result[Build, Error> {
  let row = select_target(tree, target, runtime)?
  let root = staging(tree, target, runtime)?
  let files = collect_files(root)?
  let compressed = output
  fail f"output already exists: {compressed}" if compressed.exists() ?? false
  archive.create(dest: compressed, root:, entries: [p"."], format: .Tar, compression: .Xz)
  run rm -rf -- $root
  let bytes = fs.stat(compressed, follow_symlinks: true)?.size
  let archive_sha = hash.sha256(compressed)?.hex()
  Ok(Build(target:, runtime_sha256: row.sha256, archive: f"{compressed}", bytes:, sha256: archive_sha, files:))
}

cli main(tree: Path, target: Str, runtime: Path, output: Path) {
  let result = build(tree, target, runtime, output)?
  print (json.encode(result)?)
}
