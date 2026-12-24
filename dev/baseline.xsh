use loopback
use stdlib.source_locks as locks

const FX = "0db4188985e20569bbba8feabcb0fe8c7502c697"
const ROOT = p".work/wt/fx"
const ZIG = p".work/tmp/compiler/zig-0.17.1-aarch64-apple-darwin/bin/zig"

proc inventory(name: Str, pattern: Str, files: Str, expected: Str) {
  let rows = run.text git -C $ROOT grep -nE $pattern $FX -- $files
  let digest = hash.sha256(bytes.from_text(rows)).hex()
  fail f"{name} declaration inventory changed: {digest}" unless digest == expected
  fp".work/tmp/{name}.txt".write_atomic(rows)
  print f"{name} declarations {rows.count_lines()} {digest}"
}

proc probe(binary: Path, workspace: Path, flags: List[Str]) -> Result[Str] {
  let start = time.monotonic()?
  let result = cd (workspace) {
    run.capture --text --timeout=10s env -i HOME=$workspace TMPDIR=$workspace PATH=/usr/bin:/bin:/usr/sbin:/sbin TERM=dumb $binary @flags
  }?
  print f"{flags.join(" ")} ns through exit {time.monotonic()? - start}"
  fail f"{binary} failed with {flags.join(" ")}" unless result.status.ok
  Ok(json.encode({stdout: result.stdout, stderr: result.stderr})?)
}

proc verify(binary: Path, flags: List[Str], expected: Str) {
  tempdir first {
    tempdir second {
      let output = probe(binary, first, flags)?
      assert output == probe(binary, second, flags)?
      let digest = hash.sha256(bytes.from_text(output)).hex()
      fail f"{flags.join(" ")} changed: {digest}" unless digest == expected
      print f"{flags.join(" ")} {digest}"
    }
  }
}

proc profile(binary: Path) {
  print f"{binary} {hash.sha256(binary)?.hex()}"
  verify(binary, ["--version"], "eb063a758d88b1ace8c857fa431aa5eac675e5f2e69ebe449242cdd28f042984")
  tempdir home {
    let program = f"{binary}"
    let command = process.command_argv(program, [program, "--version"], cwd: home, env_clear: true, env: {HOME: f"{home}", TMPDIR: f"{home}", PATH: "/usr/bin:/bin:/usr/sbin:/sbin", TERM: "dumb"})
    let start = time.monotonic()?
    let child = process.spawn_duplex(command, 10s)?
    child.close_stdin()
    assert child.read_stdout(1)? == b"0"
    print f"version first byte ns {time.monotonic()? - start}"
    let status = wait child?
    assert status.ok
  }
  verify(binary, ["--help"], "08df173624b8e0fc21fedbfaf832da077f1dce0a5d2e6d6b9f6d7e511c9307a5")
  verify(binary, ["ask", "--help"], "722740aad117723261133845cae1d80cb46f57afb0e5411c3e257cac01b4ef7d")
  for _ in range(2) {
    loopback.ask(binary)
  }
  print "ask, resume, allowed read and denied read passed twice"
}

cli main(installed: Path) {
  let revision = run.text git -C $ROOT rev-parse HEAD
  let dirty = run.text git -C $ROOT status --porcelain
  fail "expected clean pinned FX source" unless revision.trim() == FX and dirty.is_empty()
  let sources = locks.load_sources(p"sources.lock.json")?
  for item in sources { locks.verify_file(p".work/tmp" / item.name, item) }
  let compiler = ZIG.resolve()?
  fail "wrong Zig compiler" unless hash.sha256(compiler)?.hex() == "f8471d0deafcfceef54c881f4bff66cecd0380bb4e36732ff171d2aeff4c7b44"
  fail "wrong installed FX" unless hash.sha256(installed)?.hex() == "dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597"
  inventory("zig", "^[[:space:]]*test[[:space:]]", "*.zig", "2d536494caf739d7e0038637edcff1d7b01aee921f96d7c244da4084ad6bd88c")
  inventory("e2e", r"^[[:space:]]*(test|it)(\.|\()", "tests/e2e/*.test.ts", "a42977eac24df67ae606ec76d402eb945f04fe81cfa14f59d78484ca7d0538c2")
  inventory("python", "^[[:space:]]*(async )?def test_", "*.py", "934d66a5c5f067445f95cc6e04ab929a220c15902dc5673eecfa1adb3c0c246d")
  inventory("typescript", r"^[[:space:]]*(test|it)(\.|\()", "*.test.ts", "07f40b35dacf63ff12934091df09a165431e01a265dbbd464f96c6cdbffc4cea")
  inventory("options", "FX_[A-Z_]+|--[a-z][a-z-]+", "src/*.zig", "469aebf86f77d2e6bc44ee4e28deb63580dbe007a92c33a56dd5d7b27cfda7fa")
  let files = run.text git -C $ROOT ls-tree -r $FX tests benchmarks scripts
  assert hash.sha256(bytes.from_text(files)).hex() == "3ebcd42775ddf038927e1697021dd53dc7a365578517c63e736157f66dcafb85"
  p".work/tmp/files.txt".write_atomic(files)
  run make -C $ROOT build ZIG=$compiler
  profile((ROOT / "zig-out/bin/fx").resolve()?)
  profile(installed)
}
