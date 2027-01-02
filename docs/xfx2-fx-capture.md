# FX reference capture (XFX-2)

Frozen terminal recordings of the reference FX TUI, used by XFX-2 to compare
XFX against the FX the operator runs. The inventory of what the captures show
is [xfx2-fx-inventory.md](xfx2-fx-inventory.md).

## What is frozen

`tests/fx-parity/` is the macOS arm64 reference capture (FX 0.0.21 built at
`aa4dc93ca90a`); it holds 61 cases after the pickers, fork, nav/settings, restored-history and panels lanes merged: the original 46 plus `G10-picker-applies-model`, `G11-settings-toggle-persists`, `G12-theme-from-file`, `T12-fork-enter`, `T16-fork-pinning`, `T14-transcript-pageup-pagedown`, `T15-full-transcript`, `G17`–`G20`, `T13-restored-tool-history`, `S10-question-freeform`, `S11-question-batch` and `S12-approval-file-review`, all recorded with the same binary `dd461d7f…`; manifest SHA-256
`dd5eeca3ddefd7b4dc0a9f77785ed01c6d4707eef75649444a2225561aa99dcd` (178 checkpoints; see [xfx2-parity-compare.md](xfx2-parity-compare.md)).
`tests/fx-parity-linux-x86_64/` and `tests/fx-parity-linux-aarch64/` are the
Linux captures of the original 46 cases, recorded with the Linux FX 0.0.21
binaries built from `aa1d57ed` (see "Linux" below) and pending re-recording with
the new cases; each directory is a self-contained reference set with its own
`manifest.json` (`schema` stays `xfx2.fx-parity/v1`, `host` records
`platform`/`arch`/`tmux`, `fx.sha256` names that set's Linux binary),
cases/<id>/tape.fxtape and expected.json.

**Pickers/theme/fork cases (2027-01-02, macOS only for now).** The macOS
capture `tests/fx-parity/` gained four cases recorded from the same FX binary
(`dd461d7f…`) with a partial `capture.ts --record --attempts 2 --only
G10-picker-applies-model,G11-settings-toggle-persists,G12-theme-from-file,T12-fork-enter`
(which merges into the manifest and keeps the 46 frozen cases unchanged), so
the pickers part is 50 cases (with the panels lane's three S cases the manifest holds 53 cases / 133 checkpoints, SHA-256 `b69d49c1fb085a6460e580297ea440f73cf1e3e5d432ee6ccfcfbd135954279c`): `G10-picker-applies-model` (3 checkpoints: the picker
with two catalog models, the selection moved, and the picked screen with
`Switched to openai/gpt-5-mini (effort: default, speed: normal)` and the
`model=process_override` notice under `FX_MODEL`), `G11-settings-toggle-persists`
(5: turn, `statusline: session: on`, closed with the title in the statusline,
`statusline: context: off`, closed without the context and auto-compaction
segments), `G12-theme-from-file` (3: the list with `mine  your file, dark`
and `broken  your file is not valid JSON`, the list capped at five rows with
`↓ 2 more`, `theme: mine` with the file's truecolor hint/divider/accent, and
`$FX_HOME/themes/broken.json is not valid JSON, so fx keeps mine · fix the
file…`), and `T12-fork-enter` (6: two turns, the fork menu, the row moved up
to the second prompt, the forked screen with `» session forked: first prompt
(fork)` and the raw `Resume the original session with:` / `fx --resume
<source id>` block, `/resume` listing only the original, and closed). The
case's fake gateway serves a model catalog (`models` on the case); the capture
driver and the FX gateway list it at `/coding-agent/v1/models`. The Linux
manifests are not re-recorded yet and still hold the original 46 cases; they
are re-recorded on Linux later by the captain.

**Fork detail case (2027-01-03, macOS only for now).** `capture.ts --record
--attempts 2 --only T16-fork-pinning` merged `T16-fork-pinning` (8 checkpoints;
`screens_identical=true`, stdout bytes differ by one frame as in other
repaint-varying cases) into `tests/fx-parity/` from the same binary
(`dd461d7f…`), so the macOS capture now holds 51 cases (SHA-256 `e5fd1449…`,
130 checkpoints): `three-turns` (three prompt/reply turns, statusline
`in11 · ↓15`), `fork-menu-before-second` (the menu moved up two rows to the
second prompt), `forked-before-second` (one restored turn, `» session forked:
first prompt (fork)`, the raw `Resume the original session with:` / `fx --resume
<source id>` block, `second prompt` back in the composer, statusline `?/256k ·
CH? · auto80% · in5 · ↓5 · cost?`), `resume-lists-original` (that screen plus
`Sessions 1` with `first prompt  workspace · now · 3 turns`),
`fork-of-fork-menu` (the fork's `Fork 1` menu), `fork-of-fork` (the same notice
with the first fork as source and one ` (fork)` mark),
`resume-lists-original-and-fork` (`Sessions 2`: `first prompt (fork)  workspace ·
now · 1 turn` then `first prompt  workspace · now · 3 turns`), and `closed`.
Between the two `/resume` checkpoints the case opens and closes `/status` in
the fork without a checkpoint (FX's panel shows the fork's own session id,
`saved` and `Turns 1`, no origin row; its Auth, Step limit and Build rows are
the F07 differences accepted only for F07). The capture's fake gateway scripts
no subagent turn, so FX's `Bring N subagent(s) into the fork?` question and
child copies are read from the FX source, not frozen here. The manifest SHA-256
is now `e5fd1449d874266b30260b9b6bbc01ed5fcf612200b920b54aeee2b69e94af5a` (was
`3a15d1c1…`).
**Model-control cases (2027-01-03, macOS only for now).** The macOS capture
`tests/fx-parity/` gained four cases recorded from the same FX binary
(`dd461d7f…`) with `capture.ts --record --attempts 2 --only
G13-model-picker-effort-persist,G14-effort-command,G15-fast-mode-settings,G16-provider-catalog`
(merged into the manifest and keeping the frozen cases unchanged), so the
macOS capture now holds 65 cases / 199 checkpoints (manifest SHA-256
`b73cd7ab399bcb533a3b62ff8fbbfd0e7b0489fbee9f84e4979bed175436bb21`): `G13-model-picker-effort-persist` (6 checkpoints; tape
`6050be02…`: the picker with two catalog models that declare reasoning levels,
the second model selected, the inline effort column under
`/model openai/gpt-5-mini ` with its six-row block, the column moved to `high`
with the statusline previewing `gpt-5-mini · high`, the picked screen with
`» Switched to openai/gpt-5-mini (effort: high, speed: normal)`, the
`model=process_override` notice and the `effort: high` statusline, and a turn
whose gateway request carries `"reasoning":"high"`),
`G14-effort-command` (5; `27f9f397…`: the `/effort` menu
`Effort 5  openai/gpt-5` with `default  current`, the highlight moved to
`high`, `» Reasoning effort set to high for openai/gpt-5` with the `high`
statusline, `» Reasoning effort set to default for openai/gpt-5`, and the
statusline note `effort: bogus is not available for openai/gpt-5; levels:
default, low, medium, high, xhigh`), `G15-fast-mode-settings` (7;
`8697e313…`: `/settings` on the Fast mode row with `Reasoning effort` and
both speed rows listing their options, Right showing the hint-row note
`fast: on`, Right on Ultrafast mode with `ultrafast: requested on`, the closed
statusline with the truecolor `⚡︎` mark and note, a turn whose gateway request
asks `providerOptions.openai.serviceTier = "ultrafast"` and
`providerOptions.gateway.only = ["openai"]`, `/fast on` with `fast: on`, and a
turn asking `providerOptions.gateway.speed = "fast"`), and
`G16-provider-catalog` (3; `6ef3de14…`: `/model` listing the profile's model
and one only the gateway catalog serves, the row moved, and `Switched to
openai/gpt-5-mini (effort: default, speed: normal)` saved to `models.gateway`).
The cases declare each catalog model's capabilities (`catalog` on the case:
reasoning levels, Fast, Ultrafast), which the fake gateway serves as AI
Gateway catalog entries at `/coding-agent/v1/models`; the gateway route's
finish event echoes the tier a request asked for
(`providerMetadata.gateway.serviceTier`), so FX does not show its
unconfirmed-Ultrafast warning. The case scripts assert on `settings.json` and
the recorded request bodies during both the FX recording and the XFX compare.
The Linux manifests are not re-recorded yet and still hold the original 46
cases; they are re-recorded on Linux later by the captain.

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
   `  Ran 1 command · 0s (…)`, and a recap-led restored summary
   `  1 file changed +4 -1 · ran 1 command · 0s (↑8 ↓20)` where the recap
   stays and only the duration digits change), streaming activity rows
   (`• Generating (0s) (…)`) and retry rows (`retrying in Ns (try N)`); width
   is preserved.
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
`tests/fx-parity/manifest.json`. `--reference DIR` (or `--out DIR`) writes
another reference set, e.g. `tests/fx-parity-linux-x86_64`; it never touches
the macOS set. Intermediate repaint frames are timing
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

