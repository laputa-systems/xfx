# FX reference capture (XFX-2)

Frozen terminal recordings of the reference FX TUI, used by XFX-2 to compare
XFX against the FX the operator runs. The inventory of what the captures show
is [xfx2-fx-inventory.md](xfx2-fx-inventory.md).

## What is frozen

- `tests/fx-parity/manifest.json` — reference metadata: FX binary path and
  SHA-256, version, build revision, source checkout revision, host and tmux
  versions, terminal environment (`TERM`, `COLORTERM`, `COLORFGBG`), theme,
  gateway model/protocol, per-case launch parameters (`cols`, `rows`, `args`,
  `settings`, `env`), tape paths/sizes/SHA-256, frame counts, checkpoint names
  and frame numbers, checkpoint and final screen SHA-256, exit status and
  restored tmux modes, workspace effect hashes, session record counts, and the
  repeatability result (attempts, screens identical, stdout bytes identical).
- `tests/fx-parity/cases/<id>/tape.fxtape` — the FX record tape (`FXTP\x01`):
  stdout frames, stdin frames, resize frames, recorded from the real FX binary
  in a tmux pane with `FX_RECORD`, `FX_RECORD_INPUT=1`,
  `FX_DEBUG_RECORD_SILENT_BANNER=1`.
- `tests/fx-parity/cases/<id>/expected.json` — every checkpoint's normalized
  `fx replay --cells` JSON (text, style runs, links, cursor, terminal modes),
  the final whole-tape cells, `terminal` (exit status and tmux modes after
  exit), `effects` (workspace files/hashes), `sessions` (FX session journal
  record counts), and the exact path/session-id substitutions used for
  normalization.
- `dev/parity/` — the capture driver and tools:
  - `cases.ts` — every scenario and its steps (keys, resizes, checkpoints).
  - `capture.ts` — `--record` / `--check` / `--list`.
  - `driver.ts` — tmux pane and tape driver (same design as FX's
    `tests/e2e/real-path-corpus/lib/tui.ts`: each input chunk is a
    `send-keys -H` write acknowledged when the tape's stdin frames hold it;
    resizes acknowledged when the tape records the size).
  - `gateway.ts` — loopback AI Gateway fake (models catalog, scripted SSE
    `text-delta`/`tool-call`/`finish`, title-generation finish-only, permission
    classifier `clear`; hold gates for mid-stream checkpoints).
  - `expect.ts` — `fx replay --cells` replay and normalization.
  - `fixtures.ts` — copies FX v1 session fixtures into a disposable FX home.
  - `fxtape.py` — encode/decode/slice/inspect `FXTP\x01` tapes (also used to
    replay another program's output through FX's terminal engine).

No private sessions or credentials are used: every run gets a fresh
disposable `HOME`, `FX_HOME`, `TMPDIR` and workspace under
`.work/tmp/fx-parity`, an ephemeral loopback gateway, and a fake API key
(`fake-real-path-corpus-key`). Captured screens contain no operator paths
(they are substituted, see below).

## Checkpoints

A checkpoint is a whole-frame count of the tape taken after FX settled
(`settle(350 ms)`). It is replayed as the tape cut after exactly that many
frames:

```sh
fx replay <tape> --cells                       # final screen (all frames)
python3 dev/parity/fxtape.py slice <tape> N -o cut.fxtape
fx replay cut.fxtape --cells                   # screen at a checkpoint
```

`fx replay --cells` prints one JSON line: `cols`, `rows`,
`cursor{row,col,visible}`, `modes{alternate_screen,autowrap,bracketed_paste,
mouse_tracking,focus_tracking,application_cursor_keys,keyboard_protocol,
synchronized_updates}`, `lines[{text, runs[{col,width,text,fg?,bg?,bold?,
faint?,italic?,underline?,inverse?,strikethrough?,link?}]}]`. `fg`/`bg` are
256-color indices (numbers) or truecolor `"#rrggbb"` strings.

## Normalization

`dev/parity/expect.ts` normalizes only real nondeterminism (documented in
`manifest.json` `normalization` and applied identically by `--check`):

1. **Disposable paths** — longest first: run `workspace`, `FX_HOME`, `HOME`,
   `TMPDIR`, root → `<WORKSPACE>`, `<FX_HOME>`, `<HOME>`, `<TMP>`, `<RUN>`;
   the run root's parent directory + `/` → `<RUNS>/` and its leaf name →
   `<RUN_LEAF>` so the `/status` Workspace row that wraps across rows stays
   stable.
2. **Session ids** — each id under `~/.fx/sessions/v2/` created by the run →
   `<SESSION_ID>`.
3. **Elapsed durations** — digits of the duration token are zeroed
   (`0s`, `1s` → `0s`) in turn summary rows (`  0s (↑… ↓…)`,
   `  Ran 1 command · 0s (…)`, `  1 file changed … · 0s (…)`), streaming
   activity rows (`• Generating (0s) (…)`) and retry rows
   (`retrying in Ns (try N)`); width is preserved.
4. **Session age** in `/resume` rows — `now`/`5m`/`2h`/`1d` → `now`.
5. **Approval shell path** — the path inside `# runs in your shell (...)`
   (FX picks `/bin/zsh` when present, else `/bin/bash`) → `<SHELL>`.
