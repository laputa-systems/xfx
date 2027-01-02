# Opt-in headless usr worker qualification

XFX can run as a headless ACP worker under the usr bridge contract without
changing usr's incumbent FX default. This note records the XFX-side surface
that is qualified, the usr-side opt-in adapter change that is still required,
and the qualification checks.

## Current X3 parity

The X3 closing set already runs the pinned usr supervisor and adapter
(`49d88f95` `tools/subagent-bridge/src/fx.ts`, `fx-acp-supervisor.ts`,
`fx-children.ts`, `fx-children-mcp.ts`) against `xfx acp` for 11 `usr-acp`
cases: worktree binding, read-only scope, identity, inclusive usage, child
MCP, termination receipts, tamper rejection, pin mismatch, denied child,
cancelled child and orphan checks. Those cases use the pinned usr settings
that expose `read_file` only, so XFX's tool manifest stays exact.

## What a real opt-in worker adds

XFX now exposes write, edit and shell tools as an explicit settings list.
Both `xfx ask` and `xfx acp` read `tools` from `settings.json`; when the key is
absent they use `["read_file"]` only. A worker profile written by an opt-in
usr adapter should include:

```json
{
  "tools": ["read_file", "write_file", "edit_file", "shell"],
  "permission": {
    "*": "deny",
    "read": "allow",
    "edit": "allow",
    "bash": "ask",
    "shell": "ask",
    "terminal": "ask",
    "subagent": "deny",
    "toolbox": "deny",
    "web_fetch": "deny",
    "web_search": "deny"
  }
}
```

Read-only scouts keep `"tools": ["read_file"]` and deny `edit`, `shell`, `bash`
and `terminal`. XFX refuses `..`, absolute or NUL paths for read/write/edit,
bounds shell command and output, and asks the ACP client for every `shell`
action=run call. The permission request carries `toolCall.name = "shell"`,
`kind = "execute"` and `rawInput = {"action":"run","command":"..."}`, the
shape the usr `shell_guard` consumes and answers with `allow_once` or
`reject_once` (with a reason). `allow_once` executes; `reject_once` returns a
structured `tool_permission_denied` error to the model without running the
command. `edit` uses `allow`/`deny`/`ask` resolution on the call's relative
path; `read_file` keeps the existing path rules.

XFX implements the ACP server contract the usr `fx_acp_supervisor.xsh` uses:
`initialize` returns `agentInfo.version = "0.0.21"` and `protocolVersion = 1`;
`session/new` and `session/resume` return the 32-hex native session id and
`configOptions` (`provider`, `model`, `effort`, `mode`); `session/prompt`
streams `agent_message_chunk` and `tool_call`/`tool_call_update`; per-session
modes are `ask` and `deny`; `/bin/bash` is preferred for shell when available,
else `/bin/sh`; and EOF or a signal removes the control directory and settles
active sessions.

Resume after a hard kill: if the previous `xfx acp` process was killed while a
turn was pending (a trailing `turn_pending` or `effect_pending` journal record
with no commit or abort), `session/resume` for that session id succeeds on the
same session with the same settings. XFX appends one `turn_interrupted` record
carrying the abandoned turn and its uncommitted messages, resumes deterministically
from the last committed prefix and never replays the interrupted provider request
or tool effect. A following `session/prompt` starts a fresh turn with the
committed history only, and `xfx observe --json` reports the abandoned turn's
entries with `committed: false` plus a `lifecycle` entry
`{kind: "interrupted", turn_id, detail}` (legacy `provenance`). Clients do not
need to start a new session or a new turn on resume; the explicit cancel path
keeps its own abort behavior. The headless CLI `xfx ask --resume` keeps its
frozen X3 contract of refusing a pending journal without writing or sending
anything (`turn:unknown-effect-no-replay`, exit 1), so only the ACP/TUI
interactive resume path recovers. `tests/acp-resume.xsh` exercises this over
stdio with a session seeded from hard-kill pending records.

