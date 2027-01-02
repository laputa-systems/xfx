# Differential compare of the XFX TUI against the FX reference (XFX-2)

`dev/parity/compare.ts` drives the real XFX interactive TUI against the frozen
FX 0.0.21 reference capture in `tests/fx-parity/` (see
[xfx2-fx-capture.md](xfx2-fx-capture.md)) and reports every difference. One
unattended command runs the whole set and exits non-zero on any difference,
missing case, timeout, undetected negative control or input-chunking split
mismatch:

```sh
dev/parity/compare.sh                       # = bun dev/parity/compare.ts --check
bun dev/parity/compare.ts --check --only G01-boot-idle-80x24,S04-approval-shell-ask
bun dev/parity/compare.ts --check --reference tests/fx-parity-linux-x86_64 --fx /path/to/fx-linux
bun dev/parity/compare.ts --list
bun dev/parity/compare.ts --self-test       # both negative controls detected
bun dev/parity/compare.ts --negate-cell     # cell mutation detected only
bun dev/parity/compare.ts --negate-permission
bun dev/parity/compare.ts --splits-only     # input-chunking subset only
bun dev/parity/compare.ts --check --xfx /path/to/extracted/xfx \
  --accepted dev/parity/accepted.json       # packaged launcher + accepted differences
```

The reference directory defaults to `tests/fx-parity` (the macOS arm64
capture). `--reference DIR` (also spelled `--manifest DIR` or `--out DIR`)
selects another reference set, e.g. `tests/fx-parity-linux-x86_64` or
`tests/fx-parity-linux-aarch64`; `compare.sh` passes its arguments through to
`compare.ts`. The FX binary (`--fx` or `FX_BIN`, default `~/.local/bin/fx`)
must have the SHA-256 recorded in the selected manifest's `fx.sha256`.

`--xfx PATH` (or the `XFX_BIN` environment variable) replaces the source-tree
launch with a packaged launcher: the driver runs `<xfx> tui ...` and `<xfx>
observe ...` with no `XSH_MODULE_PATH`, so the extracted release archive's own
`bin/xsh`, `src/` and `modules/` (its `xsht-config.ini`) are what runs. The
default stays the pinned debug runtime pair plus `src/main.xsh`.

`--accepted PATH` names a `xfx2.parity-accepted/v1` manifest of accepted
differences (see [xfx2-packaged-qualification.md](xfx2-packaged-qualification.md)
and `dev/parity/accepted.json`). A differing checkpoint/final line that equals
an applicable entry's `case`, `checkpoint`, `want_line` and `got_line` verbatim
becomes `ACCEPTED`; a case whose only differences are accepted is reported
`ACCEPTED` instead of `DIFF`. Any other difference still fails, and an
applicable entry that matches no diff fails as unused. `--accepted` is
targeted by an optional `host` (`platform`/`arch`) on each entry, so one
manifest covers `tests/fx-parity`, `tests/fx-parity-linux-x86_64` and
`tests/fx-parity-linux-aarch64`. Without `--accepted` every difference is a
`DIFF`, as before.

The JSON report defaults to `.work/tmp/xfx-compare/report.json` (`--report
PATH`), the disposable runs/tapes stay under `.work/tmp/xfx-compare/runs/` so
the replay commands in the report work right after a run. Exit codes:
`0` only when every case is PASS (or ACCEPTED with `--accepted`) with every
checkpoint compared, both negative controls are detected, the split check
passes and no applicable accepted entry is unused; `1` on any difference,
missing case, timeout, error, undetected control, split mismatch or unused
accepted entry; `2` on a usage error or when the FX binary's SHA-256 does not
match the manifest's reference (`fx replay --cells` must be the same terminal
engine).

## What the harness does

