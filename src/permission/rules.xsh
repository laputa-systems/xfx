##! Explicit permission policy for relative paths and named tools.

use permission.mode as pmode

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

## A permission decision for one effect. Ask requires an interactive client.
export enum Decision { Allow, Deny, Ask, Stop, Cancel }

# The configured rule for one key, or null when the map names neither the key nor `*`.
# Unknown values, missing path entries and non-read maps deny.
proc rule_of(permission: Map[Any], key: Str, path: Str?) -> Decision? {
  var value: Any = null
  if key in permission {
    value = permission.get(key) ?? null
  } else if "*" in permission {
    value = permission.get("*") ?? null
  } else {
    return null
  }
  if value is Str {
    let rule = value
    return Allow when rule == "allow"
    return Deny when rule == "deny"
    return Ask when rule == "ask"
    return Deny
  }
  if value is Map[Any] {
    return Deny unless key == "read" and path != null
    let candidate = path
    return Deny unless valid_path(candidate)
    let paths = value.require(Map[Any])?
    return Deny when candidate not in paths
    let cell = paths.get(candidate) ?? null
    if cell is Str {
      let rule = cell
      return Allow when rule == "allow"
      return Deny when rule == "deny"
      return Ask when rule == "ask"
    }
    return Deny
  }
  Deny
}

## Resolve a named permission rule, optionally with a relative path for read.
## Unknown values, missing rules and non-read maps deny.
export proc decide(permission: Map[Any], key: Str, path: Str?) -> Decision {
  if let found = rule_of(permission, key, path) { return found }
  Deny
}

## Decide one key under a permission mode.
## Full access applies no rule. Ask uses the configured rules and denies an unset key.
## Auto, like FX's auto mode, runs read-only and workspace-local edit actions that no
## rule names and asks for every other unset key.
export proc decide_mode(mode: pmode.Mode, permission: Map[Any], key: Str, path: Str?) -> Decision {
  return Allow when mode == .FullAccess
  if let found = rule_of(permission, key, path) { return found }
  return Deny when mode == .Ask
  return Allow when key == "read" or key == "edit"
  Ask
}