**Linux.** FX's Linux binaries are cross-compiled from this macOS arm64 host
with the owned Zig 0.17.1 from a shallow checkout of
`laputa-systems/fx` at `aa1d57ed` (FX 0.0.21, the manifest's `fx_source`
revision) under `.work/tmp/fx-linux-build/src`. The flags are FX's release
target definitions (`scripts/release.xsh`): `-Doptimize=ReleaseSafe` plus the
CI CPU floor, and each artifact is a static musl ELF with no `PT_INTERP` or
`PT_DYNAMIC`:

```sh
git init .work/tmp/fx-linux-build/src
git -C .work/tmp/fx-linux-build/src fetch --depth=1 file://$HOME/repos/laputa-systems/fx aa1d57ed4964b8cfdc58385926292c485e2e7935
git -C .work/tmp/fx-linux-build/src checkout FETCH_HEAD
cd .work/tmp/fx-linux-build/src
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=x86_64_v3+adx+aes+pclmul --prefix ../out/x86_64
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-musl -Dcpu=baseline+aes+sha2 --prefix ../out/aarch64
```

(`dev/parity/linux-capture.sh build` runs this and copies both binaries to
`.work/tmp/fx-linux-build/out/fx-0.0.21-<arch>-linux-musl`.)

| Target | Binary | Bytes | SHA-256 | `fx --version` |
| --- | --- | --- | --- | --- |
| x86_64-linux-musl | `fx-0.0.21-x86_64-linux-musl` | 18,335,480 | `9c05b728d773edac25619c36288a828961543673660f2e43f8b38728e69ea302` | `0.0.21` (`build_revision` `aa1d57ed4964`) |
| aarch64-linux-musl | `fx-0.0.21-aarch64-linux-musl` | 15,433,136 | `72332137fdf1999db84151af3ddbabefb4311344b048030e12a56565185b8bbb` | `0.0.21` (`build_revision` `aa1d57ed4964`) |

