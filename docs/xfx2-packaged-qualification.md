# Packaged XFX qualification (XFX-2)

The packaged release is qualified from a fresh scratch install by one
unattended command, `dev/parity/qualify.sh` (or `bun dev/parity/qualify.ts`).
It extracts one release archive into a disposable directory under the repo's
`.work/tmp`, verifies the installed files and digests, exercises `xfx` and
bare `xfx tui` with a scrubbed environment, runs the full differential compare
(`dev/parity/compare.ts --check --xfx <installed xfx> --accepted
dev/parity/accepted.json`) against the frozen FX 0.0.21 reference for the
running host, runs the accepted-differences negative control, and prints one
summary JSON document. It covers roadmap item 4 ("Prove the release is ready")
on macOS arm64 and both supported Linux architectures.

## The command

```sh
dev/parity/qualify.sh --archive out/xfx-darwin-arm64.tar.xz \
  --reference tests/fx-parity --fx ~/.local/bin/fx
```

`qualify.ts` options:

- `--archive PATH` (required) — release archive (`xfx-<target>.tar.xz`).
- `--reference DIR` (required) — frozen FX reference set: `tests/fx-parity`
  (macOS arm64), `tests/fx-parity-linux-x86_64` or
  `tests/fx-parity-linux-aarch64`.
- `--fx PATH` — FX binary matching the reference manifest's `fx.sha256`
  (default `~/.local/bin/fx`, or `FX_BIN`).
- `--fx-source DIR` — FX source checkout with `tests/fixtures/v1-sessions` for
  the v1 session fixture cases (default `FX_SOURCE` or
  `~/repos/laputa-systems/fx`; threadripper uses
  `~/repos/xfx/.work/tmp/linux-capture/fx-source`, the ctrs container
  `/opt/fx-source`).
- `--accepted PATH` — accepted-differences manifest (default
  `dev/parity/accepted.json`); `--no-accepted` runs with zero tolerated
  differences.
- `--arch auto|darwin-arm64|linux-arm64|linux-x64` — expected host target
  (default `auto`; an explicit value must match the running host).
- `--work DIR` — disposable work directory under a `.work/tmp` path (default
  `<repo>/.work/tmp/xfx-qual`; removed and recreated).
- `--scratch DIR` — compare run/tape scratch directory, also under `.work/tmp`
  (default `<work>/scratch`; removed and recreated). Keep its absolute path
  34–58 characters long so the `/status` Workspace row wraps at the folder
  boundary like the reference (see "Known gaps").
- `--report PATH` — summary JSON path (default `<work>/qualify.json`).
- `--no-splits` — skip the compare's input-chunking split check.
- `--no-negative-control` — skip the accepted-differences negative control.

What it does, in order:

1. Removes and recreates `--work` and `--scratch` under `.work/tmp`.
2. Extracts the archive into `<work>/install` with `tar -xf`, or with
   `python3`'s `lzma`/`tarfile` when the host has no `xz` binary (the ctrs
   Ubuntu container).
3. Verifies the install: top level is exactly `bin/`, `integrations/`,
   `modules/`, `src/`, `xd/`, `xfx`, `xsht-config.ini`; `xfx` and `bin/xsh`
   exist and are hashed; `bin/xsh` matches the
   `bootstrap/buildlib-tasks.lock` runtime row for the host target; every
   `modules/` file matches its lock row and nothing is missing or extra;
   every `xd/` file matches its row in `conformance/x3/xd-modules.lock` and
   nothing is missing or extra; `integrations/xd/src/` holds exactly
   `xd_delegate.xsh` and `xd_delegate_cmd.xsh` matching the repository;
   `xsht-config.ini` names `src`, `modules` and `xd`; the installed `src/`
   tree digest equals the repo's `src/` tree digest.
4. Fresh-install checks with `env -i HOME=<work>/home TMPDIR=<work>/tmp
   FX_HOME=<work>/fxhome PATH=/usr/bin:/bin` from `<work>/workspace`:
   `xfx --version`, `xfx --help`, `xfx tui --help`, `xfx status --json`
   (version matches `--version`, no profile present), and bare `xfx tui` in a
   tmux pane with a `settings.json` in the scratch `FX_HOME`, waiting for the
   welcome header (`Run /help for commands`).
5. Runs `compare.ts --check --reference <reference> --fx <fx> --xfx
   <install>/xfx --scratch <scratch> --report <work>/compare-report.json
   --accepted <accepted>` (unless `--no-accepted`), i.e. every case,
   checkpoints, final screens, effects, sessions, terminal state, the
   `--self-test` negative controls (one mutated cell, one mutated permission
   outcome), the input-chunking splits and the exit semantics.
6. Runs the accepted-differences negative control: copies the reference,
   mutates one non-accepted line (a digit in the accepted case's checkpoint
   expected cells, updating its style run), runs `compare.ts --only
   <accepted case>` with the accepted manifest, and requires exit 1, the case
   reported `DIFF`, the mutation named as the only unaccepted diff and every
   accepted diff still matched.