Cancelling a running shell tool: `session/cancel` (or SIGHUP/SIGINT/SIGQUIT/SIGTERM)
writes the session cancel file, and a shell command still running is terminated
with its whole process group within a few tens of milliseconds: the shell tool
polls the cancel file and the turn deadline while reading its duplex pipes and
calls `cancel(signal: "TERM", kill_after: 2s)` on the child group. The turn then
stops with `stopReason: "cancelled"`, no descendant survives and a later write
scheduled by the cancelled command does not happen. `tests/worker.xsh`
(`worker_acp_cancel_kills_running_shell`) and `tests/tools.xsh`
(`shell_cancel_kills_the_running_process_tree`) cover it. In-flight MCP child
calls: the XMCP client notices a server notification (progress or log) while
a call waits and the listener ends the call with `notifications/cancelled`
when the session cancel file exists, so the tool result reports
`reason: "cancelled"`; a silent server stays bounded by the XMCP client
quiet/longest limits (5 s idle, 60 s total) and a cancel stops the turn at the
next boundary.

## usr-side opt-in change (not yet landed in usr)

The current usr `fx_worker.xsh` always pins the FX binary and digest, launches
`fx acp`, writes no `tools` list and requires FX's `hook trust` approval. An
opt-in XFX worker needs a small, separately reviewed usr adapter change:

1. Add an `xfx-worker` runtime route (off by default) with its own binary path
   and per-target digest pin for a published XFX Buildlib artifact, and select
   it only when `xfx-worker` is enabled; FX remains the default and fallback.
2. Launch the XFX ACP process with the same supervisor envelope as FX
   (`FX_HOME` scratch profile, `USR_SCOPED_WORKER=1`, sanitized PATH,
   `TMPDIR`), but skip the FX-only `hook trust` step and FX's binary digest
   check; compare against the XFX pin and `agentInfo.version` instead.
3. Write the `tools` list shown above for writer assignments and the
   read-only list for scouts, alongside the existing permission map and
   provider/model/effort pins. Keep session/new configOptions checked by the
   existing supervisor.
4. Keep admitted sessions resumable per token and preserve usr's existing
   receipts, orphan checks and rollback to FX (`fx-worker` on) or Pi.

No usr source change is included here; this is the consumer-side proposal to
coordinate after XFX's headless worker contract is independently reviewed.

## Qualification evidence expected before opt-in

- The frozen X3 usr-acp cases remain native (100/100 cumulative).
- XFX ACP server tests cover initialize/session/new/resume/prompt/cancel,
  permission allow/reject, tool updates, malformed input, EOF reaping,
  concurrent sessions, bounded input and request deadline.
- `tests/worker.xsh` is the headless writer fixture: it spawns `xfx acp` over
  pipes with a loopback provider and the writer `tools`/permission settings
  above, drives `initialize`, `session/new` (mode `ask`), and two prompts.
  The first gets `write_file` and `shell` calls: the edit runs and rewrites
  `note.txt`; the shell call raises `session/request_permission` with
  `toolCall.name = "shell"`, `kind = "execute"`, `rawInput = {"action":"run",
  "command":"printf shell-ok > shell.txt"}` and options `allow_once`/
  `reject_once`; allow executes and writes the file; the final reply and usage
  settle as `end_turn`. The second prompt's shell `reject_once` creates no
  file and returns `tool_permission_denied` to the model. The session log has
  one `turn_committed` turn.
- `tests/tools.xsh` and `tests/continuation-driver.xsh` cover the tool and
  boundary unit paths. The usr-side opt-in adapter change below remains the
  next qualification slice; the writer tools and ACP metadata are on `main`
  at `2ac61af`/`7eb48b3`.

## Distribution artifact

XFX ships as a relocatable, per-target archive built from a commit with the
pinned XSH runtime, the pinned XMCP module closure, the pinned XD module and the
XD delegation adapter:

