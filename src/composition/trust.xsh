##! Folder trust for project configuration, stored in the trust file FX reads.

use fs
use json

const MAX_FILE = 1048576
const GROUP_OR_OTHER_WRITE = 0o022

## One parsed trust file: the raw object for preservation and its folder list.
export type TrustFile = {fields: Map[Any], folders: List[Str]}

## Resolve a workspace the way the trust file records it.
export proc workspace_path(workspace: Str) -> Result[Str, Error] {
  fail "missing workspace" when workspace.is_empty()
  Ok(f"{fp"{workspace}".resolve()?}")
}

proc home_root(home: Path) -> Result[FsRoot?, Error] {
  return Ok(null) unless home.exists() ?? { |_| false }
  Ok(fs.open_root(home)?)
}

## Read the trust file; null when absent. A file others can write or that is not a trust file is an error.
export proc read(home: Path) -> Result[TrustFile?, Error] {
  let maybe_root = home_root(home)?
  guard let found_root = maybe_root else { return Ok(null) }
  let present = found_root.exists(p"hooks-trust.json", follow_symlinks: false) ?? { return Err(error.failure(f"unreadable trust file: {.message}")) }
  return Ok(null) unless present
  let snapshot = found_root.read_regular(p"hooks-trust.json", max_bytes: MAX_FILE) ?? { |_| return Err(error.failure("unreadable trust file")) }
  fail "trust file is writable by group or others" when snapshot.mode.bit_and(GROUP_OR_OTHER_WRITE) != 0
  let text = snapshot.data.utf8() ?? { |_| return Err(error.failure("trust file is not UTF-8")) }
  let decoded = json.decode(text) ?? { |_| return Err(error.failure("trust file is not JSON")) }
  let fields = decoded.require(Map[Any]) ?? { |_| return Err(error.failure("trust file is not an object")) }
  let version = (fields.get("version") ?? null).require(Int) ?? { |_| return Err(error.failure("trust file has no version")) }
  fail "unsupported trust file version" unless version == 1
  var folders = []
  if "folders" in fields {
    let items = (fields.get("folders") ?? null).require(List[Any]) ?? { |_| return Err(error.failure("trust file folders is not a list")) }
    fail "trust file has too many folders" when items.len() > 4096
    for item in items {
      let folder = item.require(Str) ?? { |_| return Err(error.failure("trust file folder is not text")) }
      fail "trust file has an empty folder" when folder.is_empty()
      folders += [folder]
    }
  }
  Ok(TrustFile(fields:, folders:))
}

## Whether a parsed trust file names the target workspace.
export pure names(trust_file: TrustFile?, target: Str) -> Bool {
  guard let found = trust_file else { return false }
  target in found.folders
}

## Whether the workspace is trusted for project configuration.
export proc trusted(home: Path, workspace: Str) -> Bool {
  let target = workspace_path(workspace) ?? { |_| return false }
  let found = read(home) ?? { |_| return false }
  names(found, target)
}

proc save(home: Path, file: TrustFile) {
  home.mkdir() ?? { |problem| return Err(problem) }
  let found_root = fs.open_root(home)?
  let text = json.encode(file.fields) ?? { |problem| return Err(problem) }
  found_root.write_atomic(p"hooks-trust.json", text, mode: 0o600, replace: "regular_or_absent") ?? { |problem| return Err(problem) }
  Ok(())
}

## Record the workspace as trusted; returns whether the file changed.
export proc trust(home: Path, workspace: Str) -> Result[Bool, Error] {
  let target = workspace_path(workspace)?
  let existing = read(home)?
  let base = if let found = existing { found } else { TrustFile({version: 1}, []) }
  return Ok(false) when target in base.folders
  let folders = [@base.folders, target]
  save(home, TrustFile(base.fields.set("folders", folders), folders))
  Ok(true)
}

## Remove the workspace from the trust file; returns whether the file changed.
export proc forget(home: Path, workspace: Str) -> Result[Bool, Error] {
  let target = workspace_path(workspace)?
  let existing = read(home)?
  guard let base = existing else { return Ok(false) }
  return Ok(false) unless target in base.folders
  let folders = [folder for folder in base.folders if folder != target]
  save(home, TrustFile(base.fields.set("folders", folders), folders))
  Ok(true)
}
