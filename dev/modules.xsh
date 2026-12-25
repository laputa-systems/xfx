##! Qualify the pinned Buildlib nested launcher offline against the XMCP archive.

const ARCHIVE_SHA = "5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb"
const MODULE_FILES = [
  "mcp.xsh",
  "mcp/client.xsh",
  "mcp/dispatch.xsh",
  "mcp/headers.xsh",
  "mcp/legacy.xsh",
  "mcp/link.xsh",
  "mcp/oauth.xsh",
  "mcp/protocol.xsh",
  "mcp/schema.xsh",
  "mcp/seal.xsh",
  "mcp/sse.xsh",
  "mcp/stdio.xsh",
  "mcp/uri_template.xsh",
  "mcp/url.xsh",
]

proc prepare(consumer: Path, tree: Path) {
  let bootstrap = consumer / "bootstrap"
  bootstrap.mkdir()
  let _ = fs.copy_file(tree / "bootstrap/buildlib-tasks", bootstrap / "buildlib-tasks")?
  let _ = fs.copy_file(tree / "bootstrap/buildlib-tasks.lock", bootstrap / "buildlib-tasks.lock")?
  let _ = fs.copy_file(tree / "bootstrap/buildlib-extract.xsh", bootstrap / "buildlib-extract.xsh")?
  let _ = fs.copy_file(tree / "bootstrap/buildlib-publish.xsh", bootstrap / "buildlib-publish.xsh")?
}

proc catalog(consumer: Path) {
  let text = """use mcp
use mcp.client
let config = client.options("xfx", "0")
let path = e"XSH_MODULE_PATH" ?? ""
print f"{config.name} {path}"
"""
  (consumer / "catalog.xsh").write(text)
}

proc run_catalog(consumer: Path, shim: Path, cache: Path, assets: Bool, archive: Path, runtime: Path) {
  let path = f"{shim}:{e"PATH" ?? "/usr/bin:/bin"}"
  var extra = []
  if assets {
    extra = [f"BUILDLIB_XSH_LIBRARY_ASSET={archive}", f"BUILDLIB_XSH_RUNTIME_ASSET={runtime}"]
  }
  var arguments = ["env", "-i", f"HOME={consumer}", f"TMPDIR={consumer}", f"XDG_CACHE_HOME={cache}", f"PATH={path}", "XSH_PREPARED_CACHE=off"]
  arguments += extra
  arguments += ["sh", "bootstrap/buildlib-tasks", "catalog.xsh"]
  let command: NonEmpty[Str] = arguments.require()?
  cd (consumer) {
    run.capture --text --timeout=60s @command
  }?
}

proc shadow_run(consumer: Path, shim: Path, cache: Path, shadow: Path) {
  let path = f"{shim}:{e"PATH" ?? "/usr/bin:/bin"}"
  cd (consumer) {
    run.capture --text --timeout=60s env -i HOME=$consumer TMPDIR=$consumer XDG_CACHE_HOME=$cache PATH=$path XSH_PREPARED_CACHE=off XSH_MODULE_PATH=$shadow sh bootstrap/buildlib-tasks catalog.xsh
  }?
}

proc runtime_digest(tree: Path, runtime: Path) -> Result[Str, Error] {
  let name = runtime.name()
  let lock = (tree / "bootstrap/buildlib-tasks.lock").read_text()?
  for line in lock.lines() {
    let parts = line.split(" ")
    return Ok(parts[3]) when parts.len() == 5 and parts[1].ends_with(name)
  }
  fail "runtime asset is not pinned in bootstrap/buildlib-tasks.lock"
}

cli main(tree: Path, archive: Path, runtime: Path, cache: Path) {
  assert hash.sha256(archive)?.hex() == ARCHIVE_SHA
  assert hash.sha256(runtime)?.hex() == runtime_digest(tree, runtime)?
  if cache.exists() ?? false {
    run rm -rf -- $cache
  }
  cache.mkdir()
  let tmp = e"TMPDIR"?
  let base = fp"{tmp}".resolve()?
  let root = fs.tempdir_in(base)?
  let temp = root.host_path()?
  {
    let consumer = temp / "consumer"
    consumer.mkdir()
    prepare(consumer, tree)
    catalog(consumer)
    let shim = temp / "shim"
    shim.mkdir()
    let curl = shim / "curl"
    curl.write("#!/bin/sh\nexit 99\n")
    run chmod 755 $curl
    let first = run_catalog(consumer, shim, cache, true, archive, runtime)
    assert first.status.ok
    let parts = first.stdout.trim().lines()[0].split(" ")
    assert parts.len() == 2 and parts[0] == "xfx"
    let expected = f"{cache}/buildlib-xsh/buildlib-{ARCHIVE_SHA}"
    assert parts[1] == expected
    let modules = fp"{parts[1]}"
    assert modules.exists()?
    let listed = run.text find $modules -type f
    let files: List[Str] = collect {
      for line in listed.trim().lines() {
        let relative = fp"{line}".relative_to(modules)?
        yield f"{relative}"
      }
    }
    assert files.len() == MODULE_FILES.len()
    for name in MODULE_FILES {
      assert name in files
    }
    let links = run.text find $modules -type l
    assert links.trim().is_empty()
    let warm = run_catalog(consumer, shim, cache, false, archive, runtime)
    assert warm.status.ok
    assert warm.stdout.trim().lines()[0].split(" ")[1] == expected
    let shadow = temp / "shadow"
    shadow.mkdir()
    let injected = shadow_run(consumer, shim, cache, shadow)
    assert injected.status.ok
    assert injected.stdout.trim().lines()[0].split(" ")[1] == expected
    let bad = temp / "bad"
    bad.mkdir()
    prepare(bad, tree)
    catalog(bad)
    let lock = (bad / "bootstrap/buildlib-tasks.lock").read_text()?
    let wrong = lock.replace("452c71d56b673f6c5d3587e6ee2c0911ba37dab3226ce2aba70af8a547e9e0f5", with: "0000000000000000000000000000000000000000000000000000000000000000")
    assert wrong != lock
    (bad / "bootstrap/buildlib-tasks.lock").write(wrong)
    let refused = run_catalog(bad, shim, temp / "bad-cache", true, archive, runtime)
    assert !refused.status.ok
    let damaged = temp / "damaged"
    damaged.mkdir()
    prepare(damaged, tree)
    catalog(damaged)
    let damaged_cache = temp / "damaged-cache"
    let _ = run.text cp -R $cache $damaged_cache
    let member = damaged_cache / f"buildlib-xsh/buildlib-{ARCHIVE_SHA}/mcp/client.xsh"
    member.remove()
    let broken = run_catalog(damaged, shim, damaged_cache, false, archive, runtime)
    assert !broken.status.ok
    print $expected
  }
}
