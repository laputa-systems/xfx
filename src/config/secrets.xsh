##! Dedicated provider credential files read on the trusted side.

use fs

const MAX_KEY_FILE = 4096
const GROUP_OR_OTHER = 0o077

## One validated dedicated credential: the file path and its trimmed token.
export type Secret = {path: Str, value: Str}

type Snapshot = {data: Bytes, mode: Int}

proc open_secret(path_text: Str) -> Result[Snapshot, Error] {
  fail "credential key path must be absolute" unless path_text.starts_with("/")
  fail "credential key path must not contain .." when ".." in path_text
  let path = fp"{path_text}"
  let parent = path.parent()
  let root = fs.open_root(parent)?
  guard let rel = fp"{path.name()}".require(RelPath) else { fail "invalid credential key path" }
  guard let snapshot = root.read_regular(rel, max_bytes: MAX_KEY_FILE) else { fail "credential key file is unreadable" }
  fail "credential key file is accessible by group or others" when snapshot.mode.bit_and(GROUP_OR_OTHER) != 0
  Ok({data: snapshot.data, mode: snapshot.mode})
}

## Read and validate one dedicated key file. Fails closed on any access or shape problem.
export proc read_key(path_text: Str) -> Result[Secret, Error] {
  let snapshot = open_secret(path_text)?
  guard let text = snapshot.data.utf8() else { fail "credential key file is not UTF-8" }
  let value = text.trim()
  fail "credential key file is empty" if value.is_empty()
  fail "credential key file has an unexpected shape" unless rx"^[A-Za-z0-9._~+/=-]{8,4096}$".matches(value)
  Ok(Secret(path: path_text, value: value))
}

## Check one dedicated key file, returning its public failure text when invalid.
export proc check(path_text: Str) -> Result[Unit, Str] {
  match read_key(path_text) {
    Ok(_) => Ok(())
    Err(problem) => Err(problem.message)
  }
}

## Whether one dedicated key file is readable, private and shaped like a token.
export proc usable(path_text: Str) -> Bool {
  match read_key(path_text) {
    Ok(_) => true
    Err(_) => false
  }
}
