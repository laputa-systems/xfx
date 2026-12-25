##! Read-only Agent Skills discovery with an explicit invocation gate.

use json

const MAX_SKILL = 65536

## Whether a skill may be chosen by the model or only by explicit invocation.
export enum Invocation { Auto, Explicit }

## One parsed skill directory: identity, gate, source path and body.
export type Skill = {id: Str, description: Str, invocation: Invocation, location: Path, digest: Str, body: Str}

## Discovered skills in precedence order plus diagnostics for skipped candidates.
export type Listing = {skills: List[Skill], diagnostics: List[Str]}

proc parse_description(raw: Str) -> Result[Str, Error] {
  var text = raw
  let chars = text.count_chars()
  if chars >= 2 and text.starts_with("\"") and text.ends_with("\"") {
    if let Ok(decoded) = json.decode(text) {
      if let Ok(value) = decoded.require(Str) {
        text = value
      }
    }
  } else if chars >= 2 and text.starts_with("'") and text.ends_with("'") {
    text = text[1..chars - 1].replace("''", with: "'")
  }
  Ok(text)
}

proc parse_skill(path: Path) -> Result[Skill, Error] {
  let text = path.read_text()?
  fail "skill file exceeds 65536 bytes" when bytes.from_text(text).len() > MAX_SKILL
  let lines = text.split("\n")
  fail "expected frontmatter" unless !lines.is_empty() and lines[0] == "---"
  var end = 1
  while end < lines.len() and lines[end] != "---" { end += 1 }
  fail "unterminated frontmatter" when end == lines.len()
  var name = ""
  var description = ""
  var explicit = false
  for line in lines[1..end] {
    if line.is_empty() or line.starts_with(" ") or line.starts_with("\t") or line == "metadata:" { continue }
    let at = line.find(": ")
    fail "invalid frontmatter line" when at == null
    let key = line[0..at]
    let value = line[at + 2..line.count_chars()]
    if key == "name" {
      name = value
    } else if key == "description" {
      description = parse_description(value)?
    } else if key == "disable-model-invocation" {
      fail "invalid disable-model-invocation" unless value == "true"
      explicit = true
    }
  }
  let id = path.parent().basename()
  fail f"name does not match directory: {id}" unless name == id
  fail "missing description" when description.is_empty()
  Ok(Skill(id:, description:, invocation: if explicit { Explicit } else { Auto }, location: path, digest: hash.sha256(bytes.from_text(text)).hex(), body: lines[end + 1..].join("\n")))
}

## Scan immediate child skill directories under one root.
export proc discover_root(root: Path) -> Result[Listing, Error] {
  guard root.exists() and root.is_dir() else { return Ok(Listing(skills: [], diagnostics: [])) }
  let entries = fs.children(root, ordered: true)?
  var skills = []
  var diagnostics = []
  for entry in entries {
    continue when entry.name.starts_with(".")
    let candidate = entry.path
    let file = candidate / "SKILL.md"
    continue unless file.exists() and file.is_file()
    match parse_skill(file) {
      Ok(found) => skills += [found]
      Err(cause) => diagnostics += [f"{entry.name}: {cause.message}"]
    }
  }
  Ok(Listing(skills:, diagnostics:))
}

## Discover skills from ordered roots; the first root wins a duplicated id.
export proc discover(roots: List[Path]) -> Result[Listing, Error] {
  var skills = []
  var seen = []
  var diagnostics = []
  for root in roots {
    let listing = discover_root(root)?
    diagnostics += listing.diagnostics
    for skill in listing.skills {
      if skill.id in seen {
        diagnostics += [f"{skill.id}: shadowed by an earlier root"]
        continue
      }
      seen += [skill.id]
      skills += [skill]
    }
  }
  Ok(Listing(skills:, diagnostics:))
}

## Skill roots in precedence order: workspace ancestors up to home, then home.
export proc roots(workspace: Path, home: Path) -> List[Path] {
  let base = home.resolve()?
  let start = workspace.resolve()?
  var current: Path? = start
  var found = collect {
    loop {
      guard let dir = current else { break }
      yield dir / ".fx/skills"
      yield dir / ".agents/skills"
      break when dir == base or !dir.starts_with(base)
      let parent = dir.parent()
      break when parent == dir
      break unless parent.starts_with(base)
      current = parent
    }
  }
  let home_agents = base / ".agents/skills"
  found += [home_agents] unless home_agents in found
  found
}

## Find one skill by exact id.
export pure find(listing: Listing, id: Str) -> Skill? {
  for skill in listing.skills {
    return skill when skill.id == id
  }
  null
}

## Look up a skill named by a `/name` command or a bare id.
export proc activate(listing: Listing, command: Str) -> Result[Skill, Error] {
  let text = command.trim()
  fail "empty skill name" if text.is_empty()
  let id = if text.starts_with("/") { text[1..text.count_chars()] } else { text }
  guard let found = find(listing, id) else { fail f"unknown skill: {id}" }
  Ok(found)
}

## Compose a user prompt that explicitly invokes one skill.
export proc invocation_prompt(skill: Skill, request: Str) -> Result[Str, Error] {
  let extra = request.trim()
  let head = f"Use the skill `{skill.id}` from {skill.location}. Follow its instructions for this request."
  var text = head + "\n\n" + skill.body.trim()
  if !extra.is_empty() {
    text += "\n\nRequest: " + extra
  }
  Ok(text)
}