- `dev/parity/xfx_driver.ts` — the XFX driver. It launches the pinned XSH
  debug runtime pair (`.work/tmp/xsh/target/debug/xsh src/main.xsh -- tui ...`,
  `XSH_PREPARED_CACHE=off`, `XSH_MODULE_PATH=<repo>/src:<modules cache>`) or,
  with `--xfx`, the packaged launcher (`<extracted>/xfx tui ...` with no
  `XSH_MODULE_PATH`) in a
  tmux pane of a private tmux server, in the same disposable
  `HOME`/`FX_HOME`/`TMPDIR`/workspace layout a capture run uses
  (`makeRun`), with a private loopback provider. Input chunks go in with
  `send-keys -H`; resizes with `resize-window`; waits and text expectations
  read the pane with `capture-pane` (the same way the FX capture driver waits);
  the pane's raw output is piped by tmux (`pipe-pane`) into a file the driver
  turns into an `FXTP\x01` tape (stdout frames = the bytes XFX wrote, resize
  frames = the case's resizes) and writes the tape after every flush. Each
  checkpoint records the tape's frame count, exactly like the FX capture.
- `dev/parity/gateway.ts` — gained `startChatGateway()` and
  `Reply.chatResponse()`: an `openai-chat-completions` loopback fake serving
  the *same* scripted `Reply` parts the FX capture's AI Gateway fake serves
  (`text` parts → content deltas, tool parts → `tool_calls` deltas, `hold` →
  comment keepalives, finish + usage + `[DONE]`). FX's shell tool input
  (`{request:{action,command,...}}`) is translated to XFX's schema
  (`{action, command[, timeout_ms]}`); other tool inputs are identical.
  `ask_user_question` passes through unchanged (XFX now offers the tool). A
  request whose body names the `permission_decision` safety-review tool is
  answered with the same `clear` classifier reply the FX capture gateway serves
  and counted in `classifierCount()`. `XFX_MODEL = "local-model"`, `prompt_tokens=3`,
  `completion_tokens=5` mirror the FX gateway's `inputTokens.total=3` /
  `outputTokens.total=5`.
- `dev/parity/cases.ts` is reused unchanged: every case, keystroke script,
  resize, checkpoint and scripted model reply is the frozen FX capture's own
  script. `dev/parity/xfx_driver.ts` writes XFX's `settings.json`
  (`providers.omlx` = `openai-chat-completions` at the fake gateway's
  `/v1`, `auth: none`, `model_metadata`, `models.omlx`, the six built-in
  `tools`, and a `permission` map mirroring the paired FX mode).
  `--wait-ms` also raises the 15 s window a launch gets to paint its first
  screen (for a case run and its seeded session): the source-tree runtime
  compiles XFX on every launch (`XSH_PREPARED_CACHE=off`), and a loaded host
  can push that past 15 s.
- `dev/parity/compare.ts` — runs each case, decodes every reached checkpoint
  and the final whole-tape screen with `fx replay <xfx tape> --cells` (the
  same FX terminal engine the capture used), applies the documented
  normalizations, compares against `tests/fx-parity/cases/<id>/expected.json`
  and `manifest.json`, checks side effects, runs the negative controls and the
  input-chunking subset, writes the report and prints the human summary.
- `dev/parity/compare.sh` — the single unattended command wrapper;
  `dev/parity/qualify.sh` wraps `qualify.ts` for packaged fresh-install
  qualification ([xfx2-packaged-qualification.md](xfx2-packaged-qualification.md)).

## Linux references

The macOS arm64 capture in `tests/fx-parity/` stays the default (51 cases: the
original 46, four pickers/theme/fork cases and `T13-restored-tool-history`). The
original 46 cases are also frozen for both Linux architectures (the five newer
cases are macOS-only until the captain re-records the Linux sets), recorded on
Linux with
FX 0.0.21 cross-compiled from `aa1d57ed` (see
[xfx2-fx-capture.md](xfx2-fx-capture.md) "Linux"):

| Reference set | Host | FX binary SHA-256 |
| --- | --- | --- |
| `tests/fx-parity-linux-x86_64/` | threadripper (Alpine 3.25, x86_64, tmux 3.8a) | `9c05b728…` (`fx-0.0.21-x86_64-linux-musl`) |
| `tests/fx-parity-linux-aarch64/` | ctrs arm64 Ubuntu 26.04 container, tmux 3.6 | `72332137…` (`fx-0.0.21-aarch64-linux-musl`) |

Each set is a full `xfx2.fx-parity/v1` manifest (`host.platform` `linux`,
`host.arch` `x64`/`arm64`, that set's `fx.sha256`) with its own tapes and
expected cells. `--reference DIR` selects one and the FX binary SHA check is
against the selected manifest. The launch pairing, normalizations, negative
controls, split checks and report schema are unchanged; `--self-test` replays
the selected set's frozen tapes through the selected Linux FX binary. On
Linux the XFX driver uses the pinned XSH release runtime (static musl
`12ec751eb`). On threadripper or in the ctrs container,
`dev/parity/linux-capture.sh x86_64|aarch64 check|self-test|compare` runs the
harness with the recorded paths; `compare.sh --reference
tests/fx-parity-linux-x86_64` works there too.

## Approval, freeform and batch question cases (S10–S12)

Three cases were added to `dev/parity/cases.ts` (row `S`) and recorded against
the same macOS FX 0.0.21 (`dd461d7f…`) with the same scripted gateway; the
gateway needed no change (it already passes `ask_user_question` and the file
tools through):

| Case | Checkpoints | What FX 0.0.21 shows (captured) |
| --- | --- | --- |
| `S10-question-freeform` | `question`, `other`, `typed`, `final` (4) | `Other` selected shows the empty draft with an inverse cursor and the `type answer    ↑↓←→ cursor    shift+↑↓ options    enter answer    esc cancel` hint; typed text replaces the row; the final transcript resolution is `  1) Pick one?` / `     custom answer` |
| `S11-question-batch` | `first`, `second`, `second-typed`, `final` (4) | a two-question batch shows one page at a time with `tab questions` and a right-aligned `Question 1 of 2` / `Question 2 of 2`; option `1` answers page 1 and advances; `Other` on page 2 uses the compact `↑↓ cursor · shift+↑↓ options · tab questions · enter answer · esc cancel` hint; both resolutions appear as one block, no blank row between pairs |
| `S12-approval-file-review` | `write-review`, `edit-review`, `final` (3) | in `--ask` mode a `write_file` shows the full-screen `Permission needed · Review change` with `Write · +2  -0`, path `new.txt  ·  Apply this change?` and choices `Apply once` / `Apply + allow workspace file access for this session` / `Don't apply`; after choice 1 applies it, an `edit_file` review shows `Edit · +2  -1` and `      1   alpha` / `      2 - beta` / `      2 + BETA` / `      3 + gamma`; the review runs on FX's alternate screen with mouse tracking (modes `alternate_screen: true`, `autowrap: true`, `mouse_tracking: true`) and leaves them on the decision; the final screen has both files' effects |

The capture records `S12`'s final recap as `2 files changed +4 -1 · 0s (↑4 ↓15)`
after the capture normalization zeroes the file-recap duration too (FX's
recap lead `N files changed +A -D · [ran N commands · ]Ns` joins the turn
summary durations already zeroed; before that, FX's recorded `1s` and XFX's
`0s` differed on one cell; the normalization is a separate `FILE_RECAP_LEAD`
rule so the recap prefix stays and the width holds). On the lane,
`compare.ts --check --only S04-approval-shell-ask,S05-question-tool,S10-question-freeform,S11-question-batch,S12-approval-file-review --no-splits`
passes 5 cases and 15 checkpoints (S04 2, S05 2, S10 4, S11 4, S12 3), with
both negative controls detected, and the full `capture.ts --check` replays all
49 cases (S10–S12) before the pickers lane's four cases were merged with
them: the macOS reference manifest now carries both lanes' cases (53 cases /
133 checkpoints, SHA-256 `b69d49c1fb085a6460e580297ea440f73cf1e3e5d432ee6ccfcfbd135954279c`), and the pending Linux re-records are
recorded in [xfx2-packaged-qualification.md](xfx2-packaged-qualification.md). The three
cases are added at the end of `cases.ts` so other lanes appending cases merge
cleanly; `areaOf` maps `S10`/`S11` to `questions` and `S12` to `approvals`.

Verified on Linux: `capture.ts --check` twice per architecture (46 cases, 105
checkpoints, 0 failed); `compare.ts --self-test` detects both negative
controls with each Linux manifest and binary; representative compare on
x86_64 (G01, M05, S02, S04, T11) = 4 DIFF + 1 MISSING and on aarch64 (G01,
S04) = 2 DIFF, with the same first diffs as the macOS inventory at `57bbb85`.
The Linux cells equal the macOS capture for 45 of 46 cases; only
`F07-status-panel`'s `status` checkpoint differs (the `/status` Auth label and
Build revision come from the newer FX build, and on threadripper the longer
run path shifts the wrapped Workspace row past the capture's `<RUNS>/`
substitution; see [xfx2-fx-capture.md](xfx2-fx-capture.md) "Linux results").
For XFX comparison on Linux the Linux `expected.json` is the reference; a
long run path can leave the `/status` Workspace row unnormalized on both
sides in the same way, which is the recorded normalization gap.

