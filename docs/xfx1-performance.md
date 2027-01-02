# XFX-1 performance against FX

XFX-1 (work/tickets/XFX-1.json) compares XFX with the operator's FX 0.0.21 on one host, one deterministic loopback corpus and at least five interleaved pairs per workload, then tunes measured XFX hot paths. This page records the method, the baseline (before any XFX change), the optimizations and the after measurements. The budgets are the provisional XFX-1 budgets in [docs/roadmap.md](roadmap.md#x5--qualification-optimization-and-adoption-proposal).

## Harness

`dev/bench/xfx1.py` (Python 3, standard library only) runs both programs against one in-process loopback provider that scripts fixed SSE replies in the wire format each program speaks: FX's Gateway protocol (`vercel-ai-gateway` at `/v4/ai/language-model`) and XFX's Chat Completions (`openai-chat-completions` at `/v1/chat/completions`). No network, no credentials and no inference latency are involved; the provider answers every request immediately except held streams used for cancellation. Each request consumes one scripted reply and carries fixed usage `prompt_tokens=3, completion_tokens=5`; the provider counts every model request and total bytes, and distinguishes auxiliary title/permission-classifier requests and compaction summaries.

| Workload | Fixture |
| --- | --- |
| H1-cold | `ask --json --no-save -- "say hello"` in a fresh HOME (no prepared cache); FX and XFX pair alternating order |
| H1-warm | Same ask in a HOME warmed with two runs (XSH first run stores the prepared entry image, second promotes its proof to trusted; measured runs hit the trusted proof) |
| H2 | Four provider requests: `read_file`, `edit_file`, `shell`, final text; checks the edited file and `shell.txt` |
| H3-50 / H3-200 | Seed a 50 / 200-turn saved session with real runs, then copy the session store and prepared cache into a private HOME per run and resume it with one more turn; workspace stays the template workspace recorded in the session identity. XFX runs with `compaction.auto=false` for the 200-turn fixture (see finding F4) |
| H4 | One committed turn with a ~126 KB assistant reply; resume it for one more turn (large-transcript replay), XFX `compaction.auto=false` |
| H5-paint-cold / warm | `fx --full-access` vs bare `xfx tui` in tmux control mode at 100x30; a FIFO gates program start so timing runs from program start to the first captured pane containing `𝒇x v0.0.21 · Run /help for commands`, `full access · gpt-5` and `auto80%`. Warm has two prior TUI runs for the trusted prepared proof |
| H5-cancel-tui | Hold the reply stream after one partial text delta, submit a prompt, wait for the partial text, send Ctrl+C (0x03), time to the `Cancelled · What can fx do differently?` frame |
| H5-cancel-headless | Hold the reply stream, send SIGINT to `ask --json --no-save`, time to process exit |
| H6 | Footprint: FX binary vs XFX incremental bytes (launcher + src + config) and full runtime + modules, compressed archive, component sizes |
| ST | Stretch: product source size (`wc` lines) and developer verification loop |