7. Prints the summary JSON on stdout and the human progress, the full compare
   log (fixture, first differing checkpoint, replay commands on failure) on
   stderr; writes the same JSON to `--report`.

Exit codes: `0` only when the install checks, all fresh-install checks, every
compare case (`PASS` or `ACCEPTED`), both compare negative controls, all
splits and the accepted-differences negative control pass; `1` on any
failure; `2` on a usage error (including an FX binary that does not match the
reference manifest).

`compare.ts --xfx PATH` (also `XFX_BIN`) is the packaged-launch switch:
`dev/parity/xfx_driver.ts` runs `<xfx> tui ...` and `<xfx> observe ...` with no
`XSH_MODULE_PATH`, so the extracted archive's own `bin/xsh`, `src/` and
`modules/` run; the default stays the pinned debug runtime pair and
`src/main.xsh`.

## Building the archives

The archives are built from the commit under test with `dev/artifact.xsh`,
the pinned XSH runtime assets and the pinned XMCP module closure
(`bootstrap/buildlib-tasks.lock`):

```sh
PATH="$HOME/.local/bin:$PATH" \
XSH_MODULE_PATH="$PWD/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a" \
TMPDIR="$PWD/.work/tmp" \
  .work/tmp/xsh/target/debug/xsh dev/artifact.xsh -- "$PWD" darwin-arm64 \
  .work/tmp/xsh-release-12ec751eb459b63b7dc98f3336f4f07507a530ba-aarch64-apple-darwin \
  <out>/xfx-darwin-arm64.tar.xz
```

and likewise `linux-arm64` with the `aarch64-linux-musl` runtime and
`linux-x64` with the `x86_64-linux-musl` runtime. Each archive contains 98
files: `xfx` (the compiled `dev/launcher.c` dispatcher), `bin/xsh` (the pinned
XSH release runtime), `src/` (81 files), `modules/` (14 files, the XMCP
closure), `xsht-config.ini`. Archives are not committed; `out/` is absent in
this checkout, so they were built into `.work/tmp/xfx2-packaged-qual/out/`.
Like earlier releases, the xz block layout varies between rebuilds of the
same tree; pin these digests.

| Target | Archive bytes | Archive SHA-256 | Runtime SHA-256 (`bin/xsh`) | Launcher SHA-256 (`xfx`) |
| --- | ---: | --- | --- | --- |
| darwin-arm64 | 8,174,448 | `00aa05895e6c2d75965a4aebf4c82f703e5df03aa058fc0beea28c62807684d8` | `e8b9e337bd7b75e2fe2e7a88faad4620fb7ffe444a32af971cbd27a743ea70a7` | `3feb42c46d1075157c26132b4de0497f5c6106d83d787253afbe69f3787e3958` |
| linux-arm64 | 8,895,708 | `2720405c6c2938da4d12517b8619afac61f135a1b07d38e92980cbf67081f86f` | `bdf6f05f73173a90b2373b4a9ed38139b482fdeca7a2f023bfbc199a81f71fc4` | `4d563f4f72c045bee2175cdcbdd7c523622e38c597b1fdf0154d9184e236185c` |
| linux-x64 | 10,462,364 | `cd671385bcd4ec8a0e164a0d57cc537f7e66adbfcfc8b69bc1edfd7b2235e8fb` | `b45f096f9ef065e94fb0ab8650437fc42a529ec2dfc43b5434a0268946285dfa` | `416adc745b856edab5905cd237d249692a3c7532f7bb0400bd6eb4f50e30b41f` |