The reference sets and where they were recorded:

- `tests/fx-parity-linux-x86_64/` — threadripper (Alpine 3.25, native
  x86_64), tmux 3.8a, bun 1.5.0 (linux-x64-musl), python3 3.14. Python's `fxtape.py`
  is only used for manual replay commands; the driver itself needs `tmux`, `bun` and the FX binary.
- `tests/fx-parity-linux-aarch64/` — `ctrs` arm64 VM, Ubuntu 26.04
  container `xfx-linux-capture-arm64` (aarch64), tmux 3.6, bun 1.5.0
  (linux-aarch64), python3 3.14.

The driver is host-independent: it uses `tmux` (a private `-L` server with
its socket under `~/.s/xfx-fx-parity`), `bun`, `python3` only for replay
commands, and the FX binary; it never reads `/proc`. The case set, gateway,
tapes, checkpoints and normalization are the same as on macOS (FX picks
`/bin/zsh` when present and `/bin/bash` otherwise, normalized to `<SHELL>`;
disposable run paths and session ids are substituted per run). On Linux the
driver also chmods the disposable `~/.fx` to 0700 (FX requires its profile
folder private, `SessionPathUnsafe` otherwise for `-c` cases) and skips
AppleDouble `._*` sidecars in a fixture's `continue/` folder, so fixtures
extracted from a macOS archive behave like a native checkout. On Linux run
the same capture and check against the Linux binary and a separate reference
set, leaving the frozen macOS `tests/fx-parity/` untouched:

