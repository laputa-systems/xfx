##! The workspace identity the statusline's workspace segment draws: the workspace path and
##! the Git branch of the repository holding it, as FX's `statusline_identity.zig` reads
##! them.

use fs

## The workspace label (the path) and the branch, or an empty branch when it is not Git.
export type Identity = {label: Str, branch: Str}

# The text a terminal-safe path keeps: control characters become spaces, as the renderer's
# single-line sanitiser does.
pure safe(text: Str) -> Str {
  var out = ""
  let total = text.count_chars()
  for index in range(total) {
    let ch = text[index..index + 1]
    let code = ch.byte_at(0) ?? 32
    if code < 32 or code == 127 { out += " " } else { out += ch }
  }
  out
}

# The Git directory holding `workspace`: its own `.git` folder or `gitdir:` file, or the
# nearest ancestor's (FX's `repo_root.find`).
proc git_dir(workspace: Str) -> Str {
  var current = fp"{workspace}"
  return "" unless current.is_dir() ?? { |_| false }
  var found = ""
  while found.is_empty() {
    let dot_git = current / ".git"
    if dot_git.exists() ?? { |_| false } {
      if dot_git.is_dir() ?? { |_| false } { return f"{dot_git}" }
      let text = dot_git.read_text() ?? { |_| "" }
      let trimmed = text.trim()
      if trimmed.starts_with("gitdir:") {
        let target = trimmed[7..trimmed.count_chars()].trim()
        if !target.is_empty() {
          if target.starts_with("/") { return target }
          return f"{current / target}"
        }
      }
      return ""
    }
    let parent = current.parent() ?? { |_| return "" }
    if parent == current { break }
    current = parent
  }
  found
}

## The branch label from a Git HEAD's text: a branch name, or `detached:<12 hex>`.
export pure parse_head(text: Str) -> Str {
  let trimmed = text.trim()
  return "" when trimmed.is_empty()
  if trimmed.starts_with("ref:") {
    let ref = trimmed[4..trimmed.count_chars()].trim()
    return "" when ref.is_empty()
    if ref.starts_with("refs/heads/") {
      let branch = ref[11..ref.count_chars()]
      return "" when branch.is_empty()
      return branch
    }
    return ref
  }
  return "" when trimmed.count_chars() < 7
  for index in range(trimmed.count_chars()) {
    let ch = trimmed[index..index + 1].lower()
    let code = ch.byte_at(0) ?? 0
    let hex = (code >= 48 and code <= 57) or (code >= 97 and code <= 102)
    return "" unless hex
  }
  "detached:" + trimmed[0..12]
}

## The workspace identity of one workspace folder: its path as the label and the Git
## branch of the repository holding it, when it is in one.
export proc identity(workspace: Str) -> Identity {
  let label = safe(workspace)
  let directory = git_dir(workspace)
  return Identity(label:, branch: "") when directory.is_empty()
  let head = (fp"{directory}" / "HEAD").read_text() ?? { |_| return Identity(label:, branch: "") }
  Identity(label:, branch: safe(parse_head(head)))
}
