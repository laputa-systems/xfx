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

## Reports whether rules explicitly allow a path; all other settings deny.
export pure permitted(candidate: Str, rules: Any) -> Bool {
  return rules == "allow" when rules is Str
  if rules is Map[Any] {
    let table = rules
    if candidate in table {
      let decision = table[candidate]
      return decision == "allow" when decision is Str
    }
  }
  false
}
