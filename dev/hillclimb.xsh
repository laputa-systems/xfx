##! Resolve the pinned hillclimb distribution archive into a verified cache tree.

const ARTIFACT_SHA = "d32342437c48a31659423af5dc31cdca470c33de1ab9a3860dffe8ac6589be75"
const ARTIFACT_SIZE = 13528
const ARTIFACT_URL = "https://github.com/joshuarli/usr/releases/download/hillclimb-release-faa7bfd9fe6e23779552e608a4607b66e3117f02/hillclimb-faa7bfd9fe6e23779552e608a4607b66e3117f02.tar.xz"

proc expected_files() -> Map[Str] {
  {
    "bootstrap/xsh-run": "7552e0b48e5f9cd2b4bb9b7060e3c07fa20228878e5393c8f96656cbdf02da04",
    "bootstrap/xsh-runtime.lock": "7cc6dc6b5cfc47ed3c5779e3cfb26db7ee014f1146124c22edf42e2258e84bec",
    "tools/hillclimb/README.md": "b05a01ce8b7968702b0a4c177f48ab0830b87876e358b1e4049c137cf5e7ef6c",
    "tools/hillclimb/compare.xsh": "f721f569cede6cb569282bf3e14a7bf4ade3c115b40fa7eb7a2166037b83b1c3",
    "tools/hillclimb/fixture/plan.json": "b1d57af732217fcac58e0eb5078bc4e443e8f34d0019835a9ae7112fd261e550",
    "tools/hillclimb/fixture/review.xsh": "2a18ea73046638930afa72f3d8ea46b05353d5f7d243f1b654e5c1a7e93da0b3",
    "tools/hillclimb/fixture/verify.xsh": "a8eb5307e2affbaa2ea354ccb0138c73609431eef66d509b33aa94e70ecbfde6",
    "tools/hillclimb/integration.xsh": "94efe0b0644ad14597d9c86bd7eb3d59dfde6bf07a79caad36c9caba6ff815f6",
    "tools/hillclimb/plan.xsh": "854f71cf625f8e45d1afba9561d59903211bb2086819af8071a03132b7c3e87f",
    "tools/hillclimb/runner.xsh": "b725c744e44ea02cdfc3e930ae382f2646700185cfc5c3349b36fbf64ff7e68d",
    "tools/hillclimb/score.xsh": "5b846cb124421ed4a78f8411a55727e1f9f257c9d99f7df65e2fc2bfc108f047",
    "tools/hillclimb/test.xsh": "872a93bb770439639b623813538eee4634a73f7b01f9ecdd690767478eaee119",
  }
}

proc directories() -> List[Str] {
  ["bootstrap", "tools", "tools/hillclimb", "tools/hillclimb/fixture"]
}

proc verify_tree(root: Path) {
  let digests = expected_files()
  var seen = 0
  for entry in fs.walk(root, gitignore: false, hidden: true)? {
    let path = f"{entry.path.relative_to(root)}"
    continue when path == "."
    if entry.kind == "dir" {
      fail f"unexpected directory in hillclimb tree: {path}" when path not in directories()
      continue
    }
    fail f"unexpected {entry.kind} in hillclimb tree: {path}" unless entry.kind == "file"
    fail f"unexpected file in hillclimb tree: {path}" when path not in digests
    fail f"hillclimb file digest mismatch: {path}" unless hash.sha256(entry.path)?.hex() == digests[path]
    seen += 1
  }
  fail f"incomplete hillclimb tree: {seen} files, expected {digests.len()}" unless seen == digests.len()
  for name in directories() {
    guard fp"{root}/{name}".is_dir() ?? false else { fail f"missing directory in hillclimb tree: {name}" }
  }
}

proc verify_archive(path: Path) {
  guard !(path.is_symlink() ?? false) and (path.is_file() ?? false) else {
    fail f"hillclimb archive is not a regular file: {path}"
  }
  let data = path.read_bytes()?
  fail f"hillclimb archive size mismatch: {data.len()} != {ARTIFACT_SIZE}" unless data.len() == ARTIFACT_SIZE
  let actual = hash.sha256(data).hex()
  fail f"hillclimb archive SHA-256 mismatch: {actual} != {ARTIFACT_SHA}" unless actual == ARTIFACT_SHA
}

## Verify the pinned hillclimb archive and return its extracted tree path.
export proc resolve() -> Result[Path, Error] {
  var cache = fp"{e"HOME"?}/.cache/xfx-hillclimb"
  if let Ok(xdg_cache) = e"XDG_CACHE_HOME" {
    guard xdg_cache != "" else { fail "XDG_CACHE_HOME must be nonempty" }
    cache = fp"{xdg_cache}/xfx-hillclimb"
  }
  if let Ok(configured_cache) = e"X1_HILLCLIMB_CACHE" {
    guard configured_cache != "" else { fail "X1_HILLCLIMB_CACHE must be nonempty" }
    cache = fp"{configured_cache}"
  }
  cache.mkdir()
  let root = cache.resolve()? / ARTIFACT_SHA
  fail f"cached hillclimb tree is a symlink: {root}" if root.is_symlink() ?? false
  if root.exists() ?? false {
    guard root.is_dir() ?? false else { fail f"cached hillclimb tree is not a directory: {root}" }
    verify_tree(root)
    return Ok(root)
  }
  var asset = fp"{cache}/hillclimb-{ARTIFACT_SHA}.tar.xz"
  var external = false
  if let Ok(value) = e"X1_HILLCLIMB_ARCHIVE" {
    guard value != "" else { fail "X1_HILLCLIMB_ARCHIVE must be nonempty" }
    guard value.starts_with("/") else { fail f"X1_HILLCLIMB_ARCHIVE must be an absolute path: {value}" }
    asset = fp"{value}"
    external = true
  }
  if !(asset.exists() ?? false) {
    fail f"hillclimb archive does not exist: {asset}" when external
    let staged = fs.temp_sibling(asset)?
    defer staged.remove()
    let _ = net.download({url: ARTIFACT_URL, dest: staged, fail_status: true, redirects: 10, connect_timeout: 120s,
                          headers_timeout: 120s, body_idle_timeout: 120s, max_body_bytes: ARTIFACT_SIZE + 1})?
    verify_archive(staged)
    staged.rename(to: asset, overwrite: true)
  }
  verify_archive(asset)
  let staged_tree = fs.temp_sibling(root)?
  defer staged_tree.remove()
  archive.extract(asset, staged_tree, .Tar, collision: .Refuse, links: .Refuse, special: .Refuse)
  verify_tree(staged_tree)
  fs.rename_noreplace(staged_tree, root)
  Ok(root)
}