Build inputs: main `84ba89d` (source tree `a66ebd4`, tree `008e62793ea23417ed90be4c1d93fb42d8771c4`, `src/` tree `5bd189e67cfb96974b0978b82736429af7c9e5b9`), XSH runtime
`release-12ec751eb459b63b7dc98f3336f4f07507a530ba` (`12ec751eb`), XMCP modules
archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`.
`xfx --version` prints `0.0.21`.

## Accepted differences

The roadmap requires zero missing cases and zero mismatches before XFX is
offered for daily use. At main `84ba89d` the compare has 45 exact PASS cases
and one case whose frozen FX expectation records values that belong to FX's
own binary or capture environment: `F07-status-panel`, checkpoint `status`
(the `/status` panel). XFX reports its own honest values there and no FX
value is fabricated:

| Field | FX expected (macOS / Linux) | XFX renders | Why accepted |
| --- | --- | --- | --- |
| Auth | `credential` (macOS) / `AI_GATEWAY_API_KEY` (Linux) | `none` | XFX's `/status` prints the profile's auth kind. The compare's loopback provider uses `auth: {type: "none"}`, so XFX prints `none`. The macOS frozen FX ran with an API-key credential; the Linux FX build names the gateway key (FX commit `fe45ed5d1`). |
| Step limit | `unlimited` | `2000` | FX prints `unlimited` when no step cap is configured. XFX's turn loop caps a turn at 2000 steps by default (`src/config/identity.xsh` `limit = 2000`, `FX_MAX_AGENT_STEPS` / `max_agent_steps` capped at 2000) and `/status` reports its own effective limit. |
| Build | `aa4dc93ca90a` (macOS) / `aa1d57ed4964` (Linux) | `0.0.21` | FX prints its own build revision; XFX prints its own release version (`src/config/identity.xsh` `VERSION`). The archive carries no FX revision. |

On Linux x86_64 two more `F07-status-panel` lines are accepted, and they are
not a product difference: the recorded normalization gap for the wrapped
Workspace row (`docs/xfx2-fx-capture.md`, "Linux cells vs macOS"). The
x86_64 capture ran from the 49-character `linux-capture` tree path, so the
80-column Workspace value split inside the run-root parent substitution
token and the frozen expectation kept the raw capture prefix:

| Field | FX expected | XFX renders | Why accepted |
| --- | --- | --- | --- |
| Workspace (prefix line) | `  Workspace         /home/josh/repos/xfx/.work/tmp/linux-capture/tree/.work/tmp/fx-parity/runs/` | `  Workspace         <RUNS>/` | The capture's raw path could not be substituted; XFX's shorter qualification run path wraps at the folder boundary and normalizes to `<RUNS>/`. Same workspace value. |
| Workspace (leaf line) | `                    F07-status-panel/<RUN_LEAF>/workspace` | `                    <RUN_LEAF>/workspace` | Continuation line of the same wrap: the capture put `F07-status-panel/` on the second line; XFX keeps it on the first. Same workspace value. |

`dev/parity/accepted.json` (`schema: xfx2.parity-accepted/v1`, SHA-256
`770bb9d77e0a45ba1689d8495947dc8ccc7def3efe8b829882413492cbf4c794`) holds every accepted difference, scoped by reference
host (`platform`/`arch`). Matching is literal: the case, checkpoint, exact
`want_line` and exact `got_line` must equal the reported diff; a style-only,
size, cursor, mode, effects, session or terminal difference is never accepted.
A case whose only differences are accepted lines is reported `ACCEPTED`; any
other difference leaves the case `DIFF` and fails the run. An applicable
entry that matches no diff is reported as unused and fails the run too, so the
manifest cannot go stale or over-broaden. `--accepted` is optional: without it
`compare.ts` reports the identical `DIFF` as before.

Whether F07 should have other accepted entries: no. The other 44 checkpoints
of the 45 other cases and the `restored`, `closed` and `final` screens of F07
are exact matches; on Linux x86_64 the two Workspace entries are a harness
normalization gap documented above, not an XFX value. The three honest
`/status` fields are the only product differences.

## Results

### Final merged state (2027-01-02, main `6d93c7b`) — 65-case qualification

After the pickers, fork, nav/settings, restored-history, panels, model-controls and
packaging lanes merged (and the Linux references re-recorded for the same cases) the
three archives were rebuilt at main `6d93c7b` with `dev/artifact.xsh` and `qualify`
passed on every target against the 65-case sets (111 files in each archive: the five
earlier top-level entries, `xd/` with the pinned XD module at `6dea363`/`9079d89`
and `integrations/xd/src/`; `xsht-config.ini` names `src`, `modules` and `xd`).

| | macOS arm64 | Linux x86_64 | Linux aarch64 |
| --- | --- | --- | --- |
| Host | this macOS host | threadripper | ctrs `xfx-linux-capture-arm64` |
| Archive bytes / SHA-256 | 8,244,804 / `5b3d5467493fda9760f8a6487d718aa31841573f620377f8e3851814e19ab3de` | 10,533,168 / `193a2a429d428c6b52d775e7bdaa24a6e62679ab22914584ad4ecec9c8af18df` | 8,966,612 / `9e250e397143ff4ca76f39c32ef44197d818c33a177a5c5ca623bcf2f21f4afd` |
| Reference manifest SHA-256 | `b73cd7ab399bcb533a3b62ff8fbbfd0e7b0489fbee9f84e4979bed175436bb21` | `3a0a5e22305c6350…` | `9ec25b5422cdbf21…` |
| Cases | 65: **64 PASS, 1 ACCEPTED (F07), 0 DIFF, 0 MISSING, 0 TIMEOUT, 0 ERROR** | same | same |
| Checkpoints | 199 compared: **198 PASS, 1 ACCEPTED, 0 DIFF** | same | same |
| Accepted manifest | `770bb9d7…` (9 entries; macOS 3 applicable/3 used/6 host-skipped) | unchanged | unchanged |
| Controls and splits | negate-cell and negate-permission DETECTED, splits C01/C02/M06 identical, accepted-differences negative control DETECTED | same | same |
| Install check | 111 files, `bin/xsh` matches lock, 14/14 modules, `xd/` 7/7 matches lock, adapter matches repo, `src/` 85 files matches repo | same | same |

The archive digests are the canonical built-at-main bytes; publication of a release
tag for them is owner-gated. **Published 2027-01-02 (owner-approved):** tag
`release-6d93c7b5fc0b45fa8202ef4ca8de32863681a1cf` at `6d93c7b` with these three
archives and `SHA256SUMS` (prerelease); the re-downloaded assets verify against
`SHA256SUMS` and the witness check passes 9/9 on the released darwin archive.

Tested revision: branch `feat/xfx2-packaged-qual` at `5c00922` (on main
`84ba89d`, source tree `a66ebd4`). Each target ran `dev/parity/qualify.ts`
(or `qualify.sh`) with its archive, reference set and FX binary as shown under
"Reproduce and replay", and exited 0 (`ok: true`).

| | macOS arm64 | Linux x86_64 | Linux aarch64 |
| --- | --- | --- | --- |
| Host | this macOS host (tmux 3.8a) | threadripper (Alpine 3.25, x86_64, tmux 3.8a) | ctrs `xfx-linux-capture-arm64` (Ubuntu 26.04, aarch64, tmux 3.6) |
| Archive bytes / SHA-256 | 8,174,448 / `00aa05895e6c2d75965a4aebf4c82f703e5df03aa058fc0beea28c62807684d8` | 10,462,364 / `cd671385bcd4ec8a0e164a0d57cc537f7e66adbfcfc8b69bc1edfd7b2235e8fb` | 8,895,708 / `2720405c6c2938da4d12517b8619afac61f135a1b07d38e92980cbf67081f86f` |
| Reference manifest SHA-256 | `40467968db331d621311922764a7f00d77642fc2bc7bceb10fa21f9c58d10187` | `943ea5d08aed15c6da977c0ea29ca6a0410f78d18b7092ca2e34014938bfb170` | `0e6aab0e07d0844026e7426bbebe9a0c021ab625c98b6e6c903b382b3099e865` |
| FX binary SHA-256 | `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597` | `9c05b728d773edac25619c36288a828961543673660f2e43f8b38728e69ea302` | `72332137fdf1999db84151af3ddbabefb4311344b048030e12a56565185b8bbb` |
| FX build revision | `aa4dc93ca90a` | `aa1d57ed4964` | `aa1d57ed4964` |
| Accepted manifest SHA-256 | `770bb9d7…` (9 entries) | `770bb9d7…` | `770bb9d7…` |
| Extraction | `tar -xf` | `tar -xf` | `python3 tarfile+lzma` (no xz binary) |
| Install | 98 files, top level `bin modules src xfx xsht-config.ini` ✓, `bin/xsh` matches lock (`e8b9e337…`) ✓, 14/14 modules match lock ✓, `src/` 81 files matches repo (`cd67786a…`) ✓ | 98 files ✓, `bin/xsh` matches lock (`b45f096f…`) ✓, 14/14 modules ✓, `src/` ✓ | 98 files ✓, `bin/xsh` matches lock (`bdf6f05f…`) ✓, 14/14 modules ✓, `src/` ✓ |
| Cases | 46: **45 PASS, 1 ACCEPTED, 0 DIFF, 0 MISSING, 0 TIMEOUT, 0 ERROR** | same | same |
| Checkpoints | 105 compared: **104 PASS, 1 ACCEPTED, 0 DIFF, 0 not reached** | same | same |
| Accepted diffs | 3 (F07 Auth, Step limit, Build) | 5 (the 3 + 2 Workspace-wrap lines) | 3 (F07 Auth, Step limit, Build) |
| Compare negative controls | negate-cell DETECTED, negate-permission DETECTED | both DETECTED | both DETECTED |
| Input-chunking splits | C01 (6), C02 (2), M06 (4) all identical across whole/half/chars/bytes | all identical | all identical |
| Accepted-differences negative control | detected: exit 1, 3 accepted still matched, mutation the only unaccepted diff | detected: exit 1, 5 accepted still matched, same mutation | detected: exit 1, 3 accepted still matched, same mutation |
| `qualify` result | exit 0, `ok: true` | exit 0, `ok: true` | exit 0, `ok: true` |

**Manifest digest after merging the pickers, fork, nav/settings, restored-history and
panels lanes (2027-01-02).** The macOS reference `tests/fx-parity/manifest.json` now
holds 61 cases / 178 checkpoints — the original 46 plus `G10`–`G12`, `T12`,
`T16-fork-pinning`, `T14-transcript-pageup-pagedown`, `T15-full-transcript`,
`G17`–`G20`, `T13-restored-tool-history`, `S10-question-freeform`,
`S11-question-batch` and `S12-approval-file-review` — so its SHA-256 is
`dd5eeca3ddefd7b4dc0a9f77785ed01c6d4707eef75649444a2225561aa99dcd` instead of
`40467968…` (46 cases, 105 checkpoints, the `5c00922` qualification's set).
`dev/parity/accepted.json` (`770bb9d7…`) is unchanged and still valid (F07's accepted
lines are untouched and the new cases pass exactly or with the normalizations recorded
in the manifest). The Linux manifests (`943ea5d0…` x86_64, `0e6aab0e…` aarch64) still
hold the original 46 cases and lack all fifteen newer cases until they are re-recorded
on the Linux hosts; packaged qualification needs a re-run against the 61-case sets
then, and the archives pinned to the earlier manifest are stale for qualification.

Fresh-install checks (scrubbed `env -i HOME=<work>/home TMPDIR=<work>/tmp
FX_HOME=<work>/fxhome PATH=/usr/bin:/bin`, workspace `<work>/workspace`, only
the extracted archive on any path, no `XSH_MODULE_PATH`): on all three targets
`xfx --version` prints `0.0.21` (exit 0); `xfx --help` exits 0 (58 lines,
lists `xfx [--profile NAME] tui [options]`); `xfx tui --help` exits 0; `xfx
status --json` exits 0 with `version: "0.0.21"`, `present: false`, `valid:
false`; bare `xfx tui` in a tmux pane with a `settings.json` in the scratch
FX_HOME paints the welcome header (`𝒇x v0.0.21 · Run /help for commands`,
statusline `full access · local-model · ?/256k · auto80%`, notice `Full
access enabled: fx permission checks disabled`).

The compare reports, qualify summary JSONs and logs for all three targets were
copied to `/Users/josh/repos/xfx/.work/tmp/xfx2-packaged-qual/final/`
(`compare-report-{darwin,x86_64,aarch64}.json`, `qualify-*.json`, `qualify-*.log`);
the macOS qualification's live work directory with its replay tapes stays at
`.work/tmp/xfx-qual/`. Threadripper keeps `~/repos/xfx/.work/tmp/packaged/`
with the archive, FX binary, checkout tree, `qualify-x86_64.json`,
`result-x86_64.json` and log (its extracted install and run scratch were
removed after the reports were copied); the ctrs container's `/opt/xfx/pkg`
scratch was removed, leaving the pre-existing container and `/opt/xfx/tree`
as found.

### Zero-diff status (XFX-2 ticket)

**Packaged zero-diff status (2027-01-03, branch `feat/xfx2-packaged-qual` at
`5c00922`):** each supported target — macOS arm64, Linux x86_64 and Linux
aarch64 — passes the packaged-release qualification from a fresh scratch
install: **46 cases = 45 exact PASS + 1 ACCEPTED (`F07-status-panel`);
105 checkpoints = 104 exact PASS + 1 accepted; 0 DIFF, 0 MISSING, 0 TIMEOUT,
0 ERROR; both compare negative controls detected; splits C01/C02/M06
identical; accepted-differences negative control detected.** The single
accepted case is `/status`'s three honest XFX lines (Auth `none`, Step limit
`2000`, Build `0.0.21`); on Linux x86_64 it additionally carries two accepted
Workspace-wrap lines from the recorded x86_64 capture normalization gap, not
an XFX difference. No other mismatch or missing case remains, and no FX value
is fabricated.

## Negative controls

Every qualification runs two kinds of negative controls and both must be
detected for exit 0.

**The compare's own controls** (`compare.ts --check` runs them on the frozen
reference baseline, also available as `--self-test`):

- `negate-cell` mutates one expected cell (G01 idle, line 0 col 1, `x` → `X`,
  updating its style run) and requires the comparator to report that exact
  cell as the first difference.
- `negate-permission` changes one expected permission outcome (S04's
  `approved.txt` created by the allowed shell call becomes an expected
  denial) and requires the effects comparison to flag `approved.txt` as
  unexpected.

Both were detected on all three targets: `mutated cell at line 0 col 1 (x ->
X) detected as the first differing cell` and `expected denial vs actual
approval detected: file created (2cf24dba5fb0…) but the FX reference did not
create it`.

**The accepted-differences control** (`qualify.ts`, after the full compare):
qualification copies the reference, mutates one non-accepted line of the
accepted case's expected checkpoint — the `/status` `Model` line
(`  Model             openai/gpt-5` → `  Model             openai/gpt-6`, line
12 col 31, a line that is not in `accepted.json`) — and runs
`compare.ts --check --only F07-status-panel` with the accepted manifest. On
all three targets the compare exited 1 with `F07-status-panel` `DIFF`: every
accepted diff still matched (3 on macOS/aarch64, 5 on x86_64), and the
mutated line was the only unaccepted diff, named with its checkpoint, line
and column plus both replay commands. This proves the accepted gate fails on
any change outside the manifest, including F07 lines other than the accepted
ones.

Without `--accepted` the same F07 checkpoint is reported `DIFF` (observed on
macOS during development: 45 PASS + 1 DIFF, exit 1), as before.

## Reproduce and replay

`dev/parity/qualify.ts` runs from a checkout of the qualified commit; the
archive is an input, so point `--archive` at the built `.tar.xz`.

macOS arm64 (checkout at `/Users/josh/repos/xfx`, or a worktree whose `.work`
is a symlink to the main checkout's `.work`, so the compare scratch realpath
stays `/Users/josh/repos/xfx/.work/tmp/xfx-qual/scratch`):

```sh
dev/parity/qualify.sh \
  --archive .work/tmp/xfx2-packaged-qual/out/xfx-darwin-arm64.tar.xz \
  --reference tests/fx-parity --fx ~/.local/bin/fx