FX runs with `--full-access` for headless asks (matching XFX's fixture `permission` map that allows every tool key), which also keeps the model request count identical: FX otherwise sends a safety-review classifier request on tool calls. XFX settings use a loopback `omlx` provider (`openai-chat-completions`, `auth: {type: none}`) with `model_metadata` `context_window: 256000`; FX settings are `{"provider":"gateway"}` with the fake Gateway env pointing at the loopback provider. Both run with the same minimal `PATH`, fresh `HOME`/`FX_HOME`/`TMPDIR` per run as described above.

Each headless child is spawned with output to files and reaped with `os.wait4`, which gives its own wall time and user+system CPU time and its peak RSS (`ru_maxrss` bytes on macOS, KiB on Linux). The tmux driver keeps one private tmux server per run (`TMUX_TMPDIR=~/.s/xfx1-perf`), creates a gated window per measurement, writes the go FIFO, then polls `capture-pane` in control mode on pane output events. For each workload the harness alternates `fx, xfx` and `xfx, fx` pairs and records the host load average before and after every run. Ratios in the tables are the median of the per-pair `xfx/fx` ratios; p95 uses the nearest-rank order statistic (for 5 pairs p95 is the maximum), alongside median CPU and peak RSS.

Reproduce (macOS; the Linux run uses the same command with the Linux FX binary and a packaged Linux archive):

```sh
python3 dev/bench/xfx1.py \
  --fx ~/.local/bin/fx \
  --xfx .work/tmp/xfx1-perf/packaged/xfx-darwin-arm64/xfx \
  --xfx-archive .work/tmp/xfx2-packaged-qual/out/xfx-darwin-arm64.tar.xz \
  --scratch .work/tmp/xfx1-perf/baseline --pairs 5 --label baseline \
  --json .work/tmp/xfx1-perf/baseline.json \
  --fx-source ~/repos/laputa-systems/fx/src \
  --xsht .work/tmp/xsh/target/debug/xsht \
  --modules .work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a
```

## Environment

- Host: macOS 26 (Darwin) arm64, `sentry`, 18 logical CPUs; shared host, load average 58.1-79.8 during the baseline pairs (load 45-72 at the end; the host was busy, so CPU, peak RSS and interleaved pair ratios are the load-independent evidence; wall times are reported with their load and spread).
- FX reference: `~/.local/bin/fx` 0.0.21, 15,255,120 bytes, SHA-256 `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597`; source pin `~/repos/laputa-systems/fx` at `aa1d57ed`.
- XFX baseline product: packaged darwin-arm64 archive at main source tree `a66ebd4` (archive built at `84ba89d`; `git diff a66ebd4 41c429e -- src` is empty, so the archive's `src/` is identical to main `41c429e`), 8,174,448 bytes, SHA-256 `00aa05895e6c2d75965a4aebf4c82f703e5df03aa058fc0beea28c62807684d8`; launcher SHA-256 `3feb42c46d1075157c26132b4de0497f5c6106d83d787253afbe69f3787e3958`.
- XSH runtime: pinned release `12ec751eb459b63b7dc98f3336f4f07507a530ba` (aarch64-apple-darwin, 23,814,880 bytes); XMCP module closure `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`; tools `tmux 3.8a`, Python 3.9.6.

## Baseline measurements (before any XFX change)

All windows are milliseconds except peak RSS in KiB. "wall ratio" is the median of the five paired `xfx/fx` ratios. Warm XFX runs hit the trusted prepared-cache proof (two warm-up runs); cold H1 and cold paint start from a fresh HOME with no prepared cache (the OS page cache was not flushed). H5 rows time first paint and interrupt-to-frame/exit only; their CPU/RSS columns are not measured.

| Workload | FX median wall | XFX median wall | wall ratio | FX p95 wall | XFX p95 wall | FX CPU | XFX CPU | CPU ratio | FX peak RSS | XFX peak RSS | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| H1-cold | 21.7 | 1053.3 | 42.65x | 31.8 | 1087.5 | 11.8 | 539.9 | 44.49x | 8272 | 157616 | 19.16x |
| H1-warm | 20.1 | 62.3 | 3.12x | 20.4 | 67.9 | 10.4 | 45.6 | 4.44x | 8080 | 28352 | 3.51x |
| H2 | 169.4 | 120.2 | 0.79x | 217.9 | 216.9 | 100.0 | 65.0 | 0.65x | 10560 | 29120 | 2.76x |
| H3-50 | 49.9 | 147.7 | 3.12x | 59.5 | 219.8 | 27.7 | 91.6 | 3.39x | 11024 | 32544 | 2.95x |
| H3-200 | 82.1 | 301.8 | 3.66x | 131.5 | 328.7 | 29.9 | 213.4 | 7.13x | 14320 | 43504 | 3.07x |
| H4 | 93.6 | 118.8 | 1.40x | 113.5 | 134.7 | 30.1 | 55.5 | 1.95x | 10704 | 31776 | 2.97x |
| H5-paint-cold | 45.4 | 972.5 | 21.42x | 152.8 | 1297.6 | — | — | — | — | — | — |
| H5-paint-warm | 54.7 | 167.4 | 2.75x | 110.4 | 250.5 | — | — | — | — | — | — |
| H5-cancel-tui | 14.4 | 54.0 | 2.75x | 39.9 | 91.9 | — | — | — | — | — | — |
| H5-cancel-headless | 9.9 | 1.2 | 0.14x | 10.3 | 1.4 | 11.5 | 46.2 | 4.12x | 7920 | 28128 | 3.55x |

Per-pair wall ratios (pair order alternates FX first / XFX first):

| Workload | pair ratios | FX/XFX wall max | load range |
| --- | --- | --- | --- |
| H1-cold | 33.9, 42.7, 50.6, 49.7, 42.4 | 31.8 / 1087.5 | 58-80 |
| H1-warm | 2.94, 3.12, 3.19, 3.10, 3.84 | 20.4 / 67.9 | 58-80 |
| H2 | 0.60, 0.55, 1.00, 0.79, 0.88 | 217.9 / 216.9 | 58-80 |
| H3-50 | 3.12, 4.36, 3.28, 2.85, 2.81 | 59.5 / 219.8 | 58-80 |
| H3-200 | 2.39, 3.04, 3.66, 5.07, 3.68 | 131.5 / 328.7 | 58-80 |
| H4 | 1.18, 1.19, 1.40, 2.01, 1.99 | 113.5 / 134.7 | 58-80 |
| H5-paint-cold | 15.3, 29.4, 5.8, 21.4, 23.8 | 152.8 / 1297.6 | 58-80 |
| H5-paint-warm | 2.75, 4.58, 1.52, 4.78, 2.02 | 110.4 / 250.5 | 58-80 |
| H5-cancel-tui | 5.03, 3.70, 2.32, 2.75, 2.30 | 39.9 / 91.9 | 58-80 |
| H5-cancel-headless | 0.12, 0.14, 0.39, 1.09, 0.11 | 10.3 / 1.4 | 58-80 |

Model requests and reported usage (identical in every pair, harness assertion):

| Workload | requests FX / XFX | usage input/output FX / XFX | identical |
| --- | ---: | --- | --- |
| H1-cold, H1-warm | 1 / 1 | 3/5 / 3/5 | yes |
| H2 | 4 / 4 | 12/20 / 12/20 | yes |
| H3-50 | 1 / 1 | 3/5 / 3/5 | yes |
| H3-200 | 1 / 1 | 3/5 / 3/5 | yes (XFX compaction disabled; see F4) |
| H4 | 1 / 1 | 3/5 / 3/5 | yes (XFX compaction disabled; see F4) |
| H5-cancel-headless | 1 / 1 | interrupted before completion | yes |

### Baseline attribution

Measured with the same packaged archive, fresh HOME, `os.wait4` rusage; medians of 5 runs unless noted. Prepared-cache phases come from `XSH_PREPARED_CACHE_RECEIPT`.

| Measurement | wall (ms) | CPU (ms) | peak RSS (KiB) | notes |
| --- | ---: | ---: | ---: | --- |
| `xsh --startup` (release runtime) | 18.8 | 7.8 | 9,360 | interpreter only |
| `xsh` trivial script | 33.5 | 9.1 | 8,416 | interpreter + tiny script |
| FX `--version` | 9.3 | 3.8 | 3,104 | native Zig binary |
| XFX `--version` cold | 199.8 | 142.6 | 63,008 | entry miss, prepared image stored |
| XFX `--version` first hit (1 run) | 83.5 | 43.1 | 24,144 | hit, full verifier promotes proof |
| XFX `--version` warm trusted | 52.1 | 19.4 | 15,840 | decode 2.68 + proof 0.38 + structure 0.24 ms |
| XFX `ask` cold | 538.2 | 447.9 | 165,072 | entry miss/store |
| XFX `ask` first hit (1 run) | 122.7 | 99.1 | 63,152 | hit, full verifier promotes proof |
| XFX `ask` warm trusted | 82.3 | 47.2 | 28,288 | decode 5.30 + proof 2.49 + structure 1.29 ms |
| XFX TUI paint warm trusted (tmux, 2 runs) | 152.6-261.4 | — | 34,384-34,448 | decode 6.9-16.6 + proof 3.9-14.3 + structure 1.6-6.9 ms; host load noise |
| XFX TUI paint cold (cache store) | 982.5 | — | 186,240 | entry miss/store, 1 run |
| XFX TUI paint first hit (proof promoted) | 299.4 | — | 84,336 | full verify phase 97.9 ms, 1 run |
| prepared cache on disk (info + ask entries) | — | — | — | 4,449,039 bytes (ask whole image 3,602,749 + proof 268,022; info 489,708 + 43,195; manifests) |

The XSH interpreter alone costs more CPU (7.8 ms) and wall (18.8 ms) than the whole FX `--version` (3.8 ms, 9.3 ms) and nearly all of FX's H1-warm ask (10.4 ms CPU, 20.1 ms wall, 8.1 MiB RSS). XFX's warm ask adds ~9 ms of trusted-image decode/verify and ~20 ms of XFX runtime work on top of interpreter start, and keeps a ~28 MiB footprint against FX's ~8 MiB.

### Footprint (H6)

FX binary: 15,255,120 bytes. XFX darwin-arm64 release archive:

| Component | uncompressed bytes |
| --- | ---: |
| `bin/xsh` (pinned XSH runtime) | 23,814,880 |
| `modules/` (XMCP closure) | 140,242 |
| `src/` (81 files, 21,387 lines) | 902,947 |
| `xfx` (compiled launcher) | 50,576 |
| `xsht-config.ini` | 28 |
| **Full runtime + modules + XFX** | **24,908,673** |
| **Incremental XFX (launcher + src + config)** | **953,523** |
| Archive `.tar.xz` | 8,174,448 |

Ratios: incremental XFX is 0.0625x the FX binary; the full install is 1.6328x FX uncompressed; the compressed archive is 0.536x FX. The XSH runtime is 95.6% of the full install and is never hidden. The prepared cache generated on first use adds ~4.45 MiB per user (not part of the archive).

### Stretch (ST)

- Product source size (rough `wc -l` on the whole `src` tree): XFX 21,387 lines in 81 files (902,947 bytes) vs FX 1,459,579 lines in 1,058 files (67,061,114 bytes) — 0.0147x the FX line count. FX's tree also holds a broader surface (builtins, providers, channels and their tests/fixtures); this is a rough comparison, not an equivalent-surface prune.
- Developer verification loop: `xsht check src tests dev` (pinned debug `xsht`, `XSH_MODULE_PATH=src:<modules>`, `XSH_PREPARED_CACHE=off`) reports 139 files ok in 18.98 s at host load ~52. The comparable FX clean verification is `zig build test` (Zig 0.17.1 ReleaseSafe build of 1.46M lines from a clean cache); it was not run in this session because a clean FX build is far outside this lane's time budget on a loaded shared host, so the <0.25x verification-time stretch is **not decided** by measurement here.

### Baseline verdicts against the provisional budgets

| Budget | Verdict | Evidence |
| --- | --- | --- |
| Headless median wall ≤1.25x | **Miss** (H1-warm 3.12x, H1-cold 42.65x, H3-50 3.12x, H3-200 3.66x, H4 1.40x; H2 0.79x pass) | FX's fixed launch cost is 3-20 ms; XSH's interpreter floor alone is 18.8 ms wall / 7.8 ms CPU and the trusted ask image adds ~9 ms decode/verify plus XFX runtime work |
| Peak RSS ≤1.25x | **Miss** (2.76x-19.16x; H2 is best at 2.76x) | XSH runtime + prepared image baseline: 9.4 MiB at `--startup`, 28.4 MiB warm ask vs 8.1 MiB FX; cold store peaks at 157-165 MiB |
| First paint p95 ≤1.25x | **Miss** (warm 2.75x pair median, p95 250.5/110.4 ms = 2.27x; cold 21.42x, p95 1297.6/152.8 ms = 8.49x) | XSH start + TUI image decode/verify + TUI prologue; cold adds prepared-cache store |
| Cancellation p95 ≤1.25x | **Headless pass (0.14x), TUI miss (2.75x; p95 91.9/39.9 = 2.30x)** | Headless SIGINT exits in ~1-4 ms; TUI waits on the 50 ms provider-read watch timeout and 25 ms input poll before the cancelled frame |
| No more model requests/tokens for identical deterministic turn fixture | **Pass** in every timed fixture (requests and usage identical); **caveat F4**: default XFX journal-size auto-compaction adds summarizer requests on long sessions and can fail closed near the journal limit | Harness counts every provider request and reported usage; see F4 |
| Release footprint report (incremental + full, XSH never hidden) | **Reported**: incremental 953,523 B (0.0625x FX); full 24,908,673 B (1.63x FX); archive 8,174,448 B (0.536x FX) | H6 table above |
| Stretch: source size <0.25x | **Met roughly** (0.0147x lines, scope caveat above) | ST |
| Stretch: clean developer verification <0.25x | **Not decided** (XFX check 18.98 s; FX clean `zig build test` not measured) | ST |

### Findings at baseline

- **F1, XSH interpreter and prepared-image floor (dominant headless cost).** `xsh --startup` alone is 18.8 ms wall / 7.8 ms CPU / 9.4 MiB, already equal to or larger than FX's entire ask (20.1 ms wall / 10.4 ms CPU / 8.1 MiB). A trusted warm XFX ask spends 5.3 ms decoding the 9,061-line ask closure image, 3.8 ms in structure+proof checks and the rest in interpreter startup, module/unit setup and XFX runtime work, landing at 62.3 ms wall / 45.6 ms CPU / 28.4 MiB; the closure image is 3.6 MiB on disk and the process peaks at 63-165 MiB during the first hit/store. Even an empty XSH program cannot meet 1.25x of FX's headless wall or RSS, so these budgets require XSH-side changes (smaller/faster interpreter startup and RSS, cheaper decode/proof, smaller prepared images or closure splitting) coordinated with the XSH producer; XFX-side work can only reduce its share above the interpreter floor. Full attribution is in the table above.
- **F2, cold prepared-cache store.** First use of an entry image compiles and verifies the entire static closure in one process: ask 448 ms CPU / 165 MiB RSS / 538 ms wall; TUI 982 ms paint / 186 MiB RSS. The first later hit still runs the full verifier once (ask 99 ms CPU, TUI full phase 97.9 ms) before the proof is trusted. XFX can reduce closure size (ask imports 31 modules / 9,061 lines; TUI 49 / 16,013) but the compile/verify/store cost and transient RSS are XSH's.
- **F3, TUI cancellation latency.** The TUI worker's provider read watches the cancel marker only when `response.read(8192, timeout: 50ms)` returns (data or timeout), and the input loop polls at 25 ms; the cancelled frame follows the worker completion plus the session abort write. Baseline 54.0 ms vs FX 14.4 ms (2.75x). Candidate XFX fix: shorten the provider read timeout while preserving the 25 ms input poll (needed for split-escape parity) and keep the durable abort intact.
- **F4, default journal-size auto-compaction on long sessions.** XFX's default `compaction.threshold_bytes` (393,216) is below `MAX_LOG` (524,288), and automatic compaction appends a compaction record without shrinking the active segment. Once the active segment is over the threshold, every turn sees `project_submit > threshold_bytes` and runs up to `MAX_AUTO_ROUNDS=3` summarizer requests per turn even though the projection cannot fall; seeding a 200-turn session with default settings produced 80 compaction records (each an extra model request, while FX sent none) and at turn 139 failed closed with `session write failed`: the settled `turn_pending` fit the active segment by its reserve, but the later `turn_committed` record with the reply and usage rows exceeded `MAX_LOG` and a mid-turn roll is forbidden. The H3-200/H4 timed fixtures therefore ran with XFX `compaction.auto=false` (FX did not compact either fixture). Fixing this is a product-behavior change (default threshold / roll / repeat rule) and is recorded for the roadmap rather than silently changed here.
- **F5, session replay redundancy.** One saved turn runs `read_state` (reads and JSON-decodes all sealed segments plus the active segment) six times: `begin`, `committed`, `compact.project_submit`, `compact.project_turn`, `pending`, `finish`; `compact.auto_before_turn` also builds the full transcript string just to measure token estimate bytes and encodes the submission twice for projections. H3-50 3.12x wall / 3.39x CPU, H3-200 3.66x / 7.13x, H4 1.40x / 1.95x. XFX-side fix: cache the parsed snapshot across one writer session, compute transcript byte length without allocating, and compute both projections from one snapshot.
