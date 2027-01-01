use fs
use tui.editor
use tui.input

proc script(home: Path, name: Str, body: Str) -> Result[Path, Error] {
  let path = home / name
  path.write("#!/bin/sh\n" + body + "\n", mode: 0o755)
  Ok(path)
}

test editor_selects_visual_then_editor_and_ignores_blank {
  assert editor.select_editor("nvim -f", "vi") == "nvim -f"
  assert editor.select_editor("  ", "vi") == "vi"
  assert editor.select_editor("", "") == null
  assert editor.select_editor("\t", " ") == null
}

test editor_normalizes_one_trailing_newline {
  assert editor.normalize("seed", "hello\n") == "hello"
  assert editor.normalize("seed\n", "hello\n") == "hello\n"
  assert editor.normalize("seed", "hello\n\n") == "hello\n"
  assert editor.normalize("seed", "hello") == "hello"
}

test editor_temp_root_accepts_only_absolute_directories {
  assert editor.temp_root("/var/tmp") == "/var/tmp"
  assert editor.temp_root("relative") == "/tmp"
  assert editor.temp_root("") == "/tmp"
}

test editor_missing_and_invalid_commands_fail_before_spawning {
  assert editor.edit_with("seed", "", "", "/tmp") == editor.Failed(.MissingEditor)
  assert editor.edit_with("seed", "vi && touch x", "", "/tmp") == editor.Failed(.InvalidCommand)
  assert editor.edit_with("seed", "vi > out", "", "/tmp") == editor.Failed(.InvalidCommand)
  assert editor.edit_with("seed", "vi | cat", "", "/tmp") == editor.Failed(.InvalidCommand)
  assert editor.edit_with("seed", "'unterminated", "", "/tmp") == editor.Failed(.InvalidCommand)
}

test editor_round_trip_writes_private_draft_and_removes_it {
  let home = fs.tempdir()?
  let root = home.host_path()?
  let draft_root = root / "drafts"
  draft_root.mkdir()
  let check = script(root, "edit.xsh", r"""
mode=$(stat -c %a "$1" 2>/dev/null) || mode=$(stat -f %OLp "$1")
case "$mode" in
  600) ;;
  *) exit 1 ;;
esac
printf '%s edited\n' "$(cat "$1")" > "$1"
""")?
  assert editor.edit_with("hello", "", f"{check}", f"{draft_root}") == editor.Edited("hello edited")
  assert fs.children(draft_root)?.collect().is_empty()
  let keep = script(root, "keep.xsh", r"""
printf 'kept\n' > "$1"
exit 1
""")?
  assert editor.edit_with("hello", f"{keep}", "", f"{draft_root}") == .Canceled
  assert fs.children(draft_root)?.collect().is_empty()
}

test editor_rejects_invalid_opaque_and_oversized_output {
  let home = fs.tempdir()?
  let root = home.host_path()?
  let draft_root = root / "drafts"
  draft_root.mkdir()
  let opaque = script(root, "opaque.xsh", r"""
printf '\377' > "$1"
""")?
  assert editor.edit_with("seed", f"{opaque}", "", f"{draft_root}") == editor.Failed(.OutputInvalid)
  let nul = script(root, "nul.xsh", r"""
printf 'a\000b' > "$1"
""")?
  assert editor.edit_with("seed", f"{nul}", "", f"{draft_root}") == editor.Failed(.OutputInvalid)
  let link = script(root, "link.xsh", r"""
rm -f "$1"
ln -s /etc/hosts "$1"
""")?
  assert editor.edit_with("seed", f"{link}", "", f"{draft_root}") == editor.Failed(.OutputInvalid)
  let directory = script(root, "dir.xsh", r"""
rm -f "$1"
mkdir "$1"
""")?
  assert editor.edit_with("seed", f"{directory}", "", f"{draft_root}") == editor.Failed(.OutputInvalid)
  let large = script(root, "large.xsh", r"""
head -c 1048577 /dev/zero | tr '\0' a > "$1"
""")?
  assert editor.edit_with("seed", f"{large}", "", f"{draft_root}") == editor.Failed(.OutputTooLarge)
  let failing = script(root, "fail.xsh", r"""
exit 3
""")?
  assert editor.edit_with("seed", f"{failing}", "", f"{draft_root}") == .Canceled
  assert editor.edit_with("seed", f"{root}/missing-editor", "", f"{draft_root}") == editor.Failed(.EditorFailed)
  assert fs.children(draft_root)?.collect().is_empty()
}

test editor_notice_text_names_the_fix {
  assert editor.message(.MissingEditor) == "set VISUAL or EDITOR to use Ctrl+G"
  assert editor.message(.InvalidCommand) == "VISUAL or EDITOR must name an executable and arguments without shell operators"
  assert editor.message(.EditorFailed) == "external editor failed"
  assert editor.message(.OutputInvalid) == "external editor returned invalid text"
  assert editor.message(.OutputTooLarge) == "external editor output exceeded the composer limit"
}

test editor_replace_resets_history_browsing_and_moves_cursor_to_end {
  let line = input.insert(input.empty(), "draft")
  let browsed = input.history_up(input.Composer(text: "draft", cursor: 5, history: ["old"], position: -1, draft: ""))
  assert browsed.text == "old" and browsed.position == 0 and browsed.draft == "draft"
  let replaced = input.replace(browsed, "new draft\nsecond line")
  assert replaced.text == "new draft\nsecond line" and replaced.cursor == 21
  assert replaced.position == -1 and replaced.draft == ""
  assert replaced.history == ["old"]
  assert input.apply(line, .Editor).text == "draft"
}