```
PATH="$HOME/.local/share/zig/current/bin:$PATH" \
XSH_MODULE_PATH="$PWD/.work/tmp/x3-modules-cache/..." \
TMPDIR="$PWD/.work/tmp" \
  .work/tmp/xsh/target/debug/xsh dev/artifact.xsh -- "$PWD" darwin-arm64 \
  .work/tmp/xsh-release-12ec751eb459b63b7dc98f3336f4f07507a530ba-aarch64-apple-darwin \
  out/xfx-darwin-arm64.tar.xz
```

Targets are `darwin-arm64`, `linux-arm64` and `linux-x64` (the runtime lock's
`aarch64-apple-darwin`, `aarch64-unknown-linux-musl` and
`x86_64-unknown-linux-musl` rows). The builder verifies the runtime digest and
size against `bootstrap/buildlib-tasks.lock`, verifies every extracted XMCP
module row against the lock, verifies every frozen file under
`conformance/x3/xd-modules/` against `conformance/x3/xd-modules.lock` (xd
`6dea36325e2a48eeb7b61d3da17a78c27a9d8a07`, head `9079d89`; per-file sha256, no
extra or missing file), and refuses a pre-existing output. The archive contains
`bin/xsh` (the pinned runtime), `src/`, `modules/` (the pinned XMCP closure),
`xd/` (the pinned XD module: `xd/xd/{delegate,gate,model,observe,runtime,state}.xsh`
and the `xd/xd.xsh` receipt CLI, module path root `xd`), `integrations/xd/src/`
(`xd_delegate.xsh`, `xd_delegate_cmd.xsh`), `xsht-config.ini` (`module_path = src`,
`modules`, `xd`) and an `xfx` launcher (compiled by `dev/launcher.c`) that
`execv`s `bin/xsh` with the right entry; `zig` must be on `PATH` (here
`~/.local/share/zig/current/bin`). `docs/xd-delegation.md` describes the
packaged adapter resolution and the refresh procedure for the pinned XD module.
`archive.create` writes a
tar with sorted entries and no timestamps or owners, but the xz stream's block
layout can differ between builds of the same tree and runtime (observed sizes
differing by a few KiB), so pin the recorded sizes and SHA-256 below.

Verification on a built archive: extract it to any directory and run
`env -i HOME=<dir> TMPDIR=<dir> PATH=/usr/bin:/bin <dir>/xfx --version` (prints
`0.0.21`) and `<dir>/xfx -h`. Both pass on the darwin-arm64 artifact despite
no `XSH_MODULE_PATH` in the environment, proving relocation and the complete
module closure. With `XFX_XD_STORE=<store>` set, `integrations/xd/tests/packaged.xsh --
<archive>` drives scoped children through the extracted install's own adapter,
`xd/` module and `bin/xsh` (no repository on the module path). The archives of
`main` at this revision, built by `dev/artifact.xsh` from the pinned runtimes,
XMCP closure and XD module:

| Target | Bytes | SHA-256 |
| --- | --- | --- |
| darwin-arm64 | 8,001,164 | `bcbea1688ee99967dc78e54f806f836b62cd86cb9479741ae35ea3b59fd0ee33` |
| linux-arm64 | 8,934,716 | `fe4bda786cb986c974f7f0331b918a95b374bb5eeb3a716467735747ca932d88` |
| linux-x64 | 10,602,160 | `b8e4f51c149835538b219ef86ba4a5cf10469e5008fd0f937aef175cb943c1a7` |

