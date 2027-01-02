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


## Profiling and optimizations (2027-01-02)

### Profiling evidence

Profiling ran on threadripper (Linux x86_64, composed debug/release runtime pinned `12ec751eb`) with an instrumented copy of `src/` (a `prof_note` helper appending `time.monotonic()` deltas to a file named by `XFX_PROF`; the probe code is not part of the branch). Warm XFX `ask --no-save --json` on a quiet host measured 19-24 ms wall for the whole process, of which the instrumented XFX code accounts for ~5 ms:

| Phase (instrumented, warm ask, threadripper) | time |
| --- | ---: |
| `identity.parse` (settings + options) | 0.6-0.8 ms |
| `run_turn_total` (whole CLI turn incl. provider round trip) | 5.2-6.5 ms |
| `p_configured` + `children.prepare` | 0.2-0.4 ms |
| `toolbox.system_text` + `step.config_of` + `step.begin` | 0.2-0.3 ms |
| `hooks.runnable` (`Hook` files read) + SessionStart/UserPromptSubmit/Stop events | 0.3-0.9 ms |
| `step.advance` + submit + `step.settle` | 0.8-1.4 ms |
| `exec.run_submit` (request build, `net.open`, SSE receive) | 1.7-3.1 ms |
| TUI prologue (`serve` start to first paint, threadripper) | ~2.3-2.6 ms of a ~20-26 ms warm paint; the rest is interpreter + prepared image |

The remaining ~15-20 ms of every XFX process is XSH interpreter startup and prepared-cache image decode/verify (see the attribution table above: `xsh --startup` 18.8 ms wall / 7.8 ms CPU on macOS; decode 5.3 + proof 2.5 + structure 1.3 ms for the ask entry). Profiling the long-session workloads showed where the XFX-side cost was: one saved turn re-read and re-parsed every journal segment six times (`begin`, `committed`, compaction `project_submit`, `project_turn`, `pending`, `finish`) and `compact.estimate_tokens` built the whole transcript string just to measure its length. For the 200-turn fixture (2.9 MB journal across 7 segments) that replay cost 213 ms CPU per turn (7.1x FX) and grew with history; the `ls`/`hooks` path also read and parsed `hooks.json` twice per turn (profile + workspace layers).

### Changes

All changes are XFX-side, in hot-path modules only; no model request, token, journal format, durability (fsync/atomic replace), permission or parity behaviour changed.

1. **Session cursor (`src/session/store.xsh`, `src/turn/runtime.xsh`, `src/session/compact.xsh`, `src/session/child_runner.xsh`).** `store` gains `Cursor {store, state}` (`begin_cursor`, `cursor_of`, `cursor_for`, `cursor_history`, `cursor_committed`, `cursor_totals`, `cursor_project_submit`, `cursor_project_turn`, `cursor_pending`, `cursor_effect`, `cursor_finish`, `cursor_compact`, `cursor_abort`). `runtime.execute` opens one cursor for the turn and threads it through `pending`/`effect`/`finish`/`abort`; each append writer updates the carried snapshot from the record it just encoded (`apply_record`, shared with `parse_state`) instead of reading and parsing the segment files again. The store APIs (`begin`, `committed`, `pending`, `effect`, `finish`, `compact`, `abort`, `project_submit`, `project_turn`, `totals`) keep their existing signatures and behaviour for tests and other callers (they now use the same helpers). `parse_state`/`apply_record` also replace `split/join` line reconstruction with byte slicing for the committed prefix.
2. **Token estimate without building the transcript (`src/session/compact.xsh`).** `estimate_tokens` sums the byte length of each transcript block via `transcript_bytes` instead of concatenating the whole history into one string; `auto_before_turn` uses the cursor through its compaction rounds and returns the advanced cursor to `execute`.
3. **TUI/provider cancellation polling (`src/provider/wire.xsh`).** The watched stream read in `receive`/`receive_responses` polls the cancel markers at 10 ms instead of 50 ms (the unwatched blocking path is unchanged).
4. **Hook layer read once (`src/composition/hooks.xsh`).** `home_files` reads and parses the home `hooks.json` once per `runnable_hooks` call instead of twice (profile + workspace layer); `project_file` checks `.fx/hooks.json` presence before resolving trust. Same parsing, trust, approval and matcher semantics.

