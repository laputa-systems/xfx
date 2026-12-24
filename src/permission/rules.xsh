##! Explicit read permission policy for relative paths.

## Reports whether a path is a nonempty relative path without NUL, dot or dot-dot components.
export pure valid_path(candidate: Str) -> Bool {
  return false when candidate.is_empty() or candidate.starts_with("/") or candidate.find("\0") != null
  let parts = candidate.split("/")
  for part in parts {
    return false when part.is_empty() or part == "." or part == ".."
  }
  true
}

## Only the settings decoder sees untrusted policy values.
export type Scope = {workspace: Bool, paths: List[Str]}

## Unknown and noninteractive decisions deny.
export proc decode(raw: Any) -> Scope {
  return Scope(raw == "allow", []) when raw is Str
  let paths = collect {
    if raw is Map[Any] {
      for {key, value} in raw {
        yield key when value is Str and value == "allow" and valid_path(key)
      }
    }
  }
  Scope(false, paths)
}

## Require workspace authority or an explicit allow entry for this path.
export pure permitted(candidate: Str, rules: Scope) -> Bool {
  rules.workspace or candidate in rules.paths
}