```sh
FX_BIN=/path/to/fx-0.0.21-x86_64-linux-musl FX_SOURCE=/path/to/fx-checkout \
  bun dev/parity/capture.ts --record --attempts 2 --reference tests/fx-parity-linux-x86_64
FX_BIN=/path/to/fx-0.0.21-x86_64-linux-musl \
  bun dev/parity/capture.ts --check --reference tests/fx-parity-linux-x86_64
```

`--reference DIR` is an alias of `--out DIR`; `--manifest DIR` is accepted too.
`capture.ts --check` verifies that the FX binary's SHA-256 equals the selected
manifest's `fx.sha256` (exit 2 otherwise), and `compare.ts` checks the same
before comparing. `dev/parity/linux-capture.sh x86_64|aarch64 record|check|self-test|compare`
wraps the threadripper ssh and ctrs container invocations with the recorded
paths (`~/repos/xfx/.work/tmp/linux-capture/{tree,fx/fx,fx-source,xsh/xsh}` on
threadripper; `/opt/{fx/fx,xsh/xsh,fx-source,xfx/tree}` in the container) and
the pinned XSH release runtime (`12ec751eb`, static musl) used for the XFX
compare driver on Linux. FX's own Linux path for its full regression corpus
is `bun tests/e2e/real-path-corpus/run.ts` in the FX repository (its README
marks the runner Linux-only because it reads `/proc`); our driver intentionally
does not depend on `/proc`.

**Linux results.** On both hosts `capture.ts --check` passes twice (46 cases,
105 checkpoints, 0 failed) and `compare.ts --self-test` detects both negative
controls. Those sets predate `T13-restored-tool-history` (macOS only, 47 cases /
106 checkpoints); the Linux sets need re-recording by the captain for the same
47 cases. Compared with the macOS capture field by field (checkpoints, final
screens, terminal state, effects, session record counts/kinds), both Linux
sets are identical for 45 of 46 cases. Only `F07-status-panel`'s `status`
checkpoint differs:

- `/status` Auth is `AI_GATEWAY_API_KEY` on the Linux builds and `credential`
  on the macOS frozen binary (FX commit `fe45ed5d1` "fix(auth): name the
  gateway key when a request is rejected" is between the macOS build
  `aa4dc93ca90a` and the Linux build `aa1d57ed4964`), and the Build row names
  that revision (`aa1d57ed4964` vs `aa4dc93ca90a`).
- On threadripper the longer run path (`/home/josh/repos/xfx/.work/tmp/linux-capture/tree/...`)
  moves the wrapped Workspace row boundary so the capture's `<RUNS>/`
  substitution (the run root's parent path) no longer matches that row; the
  aarch64 container's shorter `/opt/xfx/tree/...` path wraps like macOS and
  normalizes to `<RUNS>/` / `<RUN_LEAF>/workspace`. Recorded normalization gap,
  not changed (the macOS frozen expectations depend on the current rules).

Linux `expected.json` is the reference for Linux XFX runs: `compare.ts
--reference tests/fx-parity-linux-<arch>` uses those cells and that set's
`fx.sha256`.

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
