# XFX worker overhead benchmark against FX

`dev/bench.py` measures the worker CPU and peak memory of XFX against the incumbent FX for the same scripted loopback workload, interleaved pair by pair, so the comparison does not depend on host load. Each process is reaped with `os.wait4`, so the reported CPU is that process's own user+system time from its rusage and the reported memory is its peak RSS (KiB).

## Design

- **Provider**: one scripted Chat Completions loopback server (Python `ThreadingHTTPServer`) per run. Every scenario scripts its exact replies (`text`, `read`, `shell` tool calls) and both workers point at it through a temporary profile (`FX_HOME/settings.json`) with `auth: none`. No network, no credentials, no live provider.
- **Pairing**: for each pair the worker order alternates (`fx`, `xfx`, then `xfx`, `fx`), after one warm-up run of each worker so first-run file and prepared-cache stores are excluded. Reported ratios are per-pair ratios (`xfx`/`fx`), with the median of pairs; the JSON also keeps every pair ratio.
- **Scenarios** (`--scenarios`, default all):
  - `version`: `--version` (fixed interpreter and program-load cost, no provider call).
  - `ask1`: `ask --no-save --json -- "say hello"` (one scripted text reply).
  - `ask-tool1`: one `read_file` tool call and the follow-up text reply.
  - `ask-shell1`: one `shell` tool call and the follow-up text reply.
  - `ask-shell3`: three `shell` tool calls and the follow-up text reply (per-tool marginal cost).
- **Attribution** (`--attribution`): in one prepare home, times `xsh --startup`, XFX `--version` with the prepared cache off and on (default and explicit directory), FX `--version`, and reads the `XSH_PREPARED_CACHE_RECEIPT` of a warm `--version` run (entry lookup/store/proof and the decode/structure/proof/full phase nanoseconds).

## Usage

```
python3 dev/bench.py "$PWD" --pairs 5 --attribution --json report.json
python3 dev/bench.py "$PWD" --pairs 5 --json report.json --runtime /abs/xsh-release-<sha>-aarch64-apple-darwin \
  --fx ~/.local/bin/fx --modules <path> [--scenarios version,ask1]
```

`--runtime`, `--fx` and `--modules` default to the pinned release runtime and module cache under `.work/tmp` and `~/.local/bin/fx`.

## Baseline, xfx main `7f8ef0cbafef616164b7c480ceba92d5733b2e2f`, darwin arm64, pinned XSH release `52c07fac`

Host load average was 83-96 during the recording run, so wall times are omitted here; CPU and peak RSS are load-independent. Two pairs per scenario (`--pairs 2`; the harness default is 5).

| Scenario | FX CPU (ms) | XFX CPU (ms) | CPU ratio | FX peak RSS (KiB) | XFX peak RSS (KiB) | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `version` | 6.5 | 119.4 | 19.1x | 3,024 | 62,536 | 20.7x |
| `ask1` | 11.2 | 128.3 | 11.4x | 7,632 | 65,784 | 8.6x |
| `ask-tool1` | 14.1 | 135.5 | 9.6x | 8,664 | 65,528 | 7.6x |
| `ask-shell1` | 12.8 | 134.6 | 10.5x | 8,736 | 65,600 | 7.5x |
| `ask-shell3` | 16.9 | 134.8 | 8.2x | 8,984 | 66,328 | 7.4x |

Attribution on the same host (`xsh` release `52c07fac`):

| Measurement | CPU (ms) | Peak RSS (KiB) |
| --- | ---: | ---: |
| `xsh --startup` | 9.8 | 9,140 |
| `xsh` trivial script | 8.5 | 5,664 |
| program importing only `config.identity` (595 lines) | 21.3 | 19,440 |
| XFX `--version`, prepared cache on (hit) | 116.0 | 62,536 |
| XFX `--version`, `XSH_PREPARED_CACHE=off` | 542.4 | 150,144 |
| FX `--version` | 6.5 | 3,024 |

The warm receipt shows `entry.lookup=hit`, `entry.proof=none`, and `full` verification every hit: XSH binds prepared proofs to an executable digest only on Linux, so on macOS every warm hit re-runs the full verifier over the program image. For XFX's 10,177-line, 37-module entry program that is the dominant term (~80 ms CPU and ~44 MiB RSS above the interpreter baseline, about 4.4 KiB of RSS per source line).

## What this bounds

- **Fixed per-process cost (XFX)**: interpreter baseline (~10 ms CPU, ~6-9 MiB) plus prepared-image decode and full verification of the whole entry closure (~80 ms CPU, ~44 MiB for the current program).
- **Per-turn and per-tool marginal cost (XFX)**: `ask-tool1` vs `ask1` adds ~7 ms CPU and no measurable RSS; `ask-shell1` adds ~6 ms; the third shell call adds nothing measurable. Provider transport, checkpointing and tool children are not the bottleneck at one turn; they are bounded by the per-process cost in short sessions.
- **FX**: 3-9 MiB RSS and 6.5-17 ms CPU for the same scenarios, mostly one process.
- **Gating floor**: a 1.5x target against FX `ask1` (11.2 ms, 7,632 KiB) allows XFX ~17 ms CPU and ~11.4 MiB RSS. An empty XSH process already costs ~10 ms and ~6-9 MiB, and a 595-line program 21 ms and 19 MiB, so reaching 1.5x requires XSH-side reductions (proof reuse or a cheaper verifier on macOS, smaller prepared images, lower interpreter RSS) together with an XFX-side reduction of the entry program closure.

## Next actions from the baseline

