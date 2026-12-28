# Bounded interactive TUI qualification (usr FX-07 / PI-07 offline half)

This note records the offline-bounded interactive qualification of `xfx --profile interactive tui` for the usr retirement ledger rows `FX-07` and `PI-07`. It is producer-side evidence only: no production change, no live provider, and no ledger edit in `usr` (those rows stay with the `usr` captain). Both rows remain `pending` until the owner-gated live interactive session runs.

## Test

`tests/tui-qualification.xsh::tui_interactive_profile_session_and_resume_qualification` (file sha256 `ec0383b184646b27c961725ea929d9812075892ade95ee9379117344239aa262`).

Run from the checkout with the pinned `12ec751eb` debug pair (`.work/tmp/xsh/target/debug/{xsh,xsht}`) and the pinned XMCP modules cache `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`:

```
MOD="$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a"
X1_ROOT="$PWD" XSH_MODULE_PATH="$PWD/src:$MOD" XSH_PREPARED_CACHE=off TMPDIR="$PWD/.work/tmp" \
  .work/tmp/xsh/target/debug/xsht test --jobs 2 tests/tui-qualification.xsh
```

Result: `1 passed; 0 failed; 0 skipped` (1.7 s; the test drives a real PTY child, a scripted loopback provider and a second PTY launch). `tests/tui-session.xsh` (2 tests) stays green.

The test builds the profile the way usr does: it runs `xfx settings generate --tier worker --policy <temp policy> --endpoint http://127.0.0.1:<port>/v1 --json --interactive` (policy tier `omlx` / `local-model` / `effort: high`), writes the generated object unmodified (including `schema` and `interactive`) to `<FX_HOME>/profiles/interactive/settings.json`, and launches `xsh src/main.xsh -- --profile interactive tui` on a PTY with `FX_HOME` pointing at the temp home. The generated permission map has `read: allow`, `edit/bash/shell/terminal: ask`, `subagent: deny`, `toolbox: allow`, `*: deny` and `tools: ["read_file","write_file","edit_file","shell","toolbox"]`; the provider is `omlx` on the scripted loopback port. The temp `HOME` carries `$HOME/.agents/instructions/AGENTS.md`, `$HOME/.agents/skills/daily` (auto), `$HOME/.agents/skills/manual` (explicit-only, body never sent) and an ancestor workspace skill root `<project>/.agents/skills/ancestor-skill` with workspace instructions `<project>/AGENTS.md`, while the TUI cwd is the nested `<project>/sub`.

## What the test proves

- **Generated interactive profile loads.** `--profile interactive` resolves `<FX_HOME>/profiles/interactive/settings.json`; `effort: high` from settings is sent as `reasoning_effort: "high"` without an `--effort` flag; the model's tool list is exactly `read_file, write_file, edit_file, shell, toolbox`.
- **Context is composed into the first provider request, not persisted.** The first request's system message carries the XFX preamble, `Trusted instructions from <HOME>/.agents/instructions/AGENTS.md` with the trusted marker, `Workspace instructions from <project>/AGENTS.md` marked untrusted guidance, the auto-selection skill rows `- daily: daily helper` and `- ancestor-skill: ancestor helper`, and the explicit-only row `- manual: manual helper` without its body. None of the three skill bodies is in the request. The TUI composes the blocks from `$HOME` and workspace ancestors at launch (`src/tui/app.xsh`, `composition.context`) and attaches that text as the system message of each turn's request; the session log (`<FX_HOME>/profiles/interactive/sessions/v2/<id>/log.jsonl`) contains no system message, no trusted/workspace instruction text and no skill listing.
- **Shell permission ask answered on the TUI.** The scripted provider returns one `shell` call (`{"action":"run","command":"printf shell-ok > shell.txt"}`). The TUI footer shows `allow shell? [y/n]`; `y` on the PTY resolves `allow_once`, the command runs (`shell.txt` = `shell-ok`), the tool result reaches the next provider request, and the final reply settles as `end_turn` with accumulated usage `in 19 out 6` (7/3 tool request + 12/3 final request).
- **Persistence.** The journal records `session_created` (`provider: "omlx"`, `model: "local-model"`, `workspace: <project>/sub`, `role: "root"`), then `turn_pending`, `effect_pending`, `turn_pending`, `turn_committed` for the first turn.
- **TUI turn resume within a launch.** A second prompt in the same TUI process reopens the committed journal and sends the first turn's committed history (request messages: system, user `hello`, assistant tool call `call-shell`, tool result, assistant `interactive reply`, user `second`); it commits a second `turn_committed` and shows `end_turn | in 24 out 8`.
- **Restore from a second PTY launch.** With the TUI exited (Ctrl-C; terminal attrs restored to `raw=false echo=true`, exit 0), a second PTY launch runs `xfx --profile interactive ask --resume <session id> --json -- 'resume prompt'` against the same profile and provider. The upstream request carries the two committed turns plus the new prompt (roles `user, assistant, tool, assistant, user, assistant, user`; no system message, because headless `ask` sends none), the receipt reports the same `session_id` with usage 6/1, and the log gains a third `turn_committed`. Total journal kinds: `session_created, turn_pending, effect_pending, turn_pending, turn_committed, turn_pending, turn_committed, turn_pending, turn_committed`.

## What the TUI does not have (recorded, not added)

- **Compaction.** There is no compaction command or behaviour in the TUI: no `/compact` (the composer's only slash handling is `explicit_prompt`, which resolves `/name` against discovered skills and otherwise sends the text as the prompt), no request-side history trimming, and no compaction record emitted. `MAX_TRANSCRIPT = 2000` bounds the on-screen transcript only. The observation contract has `compaction` lineage/entry kinds for producers that emit them; the TUI emits none.
- **Session navigation / cross-launch TUI resume.** `xfx --profile interactive tui` has no `--resume` or session selector: `tui --resume <id>` exits 2 with `unknown tui option` (tui options are the common `--provider/--model/--effort/--timeout` and `--log-file`). Each TUI launch mints a fresh random 32-hex session id (`src/tui/app.xsh`) and starts its own log; there is no picker. The TUI only resumes its own session across turns within one launch; restoring a persisted session from a new process is available through headless `xfx --profile interactive ask --resume <id>` (proven above) and ACP `session/resume` (`tests/acp-resume.xsh`), not through the TUI.
- **Context root.** The TUI composes instructions and skills from `$HOME` and workspace ancestors (as recorded in `docs/profile-files.md`), not from the profile home; the generated interactive profile home carries settings (and optional sibling `mcp.json`/`hooks.json`) only. This matches usr's note that no profile-home copy of the instructions is needed for the TUI.

## Remaining row items

- `FX-07` and `PI-07` stay `pending` in the usr ledger until the owner-gated **live interactive provider session** runs (a bounded live turn against an owner-approved provider credential/model inside `xfx --profile interactive tui`). That live qualification is deferred by the owner and is the only live item left for the interactive path.
- `PI-07` also names compaction and session navigation; the TUI has neither today (above), so those two words of the row are not covered by the TUI and remain a producer gap for the usr captain to weigh, alongside `resume`, which exists for the TUI's own session and from a new process via `ask --resume`.