The table above is the main at `bee4eb19f7569bf8acac2309245379eaba9d4a68` (common XSH pin `52c07fac`; includes session observation, the X6 subscription route with its credential/broker/JWKS/entitlement slices and the ACP hard-kill resume fix plus the independent-review follow-up: broker key scrub from child environments, typed provider stops in CLI/ACP, streaming broker relay, account-bound entitlement cache, fail-closed Responses decoder) built with `dev/artifact.xsh`; the relocated darwin-arm64 archive prints `0.0.21`. The table was rebuilt at `bee4eb1` (after X4 hooks, the Code Mode toolbox, shell cancellation and the `xfx mcp call` shell bridge) on 2026-12-26.
Earlier archives: `c56bf126057508af6ba7ef584d0602077ff72c2a` was 7,986,756 B `498fd566…`, 8,920,232 B `64e396cc…`, 10,587,672 B `ff209171…` (usr's current `xfx-worker` pilot pin); `e81fe44` was `85deef8f…` (7,975,660 B), `1cf13311…` (8,909,028 B) and `282b14ca…` (10,576,488 B); the `93f6b993` pin produced `2dd1b7d9…`, `0e8903c7…` and `978a5c5f…`; all are superseded except c56bf12 for the pin until usr bumps. usr's
`tools/sync/xfx.pin.json` moves from `c56bf12` to `bee4eb1` with these digests when its `xfx-worker` lane bumps; release tag publication stays owner-gated. Earlier `cca82b1` archives were `fec9fc02…`/`10f04c58…`/`1e3daf7d…`, and `2ba4cf6` archives were `9c5666d4…`/`9b6bfa84…`/`3678ac69…`.

`52c07fac`; includes session observation, the X6 subscription route with its
credential/broker slice and the ACP hard-kill resume fix) built with
`dev/artifact.xsh`; the relocated darwin-arm64 archive prints `0.0.21` and its
`xfx subscription --help` mentions the subscription commands. usr's
`tools/sync/xfx.pin.json` pinned `c56bf12` for the pilot.

Building the darwin-arm64 archive twice from the same tree and runtime gives
the same digest. The usr pin proposal uses the archive's SHA-256 and size as
the per-target pin; native Linux execution of the archives remains open.



## Artifacts at main `da66e46` (2026-12-26, post-closing-set, launcher fix)

| Target | Bytes | SHA-256 |
| --- | --- | --- |
| darwin-arm64 | 8,006,084 | `c613e9c8d21487d82d1fff7a2a98ac92d58faecf1de740bd58bcf4fbdd783317` |
| linux-arm64 | 8,939,684 | `89d9e14ab792f70f9d0b3f77ffb463bfe8958ad452e18a8f2b5a44c89595258d` |
| linux-x64 | 10,607,112 | `128cba4a4d025d6e844b3176189bde27eeec2b60dcbfc43c91279ac3e43a9598` |

Tree `da66e46f30e91e9000fe657b854e76d756829362` (common XSH pin `52c07fac`; includes `xfx settings generate`, `prefix_hash` on usage rows, `xfx status`/`doctor`, the entry split and the builtin-only launcher; the previously built `ee02ed7` archives with the `dirname` launcher are superseded and should not be pinned).

The release launcher now resolves its directory with shell builtins only, so the extracted archive runs under a stub-only PATH with `fx`, `pi`, `codex` and coreutils absent. Verified transcript (`env -i PATH=<empty stub dir> HOME=<scratch>` against the darwin-arm64 archive):

```
--- command -v under stub PATH:
fx: not found
pi: not found
codex: not found
--- xfx --version:
0.0.21
rc=0
--- xfx status --json:
{"auth":"none","connection_ok":true,...,"version":"0.0.21"}
rc=0
--- xfx observe --json --session aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:
{"entries":[...],"schema":"session.observe/v1","version":1,...}
rc=0
```

Release tag `release-da66e46f30e91e9000fe657b854e76d756829362` with assets `xfx-darwin-arm64.tar.xz`, `xfx-linux-arm64.tar.xz`, `xfx-linux-x64.tar.xz` (and `.sha256` files) is the proposed pin target; publication stays owner-gated.


