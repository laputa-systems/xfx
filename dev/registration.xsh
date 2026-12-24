const ROOT = p".work/wt/fx"

cli main(bun: Path, jaq: Path, python: Path) {
  fail "wrong Bun" unless hash.sha256(bun)?.hex() == "6db27ac1dcb100166c9ea64812d918823c45180dbeda1786aa8ca34f2bf4751d"
  fail "wrong jaq" unless hash.sha256(jaq)?.hex() == "4eebabf81ee715505b9a5ee6c06ac08aa9cc38409020fde660af8057fdd5bdfc"
  fail "wrong Python" unless hash.sha256(python)?.hex() == "87449fe1798666be83a4ded16247df3692f9a018284af08fe09038ad394cbc39"
  let dirty = run.text git -C $ROOT status --porcelain
  let head = run.text git -C $ROOT rev-parse HEAD
  assert dirty.is_empty() and head.trim() == "0db4188985e20569bbba8feabcb0fe8c7502c697"
  tempdir home {
    let adapter = p"dev/zig_names.py".resolve()?
    let names = cd (ROOT) {
      run.text env -i HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin $python -B -I $adapter
    }?
    fail "FX unit shard roster changed" unless hash.sha256(bytes.from_text(names)).hex() == "ddc3749e7b16f85b426f282fbbe8c2b50361a24001e4ca12b98a661e0d70cd55"
    p".work/tmp/names.json".write_atomic(names)
    let suite = home / "tests.xml"
    let result = cd (ROOT) {
      run.capture --text --timeout=180s env -i FX_TLA_AUTH_SEED=692886072 HOME=$home TMPDIR=$home PATH=/usr/bin:/bin:/usr/sbin:/sbin $bun test -t "a^" --reporter=junit --reporter-junit-suites=flat --reporter-outfile=$suite tests/e2e tests/evals tests/tla benchmarks
    }?
    fail "expected pinned provider-auth registration failure" unless result.status.exited_with(1) and "/sdk/chatgpt.js" in result.stderr and "/provider_auth/driver.ts" in result.stderr
    let summary = run.text $jaq --from xml -r "select(.t==\"testsuites\") | [.a.tests,.a.skipped,.a.failures,.a.assertions]|@tsv" $suite
    assert summary.trim() == "8129\t8128\t1\t0"
    let query = ".. | objects | select(.t==\"testcase\") | [.a.file,.a.line,.a.name]|@tsv"
    let rows = run.text $jaq --from xml -r $query $suite
    let raw = home / "registered.tsv"
    raw.write(rows)
    let ordered = run.text env LC_ALL=C sort $raw
    let digest = hash.sha256(bytes.from_text(ordered)).hex()
    fail f"registration drift {digest}" unless digest == "301f8b8690efb66619a88667c2c979303956fc392926e0ba5d316fdcbf5b1299"
    p".work/tmp/registered.tsv".write_atomic(ordered)
    print "23361 named Zig tests, 8128 registered, provider-auth reference failure"
  }
}
