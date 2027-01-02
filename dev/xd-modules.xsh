##! Refresh the frozen pinned xd module tree and its lock from an xd checkout, so `dev/artifact.xsh`
##! can verify and package the xd module inside every release archive.
##!
##!   XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD" TMPDIR="$PWD/.work/tmp" \
##!     xsh dev/xd-modules.xsh -- "$PWD" "$HOME/repos/laputa-systems/xd" <revision> <head>
##!
##! `<revision>` is the 40-hex commit the frozen files come from; `<head>` records the reviewed head
##! at that revision (use the same value when there is no separate head). The xd tree must carry exactly the locked file set,
##! so a new xd module needs a deliberate update of `FILES` here. After a refresh, update the
##! `conformance/x3/xd-modules*` rows in `conformance/inputs.sha256` to the printed digests.

use hash
use process

const FILES = [
  "xd.xsh",
  "xd/delegate.xsh",
  "xd/gate.xsh",
  "xd/model.xsh",
  "xd/observe.xsh",
  "xd/runtime.xsh",
  "xd/state.xsh",
]

proc git_out(checkout: Path, argv: List[Str]) -> Result[Bytes, Error] {
  let plan = process.command_argv("/usr/bin/git", ["git", "-C", f"{checkout}", @argv], stdin: p"/dev/null", timeout: 30s)?
  let captured = process.capture(plan, max_output: 4194304)?
  guard captured.status.ok else { fail f"git {argv.join(" ")} failed: {captured.stderr.decode_lossy().trim()}" }
  Ok(captured.stdout)
}

cli main(tree: Path, checkout: Path, revision: Str, head: Str) {
  assert rx"^[0-9a-f]{40}$".matches(revision), "revision must be a 40-hex commit id"
  assert rx"^[0-9a-f]{40}$".matches(head), "head must be a 40-hex commit id"
  let _ = git_out(checkout, ["cat-file", "-e", f"{revision}^{{commit}}"])?
  let listed = (git_out(checkout, ["ls-tree", "-r", "--name-only", revision, "--", "xd.xsh", "xd"])?).decode_lossy().trim()
  let present = [name for name in listed.split("\n") if !name.is_empty()]
  let unexpected = [name for name in present if !(name in FILES)]
  let missing = [name for name in FILES if !(name in present)]
  fail f"xd {revision} has unlisted files: {unexpected.join(", ")}" unless unexpected.is_empty()
  fail f"xd {revision} is missing files: {missing.join(", ")}" unless missing.is_empty()
  let destination = tree / "conformance/x3/xd-modules"
  (destination / "xd").mkdir()
  let rows = collect {
    for name in FILES {
      let path = destination / name
      path.write(git_out(checkout, ["show", f"{revision}:{name}"])?)
      let digest = hash.sha256(path)?.hex()
      yield f"    \"{name}\": \"{digest}\""
    }
  }
  let joined = rows.join(",\n")
  let lock = "{\n  \"schema_version\": 1,\n  \"repository\": \"https://github.com/laputa-systems/xd\",\n  \"revision\": \"" + revision + "\",\n  \"head\": \"" + head + "\",\n  \"files\": {\n" + joined + "\n  }\n}\n"
  (tree / "conformance/x3/xd-modules.lock").write(lock)
  print f"refreshed {FILES.len()} files from xd {revision} (head {head})"
}
