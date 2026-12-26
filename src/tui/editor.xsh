##! External editor handoff for the terminal composer draft.

use composition.environment
use env
use fs
use process
use random

## Largest draft accepted back from an external editor.
export const MAX_BYTES = 1048576

## Why an external editor handoff produced no draft.
export enum Failure: Str {
  MissingEditor = "missing_editor",
  InvalidCommand = "invalid_command",
  EditorFailed = "editor_failed",
  OutputInvalid = "output_invalid",
  OutputTooLarge = "output_too_large",
}

## The result of one external editor handoff.
export enum Outcome {
  Edited(Str),
  Canceled,
  Failed(Failure),
}

## The notice shown for a failed handoff.
export pure message(failure: Failure) -> Str {
  match failure {
    MissingEditor => "set VISUAL or EDITOR to use Ctrl+G"
    InvalidCommand => "VISUAL or EDITOR must name an executable and arguments without shell operators"
    EditorFailed => "external editor failed"
    OutputInvalid => "external editor returned invalid text"
    OutputTooLarge => "external editor output exceeded the composer limit"
  }
}

## Pick VISUAL, then EDITOR; blank values are ignored.
export pure select_editor(visual: Str, editor: Str) -> Str? {
  return visual when !visual.trim().is_empty()
  return editor when !editor.trim().is_empty()
  null
}

## Drop the single newline an editor appends when the draft had none.
export pure normalize(seed: Str, text: Str) -> Str {
  return text when seed.ends_with("\n") or !text.ends_with("\n")
  text[0..text.count_chars() - 1]
}

## The directory holding the draft, using TMPDIR when it is absolute.
export pure temp_root(tmpdir: Str) -> Str {
  return tmpdir when tmpdir.starts_with("/") and !tmpdir.is_empty()
  "/tmp"
}

## Edit `seed` with VISUAL or EDITOR from the environment.
export proc edit(seed: Str) -> Outcome {
  let visual = if let Ok(value) = env.get_or("VISUAL", "") { value } else { "" }
  let editor = if let Ok(value) = env.get_or("EDITOR", "") { value } else { "" }
  let tmpdir = if let Ok(value) = env.get_or("TMPDIR", "") { value } else { "" }
  edit_with(seed, visual, editor, tmpdir)
}

## Edit `seed` with a named editor command in a directory under `tmpdir`.
export proc edit_with(seed: Str, visual: Str, editor: Str, tmpdir: Str) -> Outcome {
  guard let command = select_editor(visual, editor) else { return Failed(.MissingEditor) }
  let words = process.argv_words(command) ?? { |_| return Failed(.InvalidCommand) }
  return Failed(.InvalidCommand) when words.is_empty()
  let base = fp"{temp_root(tmpdir)}"
  let root = fs.open_root(base) ?? { |_| return Failed(.EditorFailed) }
  defer { let _ = root.close() }
  let bytes = random.secure_bytes(16) ?? { |_| return Failed(.EditorFailed) }
  let name = f"xfx-editor-{bytes.hex()}.md"
  let rel = fp"{name}".require(RelPath) ?? { |_| return Failed(.EditorFailed) }
  let _ = root.write_atomic(rel, seed, mode: 0o600, replace: "regular_or_absent") ?? { |_| return Failed(.EditorFailed) }
  defer {
    let _ = root.remove(rel)
    let _ = root.remove(rel, dir: true)
  }
  let draft = base / name
  let kept_env = environment.scrubbed_env() ?? { |_| return Failed(.EditorFailed) }
  let plan = process.command_argv(words[0], [@words, f"{draft}"], same_group: true, env: kept_env, env_clear: true) ?? { |_| return Failed(.InvalidCommand) }
  let child = spawn plan ?? { |_| return Failed(.EditorFailed) }
  let status = wait child ?? { |_| return Failed(.EditorFailed) }
  return Canceled when !status.ok and status.exited()
  return Failed(.EditorFailed) when !status.ok
  return Failed(.OutputInvalid) when draft.is_symlink() ?? { |_| false }
  let info = root.metadata(rel) ?? { |_| return Failed(.EditorFailed) }
  return Failed(.OutputInvalid) when info.kind != "file"
  return Failed(.OutputTooLarge) when info.size > MAX_BYTES
  let snapshot = root.read_regular(rel, max_bytes: MAX_BYTES) ?? { |_| return Failed(.EditorFailed) }
  return Failed(.OutputInvalid) when snapshot.kind != "file" or snapshot.nlink != 1
  let text = snapshot.data.utf8() ?? { |_| return Failed(.OutputInvalid) }
  return Failed(.OutputInvalid) when "\0" in text
  Edited(normalize(seed, text))
}