## Artifacts at main `924c826` (compiled dispatcher launcher; supersedes `da66e46`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,008,852 | `9a5881a1784818099d966222890b8f1bb211fa65ea1a5db084546a9bcf9459f5` |
| linux-arm64 | 8,954,892 | `0ab23af4b41b02f0bc318325f8468280066f13f513882b3a1c9494e580f4285d` |
| linux-x64 | 10,619,536 | `174adb4c54b2f55188ffc3a82a612bb9f5e5ff9d958421cc20b899b239448f54` |

Built from `22e8b12` (`924c826` adds only `docs/bench-xfx-overhead.md`). The archive `xfx` is now a small compiled dispatcher (`dev/launcher.c` → `aarch64-macos`/`aarch64-linux-musl`/`x86_64-linux-musl` via the pinned zig in `dev/artifact.xsh`, 50,576 B on darwin) that picks the entry script and `execv`s `bin/xsh` directly: no shell, no second xsh process. Verified under `env -i PATH=<empty stub dir>` on darwin-arm64: `xfx --version` → `0.0.21`, `xfx status --json` → profile view, `xfx settings --help` → usage, all rc 0, with `fx`/`pi`/`codex` absent. Savings vs the xsh-router launcher: `--version` 33.3 → 27.1 ms CPU, `ask1` 76.3 → 71.0 ms (alternating A/B, 7 pairs). Layout is otherwise unchanged (`bin/xsh`, `src/`, `modules/`, `xsht-config.ini`, `xfx`). Also fixed here: `xfx settings --help` now prints usage through the router (was empty).

## Artifacts at `f19b5de` (includes the `xfx mcp call` large-reply fix; supersedes `22e8b12`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,009,116 | `0448bfeb19327ec3feef7d23b3a2377551009255d244f9f7e3c8b529714aa8af` |
| linux-arm64 | 8,955,156 | `e2f6f8493206f9fd716616e532cf23c4bf08ea9b54d0338387ce1bd7e5cd9965` |
| linux-x64 | 10,619,816 | `963f0d06642340adead79e5068c6567b78fe401b986e109db6d0ca4a0e438d97` |

Built with `dev/artifact.xsh` from `f19b5de` (FX-16 `xfx mcp call` bridge fix; the hook-event change `56c34ce` landed after and is not in these archives). Relocated darwin archive under `env -i PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`, `xfx -h` prints usage, `xfx status --json` answers (no fx/pi/codex found). Proposed tag `release-f19b5de…`; publication is owner-gated.

## Artifacts at `d88a92e` (combined head for the usr pin: `xfx mcp call` large-reply fix + hook events + `additionalContext`; supersedes `f19b5de` and `22e8b12`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,010,236 | `61e2aa9e5d1eb5ee91668ad73fcd60cecdbe0c393d473229b9869f0f1bca9dfd` |
| linux-arm64 | 8,956,296 | `3bcce0523369af63d2749c1b04e3334c8c879f0f185f1d35c365b0d999a404f9` |
| linux-x64 | 10,620,960 | `ae1055e916c35ea1db2989692d2bbc09fb8a2e0b09a58d4d9ba082618228384a` |

Built with `dev/artifact.xsh` from main `d88a92e` (`f19b5de` bridge fix, `56c34ce` hook events, `d88a92e` `additionalContext`). Relocated darwin archive under `env -i PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`, `xfx -h` prints usage, `fx`/`pi`/`codex` are not found. Proposed tag `release-d88a92e…`; publication is owner-gated.

## Artifacts at `39e4096` (crypto migration + common XSH pin `7ba9a9736`; supersedes `d88a92e`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,090,484 | `54bdf63a2e513c2f847726f8ce155c79c464d55f7fdcde8b09b462907a5cdce2` |
| linux-arm64 | 8,812,800 | `9b7c3ba44583ef05a5b8f9d36f257659a13680c5bffd22ecf9a4f4ad860b1e0f` |
| linux-x64 | 10,378,084 | `0ea12fe528125318c14b8d39928261a45132de3581cdcc8fe1c22f9c28e525e7` |