## Nav/settings lane cases (2027-01-02)

The macOS capture gained six cases from the same FX 0.0.21 binary
(`dd461d7f…`): `T14-transcript-pageup-pagedown` (8 checkpoints),
`T15-full-transcript` (8), `G17-settings-prompt-history-off` (7),
`G18-settings-message-background` (5), `G19-settings-sound-level` (5) and
`G20-settings-rex-session-names` (3). `tests/fx-parity/manifest.json` is now
56 cases / 158 checkpoints, SHA-256 `07087bc9ab6d781aeff337a7c0f627971a39128ed768b576be902df736345b2f`
(was `3a15d1c1…`, 50 cases / 122 checkpoints); `capture.ts --check` replays
all 56 cases / 158 checkpoints with 0 failed. Two capture normalizations were
added to `dev/parity/expect.ts` (`normalizeFullTranscript`, applied like the
other rules to line and run text, and listed in the manifest's
`normalization`):

- **Full transcript clocks and dates** — a clock time `HH:MM:SS` becomes
  `00:00:00` and a full transcript prompt date line `Mon D HH:MM:SS` becomes
  `Jan 1 00:00:00`; FX's pager and XFX's pager print the local wall clock, the
  same nondeterminism class as the `/sessions` stamp.
- **Full transcript durations** — the elapsed duration in a full transcript
  Turn row (`Turn · <clock> · <duration>`) and model-call row
  (`<clock> · <model> · <duration> · in N · out M`) becomes `0s` / `0.0 s`,
  the same class as the turn-summary and activity durations. Both rules are
  no-ops on the earlier 50 cases' cells.