```

Linux x86_64 (threadripper; the checkout, archive, FX binary and FX source
checkout live under `~/repos/xfx/.work/tmp/`; the explicit `--work` and
`--scratch` keep the scratch path in the wrap window):

```sh
cd "$HOME/repos/xfx/.work/tmp/packaged/tree"
"$HOME/.local/bin/bun" dev/parity/qualify.ts \
  --archive "$HOME/repos/xfx/.work/tmp/packaged/xfx-linux-x64.tar.xz" \
  --reference tests/fx-parity-linux-x86_64 \
  --fx "$HOME/repos/xfx/.work/tmp/packaged/fx" \
  --fx-source "$HOME/repos/xfx/.work/tmp/linux-capture/fx-source" \
  --work "$HOME/repos/xfx/.work/tmp/packaged/work" \
  --scratch "$HOME/repos/xfx/.work/tmp/packaged/scratch" \
  --report "$HOME/repos/xfx/.work/tmp/packaged/result-x86_64.json"
```

Linux aarch64 (the ctrs arm64 Ubuntu 26.04 container `xfx-linux-capture-arm64`,
which has no `xz` binary, so qualification extracts with python3's
`tarfile`/`lzma`; a fresh checkout on any arm64 Linux host works the same
way):

```sh
cd /opt/xfx/pkg/tree
/opt/bun/bun dev/parity/qualify.ts \
  --archive /opt/xfx/pkg/xfx-linux-arm64.tar.xz \
  --reference tests/fx-parity-linux-aarch64 \
  --fx /opt/fx/fx --fx-source /opt/fx-source \
  --report /opt/xfx/pkg/result-aarch64.json