Built with `dev/artifact.xsh` from main `39e4096` with the XSH runtime `release-7ba9a9736234a99d5fa9aa6fc1cff44a65c119bd` (`7ba9a9736` carries the Graviola crypto wrappers from #1705 and the macOS prepared-cache changes). Relocated darwin archive under `env -i PATH=<empty stub dir>`: `xfx --version` prints `0.0.21`, `xfx status --json` runs with no `fx`/`pi`/`codex` on PATH. The archives are smaller than the `d88a92e` set because `src/subscription/rs256.xsh` dropped its pure-XSH big-integer code (355 → 118 lines). Release tag publication stays owner-gated.

## Artifacts at `c165696` (common XSH pin `12ec751eb`; supersedes `39e4096`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,094,752 | `53ac0854bb974760fba9e972de06261fbe64e9d1189221379da52c23bf832b68` |
| linux-arm64 | 8,815,464 | `544c325e5a14fac3260ed69eb345877f0af00404d70190ef75040f0f27dafd4e` |
| linux-x64 | 10,382,048 | `4f0e7af86f939b9280b93212ac6f60ef92471abf5085f3c527c1e078de92cbaa` |

Built with `dev/artifact.xsh` from main `c165696` with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` (contains #1736 dense all-null optional-list fix, #1734 set-associative accepted cache, #1735, #1731, and the #1705/#1706/#1707 crypto wrapper ancestors). The archives carry 702f780 (ACP profile-home context composition, CX-02), 94647cf (PI-05 `subagent` tool), a70232d (PI-12 Stop-hook `usage` + goal mapping), 73ff183 (xd driver fixture `step.config_of`) and c165696 (pin bump). Relocated darwin archive under `env -i HOME=<dir> PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`, `xfx -h` prints usage, `xfx status --json` works with no `XSH_MODULE_PATH`. Archives are rebuilt per target from the same tree; xz block layout can differ between builds, so take the sizes and SHA-256 above as the pinned set.

## Artifacts at `6e86745` (PI-12 fixes on the `12ec751eb` runtime; supersedes `c165696`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,095,076 | `f2fc5389cdcdd649b0193727130d848e279d6aa8fff4a4e77573dd5a0eed8884` |
| linux-arm64 | 8,815,852 | `9e2ad430cc9f94ea913b8207c0be1d956d78cf327ceb486c07bb7e014d0e1cdf` |
| linux-x64 | 10,382,408 | `c4320dd0acd880236fa21e56090d321de2bbdbd0567ed3955bd64851b9087e8f` |

Built with `dev/artifact.xsh` from main `6e86745` with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` and the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a` (release `release-49899bf…-modules`, from `laputa-systems/xmcp#24` merged at `49899bf`). Contents on top of the `c165696` archives: `e594696` (saved-session Stop-hook re-asks journal `effect_pending` before the next `turn_pending`; ACP sessions start profile `mcp.json` children alongside client-supplied `mcpServers`) and `6e86745` (XMCP client accepts servers announcing the older `2025-06-18` revision, restated as the new modules archive). Relocated darwin archive under `env -i HOME=<dir> PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`, `xfx --help` prints usage, and the bundled `modules/mcp/legacy.xsh` / `modules/mcp/client.xsh` digests match the lock rows.

## Artifacts at `4b47241` (TUI `--resume` parity + Linux runner docs on the `12ec751eb` runtime; supersedes `6e86745`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,095,692 | `55a03eb8f860242a3dda5204d5160d4ad8d615517eb6e2b605e6181c69d97a5c` |
| linux-arm64 | 8,816,448 | `0cb67dbece5df65041d48eb74cf9dca08848cc9ca5934d47fabb3cae41efef1e` |
| linux-x64 | 10,383,044 | `2ba908bbdfda942ec12e82781e5f516496a0ab2389301a1ee3addeed82136c1b` |

Built with `dev/artifact.xsh` from main `4b47241` with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` and the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`. Source changes over the `6e86745` archives: `4b47241` (`xfx tui --resume <id>` continues a committed session in the same workspace; `store.committed` sums committed usage; `tui --help` lists `--resume`); the other commits above `6e86745` are docs/tests only (`b24a4f3` TUI qualification, `8d30f00`/`a938e97` Linux runner). Relocated darwin archive under `env -i HOME=<dir> PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`, `xfx tui --help` prints usage, bundled `modules/mcp/client.xsh` matches the lock row. The table is the exact file set in `out/`: xz block layout varies between builds of the same tree (a first build of the two Linux targets gave 8,816,460 `6c9b8c71…` and 10,383,152 `c21d8ba6…`), so pin these digests, not rebuilds.

## Artifacts at `695c8c0` (src `e4a465b`: TUI compaction + session navigation + live-qual lane + Linux x64 runner; on the `12ec751eb` runtime; supersedes `4b47241`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,100,588 | `2dfe600090e8662777723d1b731fbe4ae72b437685e1d2b108bb5c881eb46586` |
| linux-arm64 | 8,821,428 | `e11e1f814e00b703177c0c7f67793030935126cefa4d00437d57250c58b35cbd` |
| linux-x64 | 10,387,976 | `2d20df323f537fde3e6c4884c510bef4050e9c2c4a047caa9aa1217d9892114b` |

Built with `dev/artifact.xsh` from main `695c8c0` (src tree `e4a465b`) with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` and the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`. The files in `out/` are this set (the earlier `4b47241`/`6dc10ba` files were replaced). Verified: `xz -t` and extraction ok, 76 files each, bundled `modules/mcp/client.xsh` `8fecb5d9…` and `modules/mcp/legacy.xsh` `07dbf7e4…` match `bootstrap/buildlib-tasks.lock`; relocated darwin smoke under `env -i HOME=<dir> PATH=/usr/bin:/bin`: `xfx --version` → `0.0.21`, `xfx tui --help` lists `tui commands: /sessions lists committed sessions in this workspace; /resume <number|id> switches; /new starts a fresh session.` and `--resume ID`. As before, xz block layout differs between rebuilds of the same tree, so pin these exact digests and files.

## Artifacts at `3f5ef74` (automatic threshold compaction across TUI, ask and ACP; on the `12ec751eb` runtime; supersedes `695c8c0`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,102,908 | `065b19d6c06591e8d483868e0db42d078bd1ea737126134bd348c5fcd684b1b6` |
| linux-arm64 | 8,823,716 | `b50f5d6e8d14e556829f243fba1efd993d3aa1b055161dc96c75a3078b913a0f` |
| linux-x64 | 10,390,292 | `1b8dca2154721e2672ed5ad86654a58fa00e950f434326554448770bea06556c` |

Built with `dev/artifact.xsh` from main `3f5ef74` with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` and the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`; the files in `out/` are this set. Verified: `xz -t` and extraction ok, 76 files each, bundled `modules/mcp/client.xsh` `8fecb5d9…` and `modules/mcp/legacy.xsh` `07dbf7e4…` match `bootstrap/buildlib-tasks.lock`; relocated darwin smoke under `env -i HOME=<dir> PATH=/usr/bin:/bin`: `xfx --version` → `0.0.21`, `xfx tui --help` lists `tui commands: …` and `--resume ID`. Pin these exact files and digests (xz layout differs between rebuilds of the same tree).

## Artifacts at `be6d598` (segmented session journals + automatic compaction; on the `12ec751eb` runtime; supersedes `3f5ef74`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,104,508 | `1dcda6bf8fc5b6e28ed401abb50c1d72dee59de2bb573c71ee9fa04592bf90b4` |
| linux-arm64 | 8,825,404 | `a483352dc7f56f6d8f7f3a61a03ff66b7994dac8f8207e5366c88bd43a710c08` |
| linux-x64 | 10,391,968 | `b290de091a114a154fb8c6d9c43041fc65eefdf94ed6e80aec29d8c9296ea569` |

Built with `dev/artifact.xsh` from main `be6d598` (src tree `71b19ef`; `be6d598` changes only a test) with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba` and the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`; the files in `out/` are this set (a rebuild at `be6d598` reproduced these digests byte-for-byte). Verified: `xz -t` and extraction ok, 76 files each, bundled `modules/mcp/client.xsh` `8fecb5d9…` and `modules/mcp/legacy.xsh` `07dbf7e4…` match `bootstrap/buildlib-tasks.lock`; relocated darwin smoke `xfx --version` → `0.0.21`, `xfx tui --help` lists `tui commands:`. Archives contain `bin/`, `modules/`, `src/`, `xfx` and `xsht-config.ini` (no tests, no revision manifest).

## Artifacts at branch `feat/xd-packaging` (XD module and adapter in the archive; supersedes `be6d598`)

| Target | Bytes | SHA-256 |
| --- | ---: | --- |
| darwin-arm64 | 8,217,640 | `307a057221ac80217db3cce2547f6a3cfd9e516adf610c9b27dd9a3cddd5c7d2` |
| linux-arm64 | 8,939,300 | `3c13f8231098c7c16687caa425752d1eb43b88765b1d15dbaa7160a24ebfdda8` |
| linux-x64 | 10,505,844 | `e409bed5563af91f3940b13c3a6ee2db218ac53995c90db378ca9cd24239def2` |

Built with `dev/artifact.xsh` from branch `feat/xd-packaging` at `2c76969` (on main `2f84c7f`) with the XSH runtime `release-12ec751eb459b63b7dc98f3336f4f07507a530ba`, the XMCP modules archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a` and the pinned XD module (`conformance/x3/xd-modules/`, xd `6dea36325e2a48eeb7b61d3da17a78c27a9d8a07`, head `9079d89`). Each archive has 110 files (supersedes the 98-file `be6d598` set): `bin/xsh`, `src/` (84 files), `modules/` (14 XMCP files), `xd/` (`xd/xd.xsh` and `xd/xd/{delegate,gate,model,observe,runtime,state}.xsh`), `integrations/xd/src/{xd_delegate.xsh,xd_delegate_cmd.xsh}`, `xsht-config.ini` (`module_path = src`, `modules`, `xd`) and `xfx`. Verified: extraction ok; 7/7 `xd/` files match `conformance/x3/xd-modules.lock`, the adapter matches `integrations/xd/src/`, 14/14 XMCP files match `bootstrap/buildlib-tasks.lock`; relocated darwin smoke under `env -i HOME=<dir> TMPDIR=<dir> PATH=/usr/bin:/bin`: `xfx --version` prints `0.0.21`; `integrations/xd/tests/packaged.xsh` drives 10/10 `PACKAGED ... ok` scenarios from a fresh extract with `XFX_XD_STORE` set and no `XSH_MODULE_PATH` (worker argv resolves inside the install). `dev/parity/qualify.sh` on the darwin archive: see `docs/xfx2-packaged-qualification.md`. On Linux xz block layout can still differ between rebuilds of the same tree, so pin these exact digests and files. `dev/parity/qualify.sh` passed (exit 0, `ok: true`) on the `3da5b81` darwin-arm64 archive `23260dd9…` (macOS manifest `3a15d1c1…`: 50 cases = 49 PASS + 1 ACCEPTED (F07), 122 checkpoints = 121 PASS + 1 accepted, both compare negative controls detected, splits C01/C02/M06 identical, accepted-differences negative control detected); the `2c76969` darwin-arm64 archive `307a0572…` differs only in the fail-closed packaged-marker probe of `src/session/child_process.xsh` and passed the packaged witness 10/10 and `qualify` install/fresh checks while its full TUI compare awaited a quiet host. Release tag publication stays owner-gated.