T14 freezes inline PageUp/PageDown leaving the overflowed transcript in place
(and the `/settings` picker paging by 11 rows at 80x24); T15 freezes the Ctrl+O
pager at its tail, after PageUp, Up and PageDown, on Esc close, and on Ctrl+O
reopen/close; G17–G20 freeze the Prompt history, Message background, Sound
level and Rex session names rows in `/settings`. T15's pager checkpoints also
compare the terminal modes: FX enters the alternate screen for Ctrl+O, so the
full-transcript checkpoints expect `alternate_screen: true` (and the replay
engine's `autowrap: true`) and the closed checkpoints return to `false`; XFX
writes `ESC[?1049h` / `ESC[?1049l` for the pager and matches.

Compare on this host (macOS arm64, the same FX binary `dd461d7f…`):

```sh
bun dev/parity/compare.ts --check --accepted dev/parity/accepted.json --wait-ms 30000 \
  --only G01-boot-idle-80x24,G05-settings-overlay,G11-settings-toggle-persists,T05-continue-session,T06-resume-picker,T10-wide-narrow-reflow,T14-transcript-pageup-pagedown,T15-full-transcript,G17-settings-prompt-history-off,G18-settings-message-background,G19-settings-sound-level,G20-settings-rex-session-names
```

= **12 cases PASS (51 checkpoints PASS)**, 0 DIFF/MISSING/TIMEOUT/ERROR; both
negative controls detected; accepted manifest `770bb9d7…` unchanged (9 entries;
0 applicable, 0 used, 6 host-skipped, 0 unused). A second run over cases the
change could touch (`T04-resize-mid-turn`, `C03-prompt-history-recall`,
`T12-fork-enter`, `T02-cancel-escape`) was **4 cases PASS (19 checkpoints
PASS)**; the full 56-case set was not re-run in this lane.

## Launch-mode pairing (docs/roadmap.md)

"Compare default XFX with FX in full-access mode to account for the requested
default." FX's bare launch defaults to `auto`; XFX's bare launch defaults to
`full-access`.

| FX capture case launch | XFX launch | Rule |
| --- | --- | --- |
| `--full-access` | (bare, no mode flag) | XFX bare default (full access) ↔ FX `--full-access` (M01, S02, S03, S05, S06, T01–T04) |
| `--yolo` | `--yolo` | XFX `--yolo` alias ↔ FX `--yolo` (M02) |
| `--ask` | `--ask` | XFX `--ask` ↔ FX `--ask` (M03, S04) |
| `--auto` | `--auto` | XFX `--auto` ↔ FX `--auto` (M04) |
| bare (FX default `auto`) | `--auto` | FX default (auto) ↔ XFX `--auto` (G, C, S, T cases captured under auto) |
| `-c` | `--continue` | XFX `--continue` resumes the workspace's remembered pointer (`continue/<sha256(workspace)>`) or newest committed session (T05, T07–T09, T13, F02, F04, F05, F07) |
| `-r <FX id>` | `--resume <id>` | XFX reads FX 0.0.21/v1 fixtures for display and imports their committed turns into a fresh XFX v2 session (F03, F06) |

XFX's settings carry `tools: [read_file, write_file, edit_file, shell,
toolbox, subagent]` for every case (XFX's default is `["read_file"]`) and a
`permission` map that mirrors the paired FX mode: `full-access` ignores the
map; `ask` marks `read/edit/shell/toolbox/subagent` as `ask` (FX's ask mode
prompts for every action with no explicit rule); `auto` leaves the map empty
so XFX's auto defaults apply (reads and workspace edits run, other unset keys
prompt). Subagent/MCP surfaces stay unconfigured as in the FX capture.

## Documented wait/key adaptations

An FX expectation whose behaviour XFX documents under different wording is
mapped only where `docs/xfx2-full-access.md` or the XFX TUI help names the
equivalent; everything else stays a recorded MISSING when the wait times out.
There are no wait or key overrides today: XFX shows FX's own words and takes
FX's own keys for the cases that used them before — the statusline mode switches
(M05, M06), the `▪ Cancelled · What can fx do differently?` row (T02, T03) and
the `Permission needed · Choose one` approval panel answered by `1`–`3` (S04).

`preSession` also accepts `turns` (a list of `{prompt, replies, waitFor}`):
`capture.ts` and `compare.ts` seed a multi-turn session through FX or XFX's own
session interface, queueing each turn's `Reply` parts and waiting for the last
text reply (or `waitFor`, for a reply that renders as Markdown). A seed passing
`--full-access` runs XFX's bare full-access default (`T13-restored-tool-history`).

## Normalizations

The capture's normalizations (`dev/parity/expect.ts`, `manifest.json`
`normalization`) apply to XFX's screens with XFX's own run values:
disposable paths (`<WORKSPACE>`, `<FX_HOME>`, `<HOME>`, `<TMP>`, `<RUN>`,
`<RUNS>/`, `<RUN_LEAF>`), elapsed durations (turn summary rows, including a recap-led
restored summary `  1 file changed +4 -1 · ran 1 command · 1s (↑8 ↓20)` → `… · 0s (…)` and the
file-change recap lead `N files changed +A -D · [ran N commands · ]Ns`; the recap text is
compared as is), full-transcript clocks, prompt dates and durations, the approval shell
path and resume-picker age token, and styled-run width shifts.

XFX-specific additions (documented, narrow, and only for the same
nondeterminism classes the capture already normalizes):

1. **XFX session ids** — XFX's 32-hex session id and its 8-character display
   prefix (`/sessions`, `resumed session <8>`, `new session <8>`) become
   `<SESSION_ID>`. The capture substitutes FX's 12-character ids per case with
   its own `substitutions` array; XFX ids are freshly generated 32-hex ids.
2. **XFX `/sessions` wall-clock stamp** — XFX's `/sessions` listing prints the
   absolute local update time (`%Y-%m-%d %H:%M`); the stamp becomes `<STAMP>`,
   the same wall-clock class as FX's relative age token (`now`/`5m`/`2h`).
3. **Exit cases' final `autowrap` flag (T11)** — the FX tape recorder stops
   before FX writes its shutdown `ESC[?7h`, so the frozen final modes of an
   exit case record `autowrap: false`; the capture's own live tmux evidence
   (`terminal.restored_modes.wrap_flag: "1"`) shows FX restores autowrap on
   exit. For the final whole-tape screen of a case whose
   `terminal.restored_modes.wrap_flag` is `"1"`, an XFX `autowrap: true` is
   compared as equal. Every other mode is compared exactly.

Nothing else is normalized. Layout, glyphs, colors/styles, bold/faint/italic/
underline, links, cursor visibility/position, terminal modes, alternate
screen, autowrap and keyboard protocol are compared exactly. In particular
the differences below are *not* normalized away: XFX's `> ` composer and
plain-text transcript versus FX's `┃`-box/statusline layout and styled runs;
XFX's last-row footer versus FX's statusline block; XFX's alternate screen,
autowrap and missing kitty keyboard protocol versus FX's terminal modes; and
XFX's hidden cursor versus FX's visible composer cursor.

## Comparison dimensions

Per case and per reached checkpoint: the full cell grid decoded by
`fx replay --cells` — text, style runs, links, cursor (`row/col/visible`), the
eight terminal modes and the grid size (`cols`/`rows`, resized cases included).
The first differing cell is the earliest changed line, then the earliest
column where a character or a cell style differs; every diff carries the
changed line count and the changed mode/cursor/size sets.

The whole-tape final screen is compared too (`expected.final.cells`), which
is how the post-exit screen and the T11 terminal state are checked.

Side effects:

- **Workspace effects** — every file under the run workspace with SHA-256 and
  content, compared with `expected.effects` (missing, unexpected and changed
  files are reported with the first differing content line).
- **Sessions** — XFX's `sessions/v2/<32-hex>/log.jsonl` count and committed
  turns versus `expected.sessions`. FX v2 item logs and XFX journal v1 records
  use different schemas by design ([xfx2-fx-inventory.md](xfx2-fx-inventory.md)
  "Session storage"), so record schemas are recorded side by side but the
  comparison is session count + committed-turn presence.
- **Tool calls** — the latest session's `xfx observe --json` document is run
  after the case; its `tool_calls` (tool name, committed flag, and the
  arguments/result text and status `observe` exposes) are recorded in the
  report and cross-checked through the workspace effects.
- **Model catalog per case** (pickers lane) — a case may declare `models`
  (the provider catalog its fake serves): the FX gateway lists it at
  `/coding-agent/v1/models` and the XFX chat gateway at `/v1/models`, and
  XFX's profile `model_metadata` declares every listed model so both pickers
  show the same rows. The XFX chat fake echoes the requested model in every
  stream chunk, so a case that switches models (G10) gets a consistent
  stream under the new model. XFX runs with `FX_MODEL` set as FX does, so
  `/model`'s `model=process_override` notice compares.
- **Terminal** — exit status and tmux's restored terminal modes after exit
  (`wrap_flag`, `cursor_flag`, `alternate_on`, ..., `pane_key_mode`) against
  `expected.terminal`.

Status semantics: **PASS** (script completed, all checkpoints/final/effects/
sessions/terminal match), **DIFF** (script completed and at least one
comparison differs), **MISSING** (script or launch could not complete because
an expected FX behaviour/text is absent — unsupported launch flag, missing
feature, settled wait timeout, missing tool, absent classifier), **TIMEOUT**
(XFX kept writing or never exited within the wait), **ERROR** (harness or
setup failure). Reached checkpoints are still compared and reported for
MISSING/TIMEOUT cases.

## Report

`report.json` (`schema: "xfx2.parity-compare/v1"`) contains: reference and
runner metadata (`fx` binary/sha256/version, `fx.matches_manifest`, `xfx`
runtime paths, manifest SHA-256, case/checkpoint counts); the pairing table
per case; the normalization list; the terminal-engine evidence (same
`fx replay --cells` binary/sha256 for both sides, tapes replayed per side);
summary counts overall, by area and by exercise row; `negative_controls`;
`splits`; `accepted` (the manifest path, SHA-256, applicable/used/unused
entry counts) when `--accepted` is given; and per case: status (`PASS`,
`ACCEPTED`, `DIFF`, `MISSING`, `TIMEOUT`, `ERROR`), pairing, `checkpoints[]`
(name, XFX frame, status, first diff, diff sets, `line_diffs` for accepted
matching, XFX screen SHA-256), `accepted`/`unaccepted` line lists,
`first_diff` (checkpoint, kind, line/col, got/want char and line, region),
`final_screen`, `effects`, `sessions`, `tool_calls`, `terminal`, `missing`,
`error`, `replay` commands
(`xfx_replay`, `fx_replay`, `xfx_full_replay`), the last XFX pane text and
duration.

Ctrl-C or SIGTERM closes every live XFX tmux server and gateway and dies by
the signal (130/143); re-running `--check` starts clean.

Replay commands name the exact tape and frame (`fxtape.py slice <tape> N -o
cut && ~/.local/bin/fx replay cut --cells`); the XFX tape path is the
disposable run under `.work/tmp/xfx-compare/runs/<id>/.../screen.fxtape`, the
FX tape is `tests/fx-parity/cases/<id>/tape.fxtape`. The human summary prints
one line per case, then the first-diff detail and both replay commands for
every non-PASS case, the area/row counts, the negative controls and the split
results.

## Negative controls

The comparator and the command's exit path are verified by two controls run
by `--check` and recorded in `negative_controls` (also runnable alone):
`--negate-cell` and `--negate-permission`. Both start from the passing
reference baseline: the frozen FX tape for the control case is replayed
through `fx replay --cells`, normalized with the case's substitutions and
compared with `expected.json` (must be equal — this is the same evidence
`capture.ts --check` uses).

- `negate-cell`: mutates one expected cell on the baseline (G01 idle, line 0
  col 1, `x` → `X`, updating the covering run's text). The comparator must
  report that exact line/col as the first differing cell (`detected: true`);
  the check fails if it is not detected.
- `negate-permission`: mutates one expected permission outcome on S04
  (`approved.txt` created by the allowed shell call): the expectation becomes
  a denial (no file) while the approval ran (file present). The effects
  comparison must flag `approved.txt` as unexpected (`detected: true`).

Current result: both detected (cell mutation `line 0 col 1 (x -> X)`;
permission "expected denial vs actual approval detected: file created
(2cf24dba5fb0…) but the FX reference did not create it").

## Input chunk boundaries

A subset of cases (`C01-compose-wrap-edit-multiline`, `C02-bracketed-paste`,
`M06-shift-tab-mode-cycle`) is replayed under different chunkings of the same
input sequence, and each checkpoint's normalized cells must equal the
"whole" chunking's cells: `whole` (one write), `half` (two writes split at a
scalar boundary), `chars` (one write per scalar) and `bytes` (two-byte writes
that cut UTF-8 sequences across pty reads). Split pieces are written as
consecutive tmux `send-keys` commands with no added delay: each tmux client
spawn takes about 8 ms (measured 7.1–12.1 ms between reads over 74 gaps on a
loaded host), well inside XFX's 25 ms lone-escape poll window (`POLL_MS =
25`), so a key sequence split across reads is reassembled rather than read as
a slow human's Esc. (`5c00922` removed a 10 ms sleep between pieces: with the
client-spawn latency it put the gap at ~18 ms, and under host load pushed it
past 25 ms, making M06's split chunkings read ESC as a lone Esc and type
`[Z`.) Results are recorded in `splits` (and `--splits-only` runs just this).

Current result on main `84ba89d`: `whole`, `half`, `chars` and `bytes` decode
identically on all three cases (C01 6 checkpoints, C02 2, M06 4), including
C02's split `ESC[200~`/`ESC[201~` bracketed-paste sequences and C01/C02's
split UTF-8 characters. The earlier `bytes` defect recorded at `cdbef77` (a
read ending inside a UTF-8 character lost the chunk) is fixed in
`src/tui/`.

## Current inventory (2027-01-01, main `cdbef77`, FX manifest 46 cases / 105 checkpoints)

**Later additions (pickers, fork, nav/settings, restored-history and panels lanes,
2027-01-02/03):** the macOS manifest `tests/fx-parity/` now holds **61 cases / 178
checkpoints** (SHA-256
`dd5eeca3ddefd7b4dc0a9f77785ed01c6d4707eef75649444a2225561aa99dcd`): the 46
above plus `G10-picker-applies-model` (3), `G11-settings-toggle-persists` (5),
`G12-theme-from-file` (3), `T12-fork-enter` (6), `T16-fork-pinning` (8),
`T14-transcript-pageup-pagedown` (8), `T15-full-transcript` (8),
`G17-settings-prompt-history-off` (7), `G18-settings-message-background` (5),
`G19-settings-sound-level` (5), `G20-settings-rex-session-names` (3),
`T13-restored-tool-history` (1), `S10-question-freeform` (4),
`S11-question-batch` (4) and `S12-approval-file-review` (3) checkpoints. Each
lane verified its subset on the merged tree: the pickers lane's full run of the
then 50-case set gave 50 cases = 49 PASS + 1 ACCEPTED (F07) and 122 checkpoints =
121 PASS + 1 accepted with `--accepted dev/parity/accepted.json` (unchanged; 3
applicable, 3 used, 0 unused); the fork lane ran T16 plus five regressions (6
PASS, 22 checkpoints); the nav/settings lane ran its six plus six regressions (12
PASS, 51 checkpoints); the restored-history lane ran T13 plus eight regressions
(9 PASS, 24 checkpoints); the panels lane ran S04, S05, S10–S12 (5 PASS, 15
checkpoints). A full 61-case compare on the merged tree is re-run by the captain
with the packaged qualification. The compare also lets `--wait-ms` raise the XFX
launch readiness wait, for a loaded host.

**Later additions (model controls lane, 2027-01-03):** the macOS manifest now
holds **65 cases / 199 checkpoints** (SHA-256
`b73cd7ab399bcb533a3b62ff8fbbfd0e7b0489fbee9f84e4979bed175436bb21`): the 61
above plus `G13-model-picker-effort-persist` (6 checkpoints),
`G14-effort-command` (5), `G15-fast-mode-settings` (7) and
`G16-provider-catalog` (3); all four PASS exact in the compare (both the
cases' screen cells and their own `settings.json` and gateway-request
assertions), and the earlier cases are unchanged: `--only` the four new ids
plus `G05-settings-overlay,G06-model-picker,G10-picker-applies-model,M01–M06`
and `G01-boot-idle-80x24` passes with `--accepted dev/parity/accepted.json
--wait-ms 30000`, and the accepted manifest (`770bb9d7…`) is unchanged and
valid because the new cases pass exactly. XFX runs the four on a loopback AI
Gateway connection (`xfxProvider: "gateway"` in the case: profile `provider:
"gateway"`, `protocol: "vercel-ai-gateway"`, loopback `base_url`), the same
fake and `/v4/ai/language-model` protocol FX uses, so both programs read the
same `/coding-agent/v1/models` catalog (entries with `reasoning_options`,
`fast_options` and the OpenAI-priced `service_tiers.ultrafast`) and send the
same `reasoning`/`providerOptions` fields. The fake's finish event echoes the
tier a request asked for (`providerMetadata.gateway.serviceTier`), so FX's
unconfirmed-Ultrafast warning does not depend on host timing. No wait or key
overrides were added. Capture details for the four new cases are in
[xfx2-fx-capture.md](xfx2-fx-capture.md).

The Linux manifests
(`tests/fx-parity-linux-x86_64/`, `tests/fx-parity-linux-aarch64/`) still
hold the original 46 cases until they are re-recorded on Linux; a
`--reference` Linux compare of the new ids reports them missing there. The
manifest's SHA-256 changed with the new cases (recorded in
[xfx2-packaged-qualification.md](xfx2-packaged-qualification.md)). Capture
details for the earlier four cases are in
[xfx2-fx-capture.md](xfx2-fx-capture.md).

**Fork detail lane (2027-01-03).** The macOS manifest `tests/fx-parity/` now
holds **51 cases / 130 checkpoints** (SHA-256
`e5fd1449d874266b30260b9b6bbc01ed5fcf612200b920b54aeee2b69e94af5a`): the 50
above plus `T16-fork-pinning` (8 checkpoints: three turns, the fork menu moved
up to the second prompt, the fork before it with the notice, the raw `Resume
the original session with:` / `fx --resume <source id>` block and the composer
prompt, `/resume` listing the source, the fork-of-fork menu, the fork of the
fork with one ` (fork)` mark, `/resume` listing the fork before its source, and
closed). The case opens and closes `/status` in the fork without a checkpoint
because its Auth, Step limit and Build rows are F07's known differences,
accepted only for F07. `bun dev/parity/compare.ts --check --accepted
dev/parity/accepted.json --wait-ms 30000 --only
T16-fork-pinning,T08-fork-session,T12-fork-enter,T06-resume-picker,T09-new-session,G01-boot-idle-80x24`:
**6 cases = 6 PASS, 0 DIFF/MISSING/TIMEOUT/ERROR; 22 checkpoints = 22 PASS**;
both negative controls detected; the accepted manifest (`770bb9d7…`) is
unchanged (0 applicable, 0 used, 6 host-skipped). `bun dev/parity/capture.ts
--check`: **51 cases, 130 checkpoints, 0 failed**. The new case exposed one
picker difference outside the fork itself: XFX's `/resume` rows padded the
turn-count column with a trailing space on the selected row, so
`src/tui/sessions.xsh` no longer pads the turns text (FX aligns the workspace
and age columns only); `T16`'s `resume-lists-original-and-fork` now matches
cell-for-cell. The Linux manifests (`tests/fx-parity-linux-x86_64/`,
`tests/fx-parity-linux-aarch64/`) still hold the original 46 cases until they
are re-recorded on Linux.

The snapshot below is the 2027-01-01 inventory at main `cdbef77` (recorded
before the screen/title/streaming lanes); it is kept as the record of the
starting point, not the current result.

Command: `dev/parity/compare.sh` (exit 1). **46 cases: 0 PASS, 15 DIFF, 31
MISSING, 0 TIMEOUT, 0 ERROR. Checkpoints: 35 compared, 0 passed, 35 diff, 70
not reached.** Negative controls: both detected. Splits: C01/C02 FAIL on
`bytes`, all three pass on `whole`/`half`/`chars`.

By exercise row: G 10 (2 diff, 8 missing), M 7 (6 diff, 1 missing), C 4 (3
diff, 1 missing), S 8 (4 diff, 4 missing), T 17 (0 diff, 17 missing).

By area:

| Area | Cases | Result |
| --- | --- | --- |
| startup/idle | G01, G02 | 2 DIFF |
| statusline/modes | M01–M04 | 4 DIFF |
| mode switching | M05, M06 | 2 DIFF (all checkpoints reached, 5 + 4) |
| composer | C01, C02 | C02 DIFF; C01 MISSING after 4 DIFF checkpoints |
| history | C03 | DIFF (6 checkpoints) |
| editor | C04 | DIFF (2 checkpoints) |
| slash picker | G03 | MISSING |
| help | G04 | MISSING |
| overlays | G05–G09, F07 | 6 MISSING |
| markdown | S01 | DIFF |
| streaming | S06 | MISSING |
| tool calls | S02 | DIFF (effects + sessions match) |
| tool errors | S03 | DIFF (effects + sessions match) |
| approvals | S04 | DIFF (effects + sessions match) |
| questions | S05 | MISSING |
| provider error | S07 | MISSING |
| retry | S08 | MISSING |
| auto classifier | M07 | MISSING |
| steer | T01 | MISSING |
| cancel | T02, T03 | 2 MISSING |
| resize/reflow | T04, T10 | 2 MISSING |
| resume/compact/fork/new | T05–T09 | 5 MISSING |
| quit/terminal restore | T11 | MISSING (1 DIFF checkpoint; exit status + restored modes match) |
| session fixtures | F01–F06 | 6 MISSING |

Top first-diff lines and missing reasons:

- **Every idle/statusline/footer screen** (G01/G02/M01–M06, and the first
  checkpoint of every turn case): wanted `𝒇x v0.0.21 · Run /help for commands`
  at line 0 col 0, got `>` (XFX's composer is the first row; there is no
  welcome header, no `┃` composer box, no statusline block, no styled runs or
  colors). Terminal modes differ on every reached checkpoint:
  `alternate_screen`, `autowrap` and `keyboard_protocol`; the cursor is hidden
  at the footer (`visible: false`) instead of visible in the composer
  (G01 want row 2 col 2 visible, got row 23 col 36 hidden). XFX's footer is
  `mode | status | in N out N | scroll 0` on the last row (mode labels `full
  access`, `ask`, `auto` match FX's wording; `in 3 out 5` matches the
  gateway's 3/5 usage); FX's statusline is `auto · gpt-5 · ?/256k · auto80%`
  at row 4.
- **M05/M06** reach every checkpoint: `/permissions full-access|ask|auto|reset`
  and Shift+Tab cycling work (`mode set to …`, footer `full access |`, `ask |`,
  `auto |`), but notices and statusline layout differ.
- **C02** pasted composer: wanted FX's `┃` multiline composer with the paste
  preserved on two rows; got one line `> héllo 世界 second line 😀` (XFX
  collapses pasted newlines to spaces; cursor hidden).
- **C03** history: 6/6 checkpoints diff; the second Up moves to the older
  prompt in XFX where FX only moves the cursor to the draft start.
- **C04** editor: the editor's text returns as one line `> edited from editor
  second line` (newline joined) instead of a two-line composer.
- **S01** markdown: 25 changed lines; XFX prints raw markdown (`# Heading
  one`, `**bold**`, fences) as plain unstyled text instead of FX's rendered
  heading/bold/italic/link/list/quote/code styles.
- **S02/S03/S04**: tool and approval rows differ (XFX transcript
  `* write_file note.txt` / `  write_file success: …`; footer permission
  prompt `allow shell? [y/n]` instead of FX's `Permission Needed · Choose
  one` overlay). Side effects match: `note.txt` (S02, SHA-256 equal),
  `approved.txt` (S04, equal), session count + committed turn equal, and
  `observe` records tool calls `write_file,edit_file,shell` (S02),
  `shell,read_file` (S03), `shell` (S04).
- **MISSING — slash commands/overlays**: `/`, `/help`, `/settings`, `/model`,
  `/theme`, `/agents`, `/skills`, `/mcp`, `/rename`, `/compact`, `/fork`,
  `/resume`, `/status` do not exist in XFX. Typing them and pressing Enter
  submits the text as a model prompt (the gateway has no queued reply →
  footer `refused`) and creates a session where FX created none (sessions diff
  on G04–G09); `/` opens no completion menu (G03).
- **MISSING — turn behaviours**: no incremental streaming (S06, T01–T04 wait
  for partial text before any checkpoint; XFX emits the assistant message
  only when the reply completes and `thinking` stays until then); no
  `ask_user_question` tool (S05: XFX fails the turn `error` with
  `unsupported tool request`); provider errors are not shown as FX's error
  row (`S07`: footer `refused`, no message); no 500 retry (S08); no
  `permission_decision` auto classifier (M07: XFX auto shows `allow shell?
  [y/n]` and never sends the classifier request; `auto.txt` is not created);
  no exit-confirmation hint (C01, T11: first Ctrl+C exits, `FX_EXITED=0`
  replaces the screen; exit status 0 and restored tmux modes match FX's
  expected T11 terminal state); no line wrapping (T10's reply line is clipped
  at the terminal width, so `narrows to sixty columns` is never visible);
  `/resume` picker absent (T06, F01: XFX prints `usage: /resume <number|id>
  (run /sessions to list)`).
- **MISSING — launch flags/fixtures**: `-c` absent (T05, T07, T08, T09, F02,
  F04, F05, F07); FX/v1 session ids and files unreadable (F03, F06).

## Gaps in the capture exposed by the compare

- `expected.json` has no tool-call inventory: only `effects` (files) and
  session record counts/kinds. XFX's tool calls are recorded from
  `xfx observe --json` and cross-checked through effects, but FX's own tool
  calls (names, arguments, result status) are not in the reference, so
  tool-call parity is inferred rather than compared directly. **Capture
  change requested:** record per case the FX tool calls (name, arguments
  digest/text, result status) in `expected.json`/`manifest.json`.
- `expected.json` `sessions` records FX's v2 item-log record counts and
  kinds; XFX's journal v1 has different kinds, so only session count and
  committed-turn presence are compared. **Capture change requested:** add a
  normalized session-history summary (restored turns, prompts/replies/tool
  rows and usage) so "history after restart (list/resume)" can be compared
  semantically, and pair `-c`/`-r` cases with an explicit XFX-format seeding
  recipe (recreate the same history through XFX's own session interface as
  the inventory mapping suggests) instead of only FX v1 fixture files. The
  seeding half is done for the multi-turn case (`preSession.turns`, T13); the
  normalized session-history summary is still not part of `expected.json`.
- `capture.ts` `sessionIds()` treats every entry under FX's
  `sessions/v2/` as a session id (S02's substitutions contain `.tmp`,
  `index.jsonl`, `index.lock` → `<SESSION_ID>`); those substitutions should
  be restricted to directories so literal text is not masked.
- FX's reference `restored_modes` exist only for T11 (the only exit case);
  the compare checks tmux modes the same way and XFX matches. No change
  needed, but a second exit-restoration case would strengthen it.
- XFX's `/sessions` absolute timestamp needed the `<STAMP>` normalization
  above; FX's capture has no equivalent need.

## XFX defects found by the harness (not fixed in this lane)

1. Partial UTF-8 pty reads are dropped (`src/tui/app.xsh` `perform` Poll /
   `src/tui/term.xsh` `read`: `chunk.utf8() ?? ""`), so input chunk boundaries
   inside a multibyte character corrupt the draft (C01/C02 `bytes` chunking).
2. Unknown `/` commands are submitted as model prompts instead of showing a
   notice/error and never create sessions in FX (G04–G09 sessions diff).
3. Interactive turn failures (`refused`) show no reason on screen; FX shows
   the error row (`S07`).
4. No line wrapping in the transcript view (`view.line` clips at width; T10).
5. A lone Escape prefix flushes after 25 ms (by design for Esc), which is why
   split chunks must stay within that window; documented as driver timing.

## Restored tool history (`T13-restored-tool-history`, 2027-01-02)

`preSession` now accepts `turns`, so a case can seed a multi-turn session with
real tool calls through each program's own session interface. T13 runs two
seeded turns (write + edit + shell in one group; a lone read; a failed shell
and a missing read in one group; a bold Markdown reply) and resumes with `-c`.
FX's restored screen is frozen at 100x40: `» session resumed: update note.txt
and check it`, `● Edited a file, ran a command ✓` / `├ Edited note.txt +4/-1 ·
2 changes` / `└ Ran wc, cat`, `  1 file changed +4 -1 · ran 1 command · 0s
(↑8 ↓20)`, `● Read note.txt`, `● Ran a command ✗` / `├ Exited 3 printf ·
out-lineerr-line` / `└ Couldn't read missing.txt · Path not found:
missing.txt`, `  SECOND TURN DONE` (bold `TURN`), `  0s (↑11 ↓15)` and the
statusline `… · in23 · ↓35 · cost?`. XFX projects the stored messages through
`story.history_entries` into the same tool groups and PASSes the checkpoint
and final screen with matching effects, session and terminal. A long restored
transcript scrolls the notice off the top at 100x30 (as FX does), so the case
uses 100x40 to keep the notice on screen for the launch-readiness wait.

## Recommended repair order (largest user-visible gaps first)

1. **Screen layout and terminal state** — welcome header, `┃` composer box,
   statusline block, styles/colors/bold/dim runs, visible composer cursor,
   main screen instead of alternate screen, autowrap off, kitty keyboard
   protocol on (G01/G02/M01–M06, every turn case's first checkpoint).
2. **Slash commands, completion menu and overlays** — `/` completion, `/help`,
   `/settings`, `/model`, `/theme`, `/agents`, `/skills`, `/mcp`, `/rename`,
   `/fork`, `/resume` picker, `/status`, `/compact` notice; stop submitting
   unknown slash text to the model and creating sessions (G03–G09, F07, T06,
   F01).
3. **Streaming, tools, errors, retries** — incremental assistant text +
   activity row, tool call/result rows matching FX, error rows, 500 retry
   (S01–S03, S06–S08, T01–T04 depend on partial text; C01/T04/T10).
4. **Composer** — multiline draft, newline insertion vs Enter submit, wrapping,
   Unicode cursor motion, history semantics (second Up), editor multiline
   return, exit-confirmation hint (C01–C04, T10, T11).
5. **Approvals, questions, auto classifier** — FX approval/question overlays,
   `ask_user_question` tool, safety classifier request and auto text
   (S04, S05, M07).
6. **Session flags and fixtures** — `-c` continue, `--resume` accepting FX
   session/v1 fixtures or recreating them, `/resume` picker (T05–T09, F01–F07).
7. **Input robustness** — retain partial UTF-8 bytes across pty reads (C01/C02
   `bytes` split defect) before the split check can pass.

## Reproduce

On macOS arm64 with the pinned runtime pair, module cache, `tmux`, `python3`,
`bun` and the FX 0.0.21 reference binary at `~/.local/bin/fx`:

```sh
cd ~/repos/xfx/.work/wt/xfx2-parity-compare    # or any checkout at the lane commit
dev/parity/compare.sh                          # ~6-8 min under load; report in .work/tmp/xfx-compare/report.json
bun dev/parity/compare.ts --check --only G01-boot-idle-80x24,S04-approval-shell-ask
bun dev/parity/compare.ts --self-test
```

Replay one failing checkpoint by hand with the report's commands, e.g.:

```sh
python3 dev/parity/fxtape.py slice <xfx tape> <frame> -o .work/tmp/cut.fxtape
~/.local/bin/fx replay .work/tmp/cut.fxtape --cells
```

The report's replay commands name the FX binary the run used (`--fx` or
`FX_BIN`, default `~/.local/bin/fx`), so a Linux run prints the Linux binary.
On Linux the same commands run through `dev/parity/linux-capture.sh`:

```sh
dev/parity/linux-capture.sh x86_64 check
dev/parity/linux-capture.sh x86_64 self-test
dev/parity/linux-capture.sh x86_64 compare --only G01-boot-idle-80x24,S04-approval-shell-ask
dev/parity/linux-capture.sh aarch64 check
```