6. **Styled runs** — when a substitution changes a run's text length (for
   example `<WORKSPACE>` replacing a path), the run's `width` is recomputed
   and later runs on that row shift by the same delta so columns stay valid.

Everything else in the cells is compared exactly, including every styled run,
link, bold/faint/italic/underline, cursor position, and terminal mode.

## Rerun the capture

On macOS arm64 with the reference binary at `~/.local/bin/fx` and the FX
source checkout at `~/repos/laputa-systems/fx`:

```sh
cd ~/repos/xfx                 # or this worktree
~/.local/bin/bun dev/parity/capture.ts --list
~/.local/bin/bun dev/parity/capture.ts --record --attempts 2   # all cases; ~3 min
~/.local/bin/bun dev/parity/capture.ts --record --attempts 2 --only G01-boot-idle-80x24,S01-markdown-rendering
~/.local/bin/bun dev/parity/capture.ts --check                 # replay frozen tapes, compare expected
```

`--record` runs each case in `.work/tmp/fx-parity/runs/<id>/` (disposable),
twice when `--attempts 2` is given, compares the normalized checkpoint cells
and final screen (plus workspace effects, exit status and restored modes)
between attempts, writes `tests/fx-parity/cases/<id>/` and
`tests/fx-parity/manifest.json`. Intermediate repaint frames are timing
dependent, so a case can repeat identical checkpoint cells while its frame
count and concatenated stdout bytes differ; `manifest.json` `repeat` reports
`screens_identical`, `stdout_bytes_identical` and `frame_counts` separately.
(Failed or non-repeatable cases keep their run directories for diagnosis.) `--check` re-reads the frozen tapes, verifies
each tape SHA-256, replays every checkpoint and the final screen through
`fx replay --cells` with the recorded substitutions, and exits non-zero on any
difference. `--fx <path>` selects another FX binary; `--out <dir>` writes to
another directory; `--scratch <dir>` moves the disposable runs.

Environment overrides: `FX_BIN` (binary to capture), `FX_SOURCE` (FX source
checkout used for `git rev-parse HEAD` and the v1 session fixtures;
default `~/repos/laputa-systems/fx`), `TMPDIR` (scratch is always under the
repo's `.work/tmp`, not the system temp).

Each tmux server has its own `-L` name and its socket under the short
`~/.s/xfx-fx-parity/tmux-<uid>/` directory (below the macOS 104-byte limit);
the driver unlinks the socket after `kill-server`. Ctrl-C or SIGTERM stops the
active case cooperatively: its tmux server and fake gateway are killed, frozen
files are written through a temp sibling and rename so they are never partial,
and the process re-raises the signal (the shell sees 130/143); re-running with
`--record` resumes from the existing manifest and `--only` merges.

**Linux.** This host is macOS arm64, so the frozen tapes came from the macOS
FX 0.0.21 binary (SHA-256 in the manifest). On Linux, FX needs a Linux FX
build of the same version; run the same capture driver against it
(`FX_BIN=/path/to/fx-linux ~/.local/bin/bun dev/parity/capture.ts --record ...`)
in a Linux checkout/CI job. The driver only uses `tmux`, `bun`, `python3` and
the FX binary; the case set, gateway, tapes, checkpoints and normalization are
host-independent. FX's own Linux path for its full regression corpus is
`bun tests/e2e/real-path-corpus/run.ts` in the FX repository (its README marks
the runner Linux-only because it reads `/proc`); our driver intentionally does
not depend on `/proc` so it works on both hosts. Expect the same shells,
paths and IDs normalized (`<SHELL>`, `<RUN>`, `<SESSION_ID>`, …).

## Comparing XFX against a frozen tape

Feed XFX's output to the same terminal engine by writing an `FXTP\x01` tape
whose stdout records are the bytes XFX wrote and whose resize records are the
test's resizes, then replay it with the same FX binary:

```sh
python3 dev/parity/fxtape.py encode xfx.fxtape --cols 100 --rows 30 --frames frames.jsonl
fx replay xfx.fxtape --cells
```

`frames.jsonl` is one object per frame: `{"delta_ms":0,"kind":1,"payload_utf8":"..."}`
(kinds: 1 stdout, 2 stdin, 3 resize with `payload_hex` `"0c000400"` =
12 cols LE, 4 rows LE, 4 sigint, 5 marker). See the "Shared terminal engine"
section of [xfx2-fx-inventory.md](xfx2-fx-inventory.md) for the format table,
flags and the proof experiment. Compare the resulting cells with each
checkpoint's `cells` in `expected.json` after the same normalization (every
case's `substitutions` array records the exact `from`/`to` strings for that
capture).

## Coverage map

| Exercise row | Cases |
| --- | --- |
| G startup/idle/help/pickers/overlays | `G01`, `G02`, `G03`, `G04`, `G05`, `G06`, `G07`, `G08`, `G09`, `F07` |
| C compose/paste/edit/history/editor | `C01`, `C02`, `C03`, `C04` |
| S stream Markdown/code/diffs/tool calls | `S01`, `S02`, `S03`, `S04`, `S05`, `S06`, `S07`, `S08` |
| T steer/cancel/retry/sessions/resume/resize/quit | `T01`–`T11`, `F01`–`F06` |
| M permission modes and statusline | `M01`–`M07` (plus `G01`, `M05`, `M06`) |