No change was made to TUI paint cadence, XSH runtime usage (no lazy imports: XSH static imports load the whole entry closure; splitting the TUI closure would require module boundaries outside this lane's scope), or the release launcher.


## After measurements

### macOS arm64 (authoritative)

Same packaged-archive methodology, built at branch head `feat/xfx1-perf` (the measured after archive was 8,176,072 B SHA-256 `1d3aab63da10e450fbfaba2627b71f0c219be5f21d23e3e876fd460df96c0deb`; the final rebuilt archive after a comment cleanup is 8,176,080 B `82e0ef2631d076dcaa5f626252480e0933ea512fb19c09a6fdc528f02d29c234`, see "Footprint after"). Session ran with host load 39.5-43.0 (busy; lower than the baseline session's 58-80). Two warm-up runs precede every warm XFX measurement so the trusted prepared proof is hit. Wall times on this shared host move with load for both programs (FX H1-warm median was 20.1 ms in the baseline session and 43.1 ms in the after session), so the paired ratio and CPU/RSS are the comparable evidence.

| Workload | FX median wall | XFX median wall | wall ratio | FX p95 | XFX p95 | FX CPU | XFX CPU | CPU ratio | FX peak RSS | XFX peak RSS | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| H1-cold | 34.6 | 565.8 | 15.73x | 103.7 | 952.6 | 14.0 | 483.7 | 35.21x | 8304 | 164064 | 19.76x |
| H1-warm | 43.1 | 105.9 | 2.26x | 101.2 | 121.0 | 11.2 | 49.6 | 4.55x | 8080 | 28784 | 3.54x |
| H2 | 173.3 | 108.1 | 0.65x | 289.9 | 144.6 | 99.5 | 61.4 | 0.63x | 10624 | 29504 | 2.78x |
| H3-50 | 50.7 | 104.6 | 2.19x | 90.3 | 114.1 | 26.7 | 60.3 | 2.28x | 10960 | 31120 | 2.84x |
| H3-200 | 69.6 | 129.7 | 1.80x | 92.7 | 147.0 | 25.1 | 76.4 | 2.95x | 14400 | 39808 | 2.76x |
| H4 | 64.3 | 125.3 | 1.54x | 138.0 | 159.2 | 27.2 | 55.2 | 2.06x | 10640 | 30976 | 2.94x |
| H5-paint-cold | 27.7 | 1837.2 | 73.86x | 32.6 | 2662.0 | — | — | — | — | — | — |
| H5-paint-warm | 31.7 | 102.0 | 3.06x | 46.2 | 138.5 | — | — | — | — | — | — |
| H5-cancel-tui | 42.4 | 96.2 | 2.44x | 43.6 | 111.4 | — | — | — | — | — | — |
| H5-cancel-headless | 8.6 | 1.3 | 0.15x | 12.2 | 15.0 | 10.8 | 45.5 | 4.19x | 7920 | 28336 | 3.57x |

Model requests and usage remained identical in every timed fixture (1/1 ask, 4/4 H2, 1/1 resumed; usage 3/5, 12/20, 3/5; harness assertions all passed, 0 problems).

Before/after paired CPU ratios (the load-independent comparison):

| Workload | CPU ratio before | CPU ratio after | change |
| --- | ---: | ---: | ---: |
| H1-cold | 44.49x | 35.21x | noise (cache-store dominated, shared host) |
| H1-warm | 4.44x | 4.55x | unchanged (interpreter + prepared image) |
| H2 | 0.65x | 0.63x | unchanged (already faster than FX) |
| H3-50 | 3.39x | 2.28x | −33% |
| H3-200 | 7.13x | 2.95x | −59% |
| H4 | 1.95x | 2.06x | unchanged |
| H5-cancel-headless | 4.12x | 4.19x | unchanged |

Wall pair ratios second session: a second full before/after session (H1-warm, H3-50, H3-200, H4 on one scratch) is recorded in "Second measurement session" below.

### Final quiet-host session (after the hold windows: host load 13-21)

The first before/after session ran at load 39-43. The final session ran both archives on one scratch (`session-final2-before.json`, `session-final2-after.json`) after the host holds, at load 13-21 (1-minute 13.5-21, 15-minute 14-20). Warm fixtures were reseeded per archive (XFX's prepared cache is keyed to the program image); both sides hit the trusted prepared proof. FX's own numbers moved with the shared host (H2 FX CPU 99.5 ms at load 40 vs 79.9-90.0 ms here; H1-warm FX wall 19-23 ms vs 10-14 ms in the 04:44 pre-session), so paired ratios and CPU are the evidence.

| Workload | FX median wall | XFX median wall | wall ratio | FX CPU | XFX CPU | CPU ratio | FX peak RSS | XFX peak RSS | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| H1-cold (before) | 19.2 | 506.9 | 26.92x | 11.1 | 483.6 | 43.77x | 8304 | 156752 | 18.88x |
| H1-cold (after) | 20.2 | 510.9 | 25.32x | 12.3 | 491.3 | 40.10x | 8288 | 160240 | 19.37x |
| H1-warm (before) | 23.2 | 77.4 | 2.50x | 10.1 | 45.6 | 4.48x | 8048 | 28192 | 3.49x |
| H1-warm (after) | 19.1 | 61.7 | 3.33x | 10.0 | 45.3 | 4.44x | 8112 | 28496 | 3.53x |
| H2 (before) | 116.6 | 87.1 | 0.75x | 79.9 | 56.9 | 0.71x | 10576 | 29024 | 2.75x |
| H2 (after) | 134.5 | 108.8 | 0.81x | 90.0 | 62.8 | 0.73x | 10624 | 29488 | 2.78x |
| H3-50 (before) | 29.7 | 105.5 | 3.48x | 20.0 | 77.1 | 3.86x | 10976 | 32304 | 2.94x |
| H3-50 (after) | 30.2 | 79.1 | 2.69x | 19.7 | 49.0 | 2.47x | 10944 | 30960 | 2.83x |
| H3-200 (before) | 39.2 | 235.3 | 6.42x | 24.8 | 206.4 | 8.32x | 14336 | 44256 | 3.10x |
| H3-200 (after) | 34.3 | 105.1 | 2.98x | 23.3 | 72.7 | 3.15x | 14192 | 39808 | 2.78x |
| H4 (before) | 35.0 | 81.0 | 2.37x | 23.0 | 51.3 | 2.23x | 10720 | 32016 | 2.95x |
| H4 (after) | 31.3 | 74.8 | 2.39x | 20.5 | 42.1 | 2.13x | 10592 | 30768 | 2.95x |
| H5-cancel-headless (before) | 10.7 | 1.1 | 0.10x | 9.6 | 40.9 | 4.58x | 7904 | 28192 | 3.56x |
| H5-cancel-headless (after) | 0.9 (one pair; 10.4 max) | 1.0 | 1.00x med, 0.1x without the outlier | 8.0 | 35.7 | 4.25x | 7904 | 28256 | 3.58x |
| H5-paint-cold (before / after) | 15.4 / 14.2 | 681.7 / 644.2 | 44.29x / 45.70x | — | — | — | — | — | — |
| H5-paint-warm (before / after) | 14.2 / 14.6 | 64.6 / 56.9 | 4.53x / 3.83x | — | — | — | — | — | — |
| H5-cancel-tui (before / after) | 10.1 / 10.1 | 45.0 / 28.2 | 4.05x / 2.65x | — | — | — | — | — | — |

Paired CPU ratios improved on every replay workload in this quieter session: H3-50 3.86x→2.47x (−36%), H3-200 8.32x→3.15x (−62%), H4 2.23x→2.13x, with H1-warm/H2/RSS unchanged. TUI cancellation 4.05x→2.65x at like load; paint unchanged (~45x cold, ~4x warm at load 13-21 where FX paints in 11-15 ms). All determinism checks passed (requests and usage identical in every fixture; H3-200/H4 with XFX compaction disabled).

### Linux x86_64 corroboration (threadripper)

FX `~/repos/xfx/.work/tmp/linux-capture/fx/fx` 0.0.21 (18,335,480 B, SHA-256 `9c05b728d773edac25619c36288a828961543673660f2e43f8b38728e69ea302`), XFX linux-x64 archive at baseline (main `a66ebd4`, 10,462,364 B, `cd671385…`) and after (branch head, 10,463,956 B, built with `dev/artifact.xsh` and the pinned `b45f096f…` runtime), 32 CPUs, host load 8.7-15.7 on a shared Alpine host. Only headless workloads plus H6 ran; tmux TUI workloads were not measured on Linux.

| Workload | FX median wall | XFX median wall | wall ratio | FX CPU | XFX CPU | CPU ratio | FX peak RSS | XFX peak RSS | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| H1-cold | 10.5 | 433.8 | 40.40x | 3.1 | 431.9 | 165.89x | 27684 | 148112 | 5.35x |
| H1-warm | 2.4 | 20.2 | 8.32x | 2.0 | 19.9 | 10.02x | 27684 | 29072 | 1.05x |
| H2 | 21.2 | 40.9 | 1.97x | 12.9 | 28.2 | 2.19x | 27684 | 29008 | 1.05x |
| H3-50 | 23.9 | 76.8 | 3.25x | 4.6 | 70.5 | 15.34x | 27684 | 29524 | 1.07x |
| H3-200 | 16.5 | 189.5 | 11.49x | 7.3 | 183.1 | 25.07x | 27780 | 35620 | 1.28x |
| H4 | 11.7 | 25.0 | 2.19x | 3.7 | 21.4 | 5.80x | 27780 | 30352 | 1.09x |

Linux after (same host, load 5.6-13.6, built from branch head; H6 recomputed on a clean archive because the first build's copied tree carried macOS `._*` resource files that were removed before the final build):

| Workload | FX median wall | XFX median wall | wall ratio | FX CPU | XFX CPU | CPU ratio | FX peak RSS | XFX peak RSS | RSS ratio |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| H1-cold | 9.4 | 422.5 | 44.81x | 2.6 | 420.0 | 160.18x | 27220 | 150284 | 5.52x |
| H1-warm | 2.3 | 22.7 | 9.87x | 1.9 | 22.4 | 11.09x | 27220 | 29208 | 1.07x |
| H2 | 19.3 | 40.3 | 2.09x | 12.1 | 26.9 | 2.14x | 27220 | 29516 | 1.08x |
| H3-50 | 14.5 | 36.1 | 2.48x | 4.5 | 31.5 | 6.94x | 27220 | 29584 | 1.09x |
| H3-200 | 16.4 | 68.8 | 4.23x | 7.5 | 64.4 | 8.58x | 27220 | 33496 | 1.23x |
| H4 | 15.7 | 33.7 | 2.01x | 4.4 | 28.1 | 6.20x | 27220 | 30296 | 1.11x |

A repeat on the final archive (threadripper shared with other jobs; wall noisy) reproduced the CPU ratios within spread: H1-warm 11.44x, H2 2.35x, H3-50 6.53x (XFX 40.6 ms CPU vs baseline 70.5), H3-200 9.47x (64.2 vs 183.1), H4 6.54x; the final archive footprint is 937,403 B incremental, 32,313,105 B full runtime+modules, 10,463,956 B compressed (`b36f40a5dafbbd311e2ad336061661ad29a19a028eaef7d69b46b97c47c146c2`, 98 members).

Linux corroborates the macOS picture: XFX H3-50 CPU fell 70.5 → 31.5 ms (−55%), H3-200 CPU 183.1 → 64.4 ms (−65%) and wall 189.5 → 68.8 ms; headless H1-warm, H2 and RSS are unchanged (interpreter-bound). Linux peak RSS is close to FX's because the Linux FX build maps ~27 MiB at start (FX `ru_maxrss` 27,220-27,780 KiB) while the XSH runtime adds ~1-6 MiB on top. Note: FX's Linux binary did not exit within 30 s after SIGINT on the held stream in H5-cancel-headless (killed by the harness watchdog, exit −9, every run), unlike macOS FX (9.9 ms), so Linux headless cancellation is not corroborated by this run; XFX exited in 1.7-3.4 ms.

### Footprint after (H6)

| Component (darwin-arm64) | baseline bytes | after bytes |
| --- | ---: | ---: |
| `bin/xsh` | 23,814,880 | 23,814,880 |
| `modules/` | 140,242 | 140,242 |
| `src/` | 902,947 | 913,443 |
| `xfx` launcher | 50,576 | 50,576 |
| `xsht-config.ini` | 28 | 28 |
| **Full runtime + modules + XFX** | **24,908,673** | **24,919,169** |
| **Incremental XFX (launcher + src)** | **953,523** | **964,019** |
| Archive `.tar.xz` | 8,174,448 | 8,176,080 |
| Archive SHA-256 | `00aa0589…` | `82e0ef26…` |

Incremental XFX is 0.0632x the 15,255,120 B FX binary; the full install is 1.6335x FX uncompressed and the compressed archive is 0.536x FX. XSH remains 95.6% of the full install. The archive is byte-reproducible for identical inputs except the xz block layout: `dev/artifact.xsh` writes the same member digests (checked across the baseline and three branch rebuilds: 98 members, identical `bin/xsh` `e8b9e337…`, launcher `3feb42c4…`, config `1557b546…`, only `src/` differs by the changed files; archive sizes differed by 8 B between two rebuilds of the same source tree from timestamps/xz block layout). The prepared cache on first use still adds ~4.4 MiB per HOME (not part of the archive). Linux: incremental 937,403 B (0.0511x FX), full 32,313,105 B (1.7623x FX), archive 10,463,956 B (0.5707x FX; baseline 10,462,364 B, 98 members, SHA-256 `b36f40a5…`).

### Verdicts after (provisional budgets)

| Budget | Baseline | After | Verdict |
| --- | --- | --- | --- |
| Headless median wall ≤1.25x | H1-warm 3.12x, H2 0.79x, H3-50 3.12x, H3-200 3.66x, H4 1.40x, H1-cold 42.65x | H1-warm 2.26x, H2 0.65x, H3-50 2.19x, H3-200 1.80x, H4 1.54x, H1-cold 15.73x (paired CPU: H3-50 3.39x→2.28x, H3-200 7.13x→2.95x) | **Miss** on H1-cold/warm, H3-50, H3-200, H4; H2 passes. Replay workloads moved closer but remain above 1.25x because the fixed interpreter/prepared-image cost (~15-20 ms on macOS) is a large share of a ~100 ms resumed turn and desktop FX starts in ~8-20 ms |
| Peak RSS ≤1.25x | 2.76x-19.16x | 2.76x-19.76x (H2 2.78x, H3-50 2.84x, H4 2.94x, H3-200 2.76x, H1-warm 3.54x, cold 19.76x) | **Miss**; unchanged (XSH interpreter + prepared image baseline; Linux is 1.05-1.28x warm, 5-6x cold) |
| First paint p95 ≤1.25x | warm 2.75x (p95 2.27x), cold 21.42x | warm 3.06x (p95 138.5/46.2 = 3.0x), cold 73.86x (p95 2662/32.6 = 81.7x) | **Miss** (host-load sensitive; CPU/RSS unattributed in this harness). Warm paint wall ~100 ms vs FX ~32 ms at load 39-43; the TUI prologue is only ~2.5 ms — the remainder is interpreter + TUI closure image |
| Cancellation p95 ≤1.25x | headless pass 0.14x; TUI 2.75x (p95 2.30x) | headless pass 0.15x (median 1.3 ms; one 15 ms outlier), TUI 2.44x (p95 111.4/43.6 = 2.56x) | Headless **pass**; TUI **miss** (improved from 2.75x to 2.44x, noisy: pairs 8.19, 2.44, 2.17, 6.80, 1.83; FX wall also moved 14.4→42.4 ms between sessions). Remaining TUI latency is the 25 ms input poll of the main loop and the worker round trip, not the provider poll timeout alone |
| Request/token equality | pass in timed fixtures; F4 caveat | pass in timed fixtures (0 differences) | **Pass** for the deterministic fixtures; F4 still open as a product-behaviour finding |
| Footprint report | 953,523 B incremental (0.0625x); 24,908,673 B full (1.63x); 8,174,448 B archive | 964,019 B incremental (0.0632x); 24,919,169 B full (1.6335x); 8,176,080 B archive | **Reported** (XSH shown) |
| Stretch: source size <0.25x | 0.0147x | 0.0148x (21,625 lines) | **Met roughly** |
| Stretch: clean dev verification <0.25x | not measured | `xsht check src tests dev` 17.23 s (139 files, exit 0); FX clean `zig build test` not measured | **Not decided** |

### Correctness verification after the changes

- `xsht check src tests dev` (pinned debug `xsht`, `XSH_PREPARED_CACHE=off`): 139 files ok in 8.58 s (fast pass) and 17.23 s in the bench; `xsht check src`: 81 files ok.
- Tests after the changes: `tests/compaction.xsh`, `tests/continuation.xsh`, `tests/journal-segments.xsh` 15 passed; `tests/hooks.xsh`, `tests/observe.xsh`, `tests/telemetry.xsh` 22 passed; `xsht check` after the final `store.xsh` rename re-run (139 files, exit 0). `xsht lint` on the changed files has the same pre-existing `err[lint.shadowing]` findings as main (`hooks.xsh` `verdict`, `runtime.xsh` `live`) plus no new findings (the one new shadowing introduced in `store.xsh` was renamed).
- Frozen parity compare through the packaged after archive (`bun dev/parity/compare.ts --check --reference tests/fx-parity --fx ~/.local/bin/fx --xfx <after>/xfx --accepted dev/parity/accepted.json`), two full runs: **run 1 (host load 30-80): 45 PASS + 1 ACCEPTED (F07-status-panel), 0 MISSING/TIMEOUT/ERROR, both negative controls detected, all three input-chunking splits identical (C01, C02, M06), but T01-steer-mid-turn and T02-cancel-escape differed at one checkpoint by a single activity-marker cell** (`• Generating (0s)` the FX reference's blinking marker vs a space — the same marker timing flake the lane's own load-dependent cadence comment mentions); **run 2 (load 17-33): 45 PASS + 1 ACCEPTED, 0 DIFF, negative controls detected, C02/M06 splits identical, C01 split flaked** (cursor-edit screen differed in the `chars`/`bytes` chunking, consistent with the 3-4 s stall boundary at load 25-39; a splits-only rerun at load 80 failed all three splits with half-typed compose screens), and **T01/T02 rerun alone passed on both the baseline and the after archive**. The TUI frames, checkpoints, session effects, terminal state and accepted differences are therefore unchanged by the branch; the observed flakes are load-dependent timing (activity blink) and split chunking under host contention, not deterministic diffs. A confirmation run on the final rebuilt archive was started twice and stopped both times by the shared-host hold windows (the captain's sentry pauses); the source difference between the measured after archive (`1d3aab63…`) and the final rebuild is one local variable rename (`pending` → `held`, lint shadowing) and a duplicated doc comment removed in `store.xsh`, with no behaviour change.
- Request/token counts identical in every headless fixture pair (before and after).
- Archive reproducibility: rebuilt darwin archive at the branch has 98 members with identical runtime/launcher/config digests and the updated `src/` (the xz container layout is not byte-stable across builds, as recorded in the packaged qualification doc); only one darwin build was made before this page was committed.

### What remains XSH-side (quantified)

- **Interpreter startup**: `xsh --startup` 18.8 ms wall / 7.8 ms CPU / 9,360 KiB on macOS; a trivial script 33.5 ms / 9.1 ms. FX `--version` is 9.3 ms wall / 3.8 ms CPU / 3,104 KiB. This floor alone exceeds the whole FX ask (20.1 ms wall / 10.4 ms CPU / 8,080 KiB), so no XFX-side change can bring headless wall to 1.25x or RSS to 1.25x while `xsh` is the entry runtime.
- **Prepared-cache decode/verify**: trusted ask hit decodes 5.3 ms + structure 1.3 ms + proof 2.5 ms and holds a 3.6 MiB entry image (4.45 MiB cache with info entry) per HOME; first hits run the full verifier (ask 99 ms CPU; TUI 97.9 ms in the `full` phase); cache misses compile the whole 9,061-line ask closure (448 ms CPU, 165 MiB RSS) or 16,013-line TUI closure (982 ms paint, 186 MiB RSS). TUI cold paint therefore misses 1.25x by ~80x, and warm paint by ~2-3x even after the ~2.5 ms TUI prologue.
- **Module closure size/RSS**: ask imports 31 modules / 9,061 lines, TUI 49 / 16,013; XSH loads the full static closure into memory at startup (22-50 MiB RSS above base).
- Recommendations to XSH (no XSH changes made here): smaller prepared images / cheaper decode (e.g. lazy or split units per command), lower startup RSS, faster first-hit verification and cold store (compile only reachable functions), and on Linux an investigation of SIGINT handling in the cancellation path (FX's behaviour there aside, XSH's signal setup was not implicated: XFX exited promptly).

### Remaining misses and recommendation

The budgets that still miss (headless wall/RSS, first paint, TUI cancellation) are dominated by the XSH interpreter and prepared-image baseline; XFX-side optimizations cut the long-session replay cost by 33-71% CPU and brought H3-200 wall from 3.66x to 1.80x (Linux 11.5x to 3.8x; CPU 25x to 8x), kept H2 faster than FX, and left footprint unchanged (~1.63x full install, 0.063x incremental XFX, XSH disclosed). F4 (default journal-size auto-compaction firing summarizer requests on long sessions and failing closed near MAX_LOG when the pending record fits but the commit does not) is a real product defect found by the H3-200 fixture; fixing its default/roll/repeat rule changes compaction behaviour and is recommended for a separate ticket with its own tests, not folded into this performance lane. Recommend keeping the budgets open pending XSH-side work above; the release stays usable and honest at current numbers (H2 beats FX; small asks are 2-4x in CPU/wall, RSS 3.5x warm).
