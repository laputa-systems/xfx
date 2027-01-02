##! Refresh the frozen pinned xd module tree and its lock from an xd checkout, so `dev/artifact.xsh`
##! can verify and package the xd module inside every release archive.
##!
##!   XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$MOD" TMPDIR="$PWD/.work/tmp" \
##!     xsh dev/xd-modules.xsh -- "$PWD" "$HOME/repos/laputa-systems/xd" <revision> <head>
##!
##! `<revision>` is the 40-hex commit the frozen files come from; `<head>` records the reviewed head
##! at that revision (use the same value when there is no separate head). The xd tree must carry
##! exactly the locked file set, so a new xd module needs a deliberate update of `FILES` here.
##! The refreshed tree and lock are staged beside the destination and swapped in only after every
##! file is written and verified; a failure leaves the previous frozen copy untouched. After a
##! refresh, update the `conformance/x3/xd-modules*` rows in `conformance/inputs.sha256` to the
##! printed digests.

use hash
use process
use random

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

proc refresh(tree: Path, checkout: Path, revision: Str, head: Str) -> Result[List[Str], Error> {
  let scratch = tree / f"conformance/x3/xd-modules.refresh-{random.secure_bytes(4)?.hex()}"
  scratch.mkdir()
  defer { let _ = run rm -rf -- $scratch }
  let staged = scratch / "xd-modules"
  (staged / "xd").mkdir()
  let rows = collect {
    for name in FILES {
      let path = staged / name
      path.write(git_out(checkout, ["show", f"{revision}:{name}"])?)
      let digest = hash.sha256(path)?.hex()
      yield f"    \"{name}\": \"{digest}\""
    }
  }
  let joined = rows.join(",\n")
  let lock = "{\n  \"schema_version\": 1,\n  \"repository\": \"https://github.com/laputa-systems/xd\",\n  \"revision\": \"" + revision + "\",\n  \"head\": \"" + head + "\",\n  \"files\": {\n" + joined + "\n  }\n}\n"
  let staged_lock = scratch / "xd-modules.lock"
  staged_lock.write(lock)
  # Swap the destination and lock in by rename so a failed refresh keeps the previous copy.
  let destination = tree / "conformance/x3/xd-modules"
  let previous = scratch / "xd-modules.previous"
  let had_previous = destination.exists() ?? false
  if had_previous {
    let _ = destination.rename(to: previous)?
  }
  let published = match staged.rename(to: destination) {
    Ok(_) => true
    Err(_) => {
      if had_previous {
        let _ = previous.rename(to: destination)
      }
      false
    }
  }
  fail "cannot publish the refreshed xd module; the previous copy is kept" unless published
  match staged_lock.rename(to: tree / "conformance/x3/xd-modules.lock", overwrite: true) {
    Ok(_) => ()
    Err(cause) => {
      let _ = run rm -rf -- $destination
      if had_previous {
        let _ = previous.rename(to: destination)
      }
      fail f"cannot publish the refreshed xd module lock ({cause.message}); the previous copy is kept"
    }
  }
  Ok(rows)
}

cli main(tree: Path, checkout: Path, revision: Str, head: Str) {
  fail "revision must be a 40-hex commit id" unless rx"^[0-9a-f]{40}$".matches(revision)
  fail "head must be a 40-hex commit id" unless rx"^[0-9a-f]{40}$".matches(head)
  let _ = git_out(checkout, ["cat-file", "-e", f"{revision}^{{commit}}"])?
  let listed = (git_out(checkout, ["ls-tree", "-r", "--name-only", revision, "--", "xd.xsh", "xd"])?).decode_lossy().trim()
  let present = [name for name in listed.split("\n") if !name.is_empty()]
  let unexpected = [name for name in present if !(name in FILES)]
  let missing = [name for name in FILES if !(name in present)]
  fail f"xd {revision} has unlisted files: {unexpected.join(", ")}" unless unexpected.is_empty()
  fail f"xd {revision} is missing files: {missing.join(", ")}" unless missing.is_empty()
  let rows = refresh(tree, checkout, revision, head)?
  for row in rows { print f"  {row.trim()}" }
  print f"refreshed {FILES.len()} files from xd {revision} (head {head}); update conformance/inputs.sha256 from the rows above"
}