```

On any failure the compare log (on stderr for `qualify.sh`) names the fixture,
the first differing checkpoint (or first unaccepted diff), the expected and
actual line, and both replay commands, e.g.:

```sh
python3 dev/parity/fxtape.py slice <xfx tape> <frame> -o .work/tmp/cut.fxtape
~/.local/bin/fx replay .work/tmp/cut.fxtape --cells
```

## Known gaps

- **F07 accepted values.** `F07-status-panel`'s `status` checkpoint accepts
  XFX's honest `/status` values on every target (Auth, Step limit, Build) and,
  on Linux x86_64 only, the two Workspace-wrap lines of the recorded capture
  normalization gap. There are no other differences and no faked FX values.
- **Workspace wrap window.** The `/status` Workspace value wraps at 80
  columns on `/` boundaries. The macOS and aarch64 references normalize to
  `<RUNS>/` and `<RUN_LEAF>/workspace` because their capture run-root's
  parent prefix fits the 80-column value and the run leaf wraps; the compare
  only reproduces that when the scratch path is 34–58 characters (so
  `<scratch>/runs/F07-status-panel/` is 56–80 characters). `qualify.ts`
  records `host.f07_workspace_wrap.canonical_wrap`; here the scratch real
  paths are `/Users/josh/repos/xfx/.work/tmp/xfx-qual/scratch` (48),
  `/home/josh/repos/xfx/.work/tmp/packaged/scratch` (47) and
  `/opt/xfx/pkg/tree/.work/tmp/xfx-qual/scratch` (44). A checkout whose
  `.work/tmp` real path is longer must pass `--scratch` inside the window
  (the threadripper checkout at `…/packaged/tree` is 71 characters with the
  default, outside it, hence the explicit `--work`/`--scratch`).
- **Split input timing.** The first macOS qualification attempt failed the
  M06 split check: the driver slept 10 ms between split pieces and each tmux
  client spawn adds ~8 ms, putting the gap at ~18 ms — near XFX's 25 ms
  lone-escape poll window, and over it under host load (`ESC` read as a lone
  Esc, `[Z` typed). `5c00922` removed the sleep (measured read gaps 7.1–12.1
  ms, max 12.1 over 74 gaps) and the final runs pass all chunks on all
  targets.
- **Second fresh macOS host.** `sentry` resolves (user `josh`, port 22) but
  ssh connections time out, so no second fresh-machine macOS run was made;
  `m1-max` was not used. The macOS qualification ran on this host from the
  shared checkout's worktree.
- **Fresh-install scope.** Outside the compare, the fresh-install checks
  exercise `--version`, `--help`, `tui --help`, `status --json` and bare
  `xfx tui` to the welcome header with a scratch `settings.json`. Full coding
  turns, cancellation, exit, restart, resume and the v1 session fixtures are
  exercised by the 46-case compare through the same extracted launcher
  (S02, T02/T03, T11, T05/T06/T09, F01–F06).
- **Archives are not committed.** `out/` is absent in this checkout; the
  archives were built into `.work/tmp/xfx2-packaged-qual/out/` and pinned by
  the digests above (xz block layout varies between rebuilds of the same
  tree). Publication of a release tag remains owner-gated.
- **Fixture hashes.** The reference manifest SHA-256 per target pins every
  case's `tape_sha256` and `expected_sha256`; the manifests and archives are
  the reproducible inputs recorded above.
- No `src/` change was needed; the packaged launcher, runtime and modules
  behaved as shipped.
- **Manifest digest since the pickers/theme/fork lane (2027-01-02).** The
  macOS reference `tests/fx-parity/manifest.json` gained the four cases
  `G10-picker-applies-model`, `G11-settings-toggle-persists`,
  `G12-theme-from-file` and `T12-fork-enter` (recorded from the same FX binary
  `dd461d7f…`; see [xfx2-fx-capture.md](xfx2-fx-capture.md)), and with the
  panels lane's three cases the manifest SHA-256 is now
  `b69d49c1fb085a6460e580297ea440f73cf1e3e5d432ee6ccfcfbd135954279c`
  (53 cases, 133 checkpoints) instead of `40467968…` (46 cases, 105
  checkpoints); the pickers lane's compare on this host had 49 exact PASS cases
  and the one `ACCEPTED` F07 case (122 checkpoints: 121 PASS + 1 accepted) and
  the panels subset passes on the merged tree.
  `dev/parity/accepted.json` (`770bb9d7…`) is unchanged and still valid
  because the four new cases pass exactly and F07's accepted lines are
  untouched. The Linux manifests (`tests/fx-parity-linux-x86_64`
  `943ea5d0…` and `tests/fx-parity-linux-aarch64` `0e6aab0e…`) still hold the
  original 46 cases and lack the new four until they are re-recorded on
  Linux; a packaged qualification re-run is needed then.
- **Manifest digest since the fork-detail lane (2027-01-03).** The macOS reference
  `tests/fx-parity/manifest.json` gained `T16-fork-pinning` (8 checkpoints,
  recorded from the same FX binary `dd461d7f…`; see
  [xfx2-fx-capture.md](xfx2-fx-capture.md)), so its SHA-256 is now
  `e5fd1449d874266b30260b9b6bbc01ed5fcf612200b920b54aeee2b69e94af5a`
  (51 cases, 130 checkpoints) instead of `3a15d1c1…` (50 cases, 122
  checkpoints); the case also opens and closes `/status` in the fork without a
  checkpoint (its Auth, Step limit and Build rows are F07's known differences,
  accepted only for F07). `dev/parity/accepted.json` (`770bb9d7…`) is unchanged
  and still valid because T16 passes exactly on the five checkpointed screens.
  The Linux manifests (`tests/fx-parity-linux-x86_64` `943ea5d0…` and
  `tests/fx-parity-linux-aarch64` `0e6aab0e…`) still hold the original 46 cases
  and lack T16 (and the pickers lane's four) until they are re-recorded on
  Linux.

- **Manifest digest since the nav/settings lane (2027-01-02).** The macOS
  reference `tests/fx-parity/manifest.json` gained the six cases
  `T14-transcript-pageup-pagedown`, `T15-full-transcript`,
  `G17-settings-prompt-history-off`, `G18-settings-message-background`,
  `G19-settings-sound-level` and `G20-settings-rex-session-names` (recorded
  from the same FX binary `dd461d7f…`, with the full transcript clock/date and
  duration normalizations added to the manifest), so its SHA-256 is now
  `07087bc9ab6d781aeff337a7c0f627971a39128ed768b576be902df736345b2f`
  (56 cases, 158 checkpoints) instead of `3a15d1c1…` (50 cases, 122
  checkpoints). `dev/parity/accepted.json` (`770bb9d7…`) is unchanged. The
  Linux manifests (`tests/fx-parity-linux-x86_64` `943ea5d0…` and
  `tests/fx-parity-linux-aarch64` `0e6aab0e…`) still hold the original 46
  cases and lack all ten cases added since (G10–G12, T12, T14, T15,
  G17–G20) until they are re-recorded on Linux by the coordinator; a packaged
  qualification re-run against the new manifest is needed then, so the
  archives pinned to the earlier manifest are stale for qualification.

- **Manifest digest after merging fork-detail and nav/settings (2027-01-02).** The macOS
  reference `tests/fx-parity/manifest.json` now holds both lane sets: the fork lane's
  `T16-fork-pinning` (8 checkpoints) and the nav/settings lane's six cases
  (`T14-transcript-pageup-pagedown`, `T15-full-transcript`,
  `G17-settings-prompt-history-off`, `G18-settings-message-background`,
  `G19-settings-sound-level`, `G20-settings-rex-session-names`; 36 checkpoints,
  with the full-transcript clock/date and duration normalizations), so its SHA-256 is
  `1d4e4779b2d97230f36bbeb1d98661bd45982006d5f3b76381fbfef4fc360669`
  (57 cases, 166 checkpoints) instead of `3a15d1c1…` (50 cases, 122 checkpoints).
  `dev/parity/accepted.json` (`770bb9d7…`) is unchanged. The Linux manifests
  (`tests/fx-parity-linux-x86_64` `943ea5d0…` and `tests/fx-parity-linux-aarch64`
  `0e6aab0e…`) still hold the original 46 cases and lack all eleven cases added since
  (G10–G12, T12, T16, T14, T15, G17–G20) until they are re-recorded on Linux by the
  coordinator; a packaged qualification re-run against the new manifest is needed
  then, so the archives pinned to the earlier manifest are stale for qualification.

- **Archive layout since the XD packaging lane (2027-01-02, branch
  `feat/xd-packaging`).** Release archives built from that branch carry
  `xd/` (the pinned XD module at xd `6dea363`, head `9079d89`:
  `xd/xd.xsh` + `xd/xd/*.xsh`) and `integrations/xd/src/`
  (`xd_delegate.xsh`, `xd_delegate_cmd.xsh`) beside the previous five top-level
  entries, and `xsht-config.ini` adds the `xd` module root; the file count is
  110 instead of 98. `qualify.ts` step 3 now requires that layout: `xd/` must
  match `conformance/x3/xd-modules.lock`, the adapter must match the repository,
  and `xsht-config.ini` must name `src`, `modules` and `xd`. The results table
  above records the earlier five-entry archives at `84ba89d` (46-case macOS
  manifest `40467968…`). A `qualify` run on a new-layout darwin-arm64 archive
  (`23260dd9…`, 110 files, built at `3da5b81`) at macOS manifest `3a15d1c1…`
  exited 0 `ok: true`: install ok (including `xd/` 7/7 and the adapter 2/2), all
  fresh-install checks ok, compare 50 cases = 49 PASS + 1 ACCEPTED (F07), 122
  checkpoints = 121 PASS + 1 accepted, both compare negative controls detected,
  splits C01/C02/M06 identical, accepted-differences negative control detected;
  see [roadmap.md](roadmap.md) (2027-01-02 packaged XD delegation entry).
  Archives built before this change do not satisfy the new install check and
  must be rebuilt; publication of a release tag stays owner-gated.

- **Manifest digest since the model controls lane (2027-01-03).** The macOS
  reference `tests/fx-parity/manifest.json` gained `G13-model-picker-effort-persist`,
  `G14-effort-command`, `G15-fast-mode-settings` and `G16-provider-catalog`
  (recorded from the same FX binary `dd461d7f…`; see
  [xfx2-fx-capture.md](xfx2-fx-capture.md)), merged with the fork-detail,
  nav/settings, restored-rows and panels lanes, so its SHA-256 is now
  `b73cd7ab399bcb533a3b62ff8fbbfd0e7b0489fbee9f84e4979bed175436bb21`
  (65 cases, 199 checkpoints; main's 61 cases / 178 checkpoints were
  `dd5eeca3…`). The compare subset of the four new cases plus
  `G05-settings-overlay`, `G06-model-picker`, `G10-picker-applies-model`,
  `M01`–`M06` and `G01-boot-idle-80x24` passes exact on this host
  (`--accepted dev/parity/accepted.json --wait-ms 30000`);
  `dev/parity/accepted.json` (`770bb9d7…`) is unchanged and still valid. The
  Linux manifests (`tests/fx-parity-linux-x86_64` `943ea5d0…` and
  `tests/fx-parity-linux-aarch64` `0e6aab0e…`) still hold the original 46
  cases and lack the four model-control cases too; they will be re-recorded
  on Linux later by the captain, and a packaged qualification re-run is
  needed after that.

- **Final merged manifest (2027-01-02, after the model controls lane).** With the pickers, fork, nav/settings, restored-history, panels and model-controls lanes merged, the macOS reference `tests/fx-parity/manifest.json` holds 65 cases / 199 checkpoints (SHA-256 `b73cd7ab399bcb533a3b62ff8fbbfd0e7b0489fbee9f84e4979bed175436bb21`): the original 46 plus G10–G12, T12, T16, T14, T15, G17–G20, T13, S10–S12 and G13–G16. The Linux reference sets (`tests/fx-parity-linux-x86_64/` sha256 `3a0a5e22305c6350…`, `tests/fx-parity-linux-aarch64/` sha256 `9ec25b5422cdbf21…`) were re-recorded on the Linux hosts (threadripper x86_64 and the ctrs arm64 container) for the same 65 cases and each passes `capture.ts --check` (65 cases / 199 checkpoints, 0 failed), so all three sets hold 65 cases / 199 checkpoints; `dev/parity/accepted.json` (`770bb9d7…`) is unchanged. Archives built before this manifest are stale for qualification: rebuild the three archives at the merged main and re-run `dev/parity/qualify.sh` on each target.