1. XSH (coordinated with the XSH captain): bind prepared proofs on macOS so warm hits skip the full verifier, and shrink the retained prepared image.
2. XFX: split command entry points so non-`ask` commands load only their own closure (measured prototype: an identity-only info entry runs `--version`/`--help` in 19.6 ms and 19.5 MiB against 108.6 ms and 63.8 MiB for the current entry; the `ask` closure itself did not shrink in the prototype, so the `ask` path needs a re-measure after the split).
3. usr: supervision cost stays a parent-process accounting concern; the worker numbers above are per worker process.

## Entry-split re-measure (`0ac229e`)

`src/main.xsh` now routes each command class to a small entry script (`src/entry_info.xsh`, `entry_ask.xsh`, `entry_acp.xsh`, `entry_tui.xsh`, `entry_subscription.xsh`) through `unix.exec`, and `src/cli/app.xsh` keeps only the ask/observe/mcp closure (ACP, TUI and subscription commands moved to `src/cli/acp_cmd.xsh`, `tui_cmd.xsh`, `sub_cmd.xsh`; shared failure text to `src/cli/text.xsh`, `common.xsh`; usage text to `src/cli/help.xsh`; status/doctor/trust/version/help to `src/cli/info.xsh`).

Same harness, two pairs, host load high:

| Scenario | XFX CPU before (ms) | XFX CPU after (ms) | XFX peak RSS before (KiB) | XFX peak RSS after (KiB) |
| --- | ---: | ---: | ---: | ---: |
| `version` | 119.4 | 45 | 62,536 | 22,376 |
| `ask1` | 128.3 | 101 | 65,784 | 49,600 |
| `ask-tool1` | 135.5 | 98 | 65,528 | 49,880 |
| `ask-shell1` | 134.6 | 110 | 65,600 | 49,568 |
| `ask-shell3` | 134.8 | 121 | 66,328 | 49,808 |

Info commands drop 2.6x CPU and 2.8x peak RSS; the ask path drops about 1.2x CPU and 1.3x RSS. The remaining cost is the interpreter start plus the prepared-image decode and full verification of the ask closure (`~6.4k` lines), which is the XSH-side item above.


## After the entry split and observe/mcp entries (`766f6eb`, pinned XSH `52c07fac`)

`dev/bench.py --pairs 5 --attribution` on darwin arm64, host load 25-34 (busy host; CPU and peak RSS are load-independent):

| Scenario | FX CPU (ms) | XFX CPU (ms) | CPU ratio | FX peak RSS (KiB) | XFX peak RSS (KiB) | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `version` | 4.1 | 32.2 | 7.5x | 3,024 | 22,432 | 7.4x |
| `ask1` | 9.0 | 70.8 | 8.0x | 7,648 | 46,000 | 6.0x |
| `ask-tool1` | 9.7 | 74.4 | 7.7x | 8,688 | 45,872 | 5.3x |
| `ask-shell1` | 10.5 | 76.1 | 7.2x | 8,720 | 46,240 | 5.3x |
| `ask-shell3` | 12.7 | 92.0 | 7.3x | 9,024 | 46,144 | 5.1x |

Attribution on the same run: `xsh --startup` 7.8 ms; `xfx --version` warm 33.6 ms (cache off 149.8 ms); FX `--version` 4.8 ms; warm receipt `entry.lookup=hit`, `entry.proof=none`, decode 2.0 ms + structure 0.2 ms + full verify 7.2 ms.

The latest XSH release (`release-c53d49221da8aebf6f6aba9d6b8740e2d5e40295`) gives the same numbers within noise (`version` 30 ms, `ask1` 68 ms, 3 pairs), so the landed substrate PRs do not move startup or preparation.

Where the 1.5x target stands: a 1.5x target against FX `ask1` (9.0 ms, 7,648 KiB) allows XFX ~13.5 ms CPU and ~11.5 MiB RSS. The XSH interpreter alone takes ~7.8 ms to start and a 15-module program image (info entry) reaches ~22 MiB RSS; the ask entry closure is ~31 modules / ~4,950 lines and adds ~40 ms. Reaching 1.5x needs the XSH-side reductions still open: macOS prepared-proof binding (every warm hit currently runs the full verifier) and smaller prepared images / lower interpreter RSS (XSH #1636). No XFX-side setting, durability, permission, isolation or qualification was weakened to get here.


## Launcher dispatch and A/B against the xsh router (`22e8b12`)

The release launcher is now a small compiled dispatcher (`dev/launcher.c`, built by `dev/artifact.xsh` with the pinned zig for each target: `aarch64-macos`, `aarch64-linux-musl`, `x86_64-linux-musl`). It selects the entry script from the arguments and `execv`s `bin/xsh` directly, so an installed `xfx` no longer starts a shell or a second xsh process. (`src/main.xsh` stays as the equivalent router for source-tree invocations such as the test suite.)

Alternating A/B, 7 pairs each, same loopback fixture and warm caches, darwin arm64, pinned `52c07fac`, busy host:

| Scenario | `xsh src/main.xsh` router CPU median | compiled launcher CPU median | delta |
| --- | ---: | ---: | ---: |
| `--version` | 33.3 ms | 27.1 ms | −6.2 ms |
| `ask1` | 76.3 ms | 71.0 ms | −5.3 ms |

The macOS `/bin/sh` baseline is 5.6 ms CPU for a script that only exits, so a shell launcher cannot recover this; `/usr/bin/true` costs 2.75 ms, which is the process-spawn floor the compiled launcher pays.

Paired 5-pair bench through the compiled launcher at `22e8b12` (load ~25): `version` 28 ms / 23,216 KiB, `ask1` 74 ms / 46,608 KiB (the host was noisier than the earlier run; the alternating A/B above is the like-for-like comparison).
