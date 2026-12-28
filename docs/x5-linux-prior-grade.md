# X5 Linux prior-grade evaluator variant

This note records the Linux-adapted evaluator variant for the frozen 100-case X1–X3 prior grade (65 X2 cases plus 35 X3 cases) and its qualification on Linux arm64 in the local ctrs Docker VM. The frozen evaluator and closing/conformance files on `main` are unchanged; the variant lives under `dev/linux/` on the isolated branch `qual/linux-prior-grade` (base `a938e97`, src tree `6e86745`, XSH pin `release-12ec751eb459b63b7dc98f3336f4f07507a530ba`, XMCP module archive `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a`).

## Acceptance (coordinator decision, 2026-12-28)

Adopted as the **Linux prior-grade evidence for X5**: the Linux evaluator digest `e912073ee6fd9ea8a8366e825e098769302d71282ec348d59be0b2cf2886ad5a` and corpus `ab2fbd98724e7e26b94ff0f1faec484f929837d2db8bb66992f0dedebc040a4d` are recorded alongside the frozen macOS evaluator (whose files, digests and projections are untouched). Acceptance conditions met: **100/100 prior cases native, zero differing**, the equivalence/substitution table below, and the frozen evaluator/closing/conformance files unmodified (`git diff 6dc10ba..8601476` touches only `dev/linux/` and docs). Unifying the two evaluators into the single frozen file is **deferred to a future intentional checkpoint** (if ever); the frozen macOS evaluator stays the X1–X3 oracle for macOS.

X5 Linux arm64 is complete on this evidence: full suite 117/117, X4 closing 77/77, X6 closing 17/17 (recorded at `a938e97`), prior grade 100/100 (this note). Native Linux x86_64 remains to run on an x86_64 host; it is prepared offline on branch `qual/linux-x64-prep` ([x86_64](#x86_64-prepared-offline-not-yet-run), `dev/linux-qual.sh --target x86_64-linux-musl` then `dev/linux/run-grade-linux.sh`).

## Result

**100/100 prior cases native and matched; zero differing cases.** Report:

| field | value |
| --- | --- |
| subject (graded commit, `git rev-parse HEAD` at run) | `05c982b0664bf31ec6f41a42eca6ef772def7573` |
| staged tree commit | `2e377b8999af8a23b9c288b78ad20b8c835a5d58` |
| evaluator digest | `e912073ee6fd9ea8a8366e825e098769302d71282ec348d59be0b2cf2886ad5a` |
| corpus digest | `ab2fbd98724e7e26b94ff0f1faec484f929837d2db8bb66992f0dedebc040a4d` |
| report sha256 | `6d4afb693944889d8acf49155a9198070e61da8683d18e2e32adb0ea39d4528d` |
| cases | 100 (100 unique profile:id pairs) |
| outcome / expected / observed | 100 `native` / 100 `matched` / 100 `matched` |
| empty reason / non-applicable / artifact≠reference | 0 / 0 / 0 |

Per stage: the 8 vertical rows are three-way equal (`loopback.vertical(built FX)` == `loopback.vertical(installed FX)` == `loopback.vertical(sandbox-exec-linux, tree/src/main.xsh, runtime, modules)`); `headless-linux.ts` matches all 57 `dev/projections.json` entries exactly (including `sessions:disk-full`, `usr-cli:*`, permissions, tools, sessions, provider and turn rows); `x3-linux.ts` matches all 35 `dev/x3-projections.json` entries exactly (4 MCP, 20 ACP, 11 usr-acp rows). Profile counts in the report: acp 20, fx 12, usr-acp 11, sessions 10, permissions 8, provider 8, tools 6, turn 5, usr-cli 5, mcp 4, omlx 3, openrouter 3, gateway 3, opencode 2. The frozen `units.json`/`plan.json` ordered 100 case ids are all present; `projections.json` (57) and `x3-projections.json` (35) are consumed unchanged as the oracle and `vertical` (8) stays a constructed parity oracle.

Environment: `docker --context ctrs`, `alpine:3` (`sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e`, Alpine 3.25.1 aarch64), kernel `7.3.7` aarch64, 17 CPUs, `--init --security-opt seccomp=unconfined`, `apk add --no-cache bash git nodejs procps strace gcc musl-dev linux-headers tar findutils`. `procps` supplies GNU `ps` (`lstart=`) for the pinned usr bridge's process checks; `bash` supplies `/bin/bash` for FX shell options; Node is v26.15.1 (`nodejs` package in the image, LTS). The unconfined seccomp profile is required only so the sandbox helper can create unprivileged user and mount namespaces; default Docker seccomp refuses `unshare(CLONE_NEWUSER|CLONE_NEWNS)` (bubblewrap failed the same way) and Landlock is unavailable in this kernel (`landlock_create_ruleset` returns `ENOSYS` even unconfined).

Reproduce at the graded commit (later docs-only commits leave the evaluator/corpus digests and 100/100 result unchanged, while the report's `subject` and report sha256 track that commit):

```
git checkout 05c982b0664bf31ec6f41a42eca6ef772def7573 && dev/linux/run-grade-linux.sh
```

Re-verified on the merge commit `36aac50d039023206b598c53896bd7df45dfc0b3` (rebased over `6dc10ba`; only `dev/linux/` and docs differ from the graded commit): `dev/linux/run-grade-linux.sh` → `evaluator=e912073e… corpus=ab2fbd98… cases=100 native=100`, report sha256 `65b75327aaebe27c2653f85780f637e65b7df784ce3e79227457dd1726abe60f`, report `outcome: native` / `observed: matched` for all 100 rows, zero artifact≠reference, zero reasons.

The runner stages `git archive HEAD` into `.work/tmp/linux-prior-grade/aarch64-linux-musl/tree`, mounts a private `.work` carrying the pinned XSH runtime, the static Linux FX oracle, node/usr and gcc, builds `dev/linux/sandbox-exec-linux` via `dev/linux/build-sandbox.sh`, and runs `dev/linux/verify-linux.xsh` -> `dev/linux/grade-linux.xsh` in `alpine:3` with `--security-opt seccomp=unconfined`. The grader output is `grade-report.json` (`sha256 6d4afb693944…`), `grade.err` holds the loopback timing lines only. `run-grade-linux.sh` is invocation plumbing and is not hashed into the evaluator/corpus digests, mirroring `dev/linux-qual.sh`.

## Variant files (all additive; frozen files untouched)

| file | role |
| --- | --- |
| `dev/linux/grade-linux.xsh` | `dev/grade.xsh` mirror: Linux host/digest assertions, Linux sandbox helper, Linux drivers, variant digest formula |
| `dev/linux/verify-linux.xsh` | `dev/verify.xsh` mirror launching `grade-linux.xsh` |
| `dev/linux/loopback-linux.xsh` | `dev/loopback.xsh` mirror; reads frozen `dev/fixture.sb`, passes same `-D` params and forbid restriction |
| `dev/linux/headless-linux.ts` | `dev/headless.ts` mirror; Linux sandbox path, Linux `diskFull`, `consumer-linux.ts` driver |
| `dev/linux/x3-linux.ts` | `dev/x3.ts` mirror; Linux sandbox path in `subject()` and consumer wrapper template, frozen `x3.sb`/`consumer.sb` |
| `dev/linux/consumer-linux.ts` | `dev/consumer.ts` mirror; `consumer-run-linux` wrapper and frozen `fixture.sb` path |
| `dev/linux/consumer-run-linux` | `dev/consumer-run` mirror invoking `sandbox-exec-linux` |
| `dev/linux/sandbox-exec-linux.c` | Linux sandbox helper: parses the frozen Seatbelt S-expressions, builds a private user/mount-namespace chroot, drops capabilities, applies seccomp kills, execs in place |
| `dev/linux/sandbox-exec-linux` | shim resolving `.work/tmp/sandbox-exec-linux` |
| `dev/linux/build-sandbox.sh` | compiles the helper into `.work/tmp/sandbox-exec-linux` |
| `dev/linux/run-grade-linux.sh` | arch staging/run wrapper (`--arch auto|aarch64|x86_64`) |
| `dev/linux/grade-linux-x64.xsh` | x86_64 mirror of `grade-linux.xsh`: Linux x86_64 host/digest assertions, same drivers and digest formula over the x86_64 file list |
| `dev/linux/verify-linux-x64.xsh` | x86_64 mirror of `verify-linux.xsh` launching `grade-linux-x64.xsh` |
| `dev/linux/headless-linux-x64.ts` | x86_64 mirror of `headless-linux.ts`: `diskFull()` reads and asserts the x86_64 runtime in `TMPDIR` |

`grade-linux.xsh` checks `git ls-tree -r HEAD -- src` on the staged tree exactly as the frozen grader does (all `.xsh`, `src/main.xsh` mode `100755`), builds modules with the frozen `dev/modules.xsh`, and hashes the frozen `dev/*.xsh`, `dev/*.ts`, `dev/*.sb`, `dev/*.json`, `dev/consumer-run` and repo files unchanged. Its evaluator formula is `sha256(xsh_runtime_digest + sha256(grade-linux.xsh) + sha256(verify-linux.xsh))`. Its corpus formula is `sha256(built + release + interpreter + xsh_runtime_digest + sha256(each frozen dev file) + sha256(each dev/linux file except run-grade-linux.sh) + sha256(bootstrap/buildlib-tasks, bootstrap/buildlib-tasks.lock, conformance/x3/xmcp-modules.zip, xsht-config.ini, sources.lock.json))`, where the frozen dev list is the same 19 entries as `dev/grade.xsh` (`loopback.xsh`, `plan.json`, `units.json`, `fixture.sb`, `headless.ts`, `observations.ts`, `consumer.ts`, `consumer-run`, `projections.json`, `x3.ts`, `x3.sb`, `consumer.sb`, `modules.xsh`, `hillclimb.xsh`, `x3-projections.json`, `verify.xsh`, `review.xsh`, `campaign.xsh`, `controls.xsh`) and the Linux list is `grade-linux.xsh`, `verify-linux.xsh`, `loopback-linux.xsh`, `headless-linux.ts`, `x3-linux.ts`, `consumer-linux.ts`, `consumer-run-linux`, `sandbox-exec-linux`, `sandbox-exec-linux.c`, `build-sandbox.sh`.

## Per-platform digests

| artifact | frozen macOS arm64 (Darwin evaluator) | Linux aarch64 variant (this qualification) |
| --- | --- | --- |
| built FX (`source`, `.work/wt/fx/zig-out/bin/fx`) | `6f7d2cdffa520492f4d9286189deed46c286c855e2ac23f0fd871c2ddaad8c10` | `264d3149fb27f51eda8274bcca3e8280b6803f36d9abae4a431930da4f8fe8cd` |
| installed FX (`~/.local/bin/fx`, `release`) | `dd461d7fc59a1bb9c5ce2be2c2da88ded36b106a4bdcb491d6a39305dfb67597` | `264d3149fb27f51eda8274bcca3e8280b6803f36d9abae4a431930da4f8fe8cd` |
| Node interpreter (`~/.local/bin/node`) | `dd4bddbcbdb164dad81b35c610223711f43b3ff77c6c93115eb1dfa54aed1c13` | `635307e0f6c73b079833bff421a01c2c5ab7cad821e229947820fb125309a1e0` |
| XSH runtime release | `e8b9e337bd7b75e2fe2e7a88faad4620fb7ffe444a32af971cbd27a743ea70a7` (`aarch64-apple-darwin`) | `bdf6f05f73173a90b2373b4a9ed38139b482fdeca7a2f023bfbc199a81f71fc4` (`aarch64-linux-musl`, checked against `bootstrap/buildlib-tasks.lock`) |
| XMCP module archive | `96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a` | same |
| usr bridge commits | `2a726988` (headless supervisor), `49d88f95` (x3 consumer) | same |
| evaluator digest | `cdb62079…` / `219e01cf…` on their frozen checkpoints (the frozen formula hashes the same dev files) | `e912073ee6fd9ea8a8366e825e098769302d71282ec348d59be0b2cf2886ad5a` |
| corpus digest | platform-dependent frozen corpus digests recorded on main | `ab2fbd98724e7e26b94ff0f1faec484f929837d2db8bb66992f0dedebc040a4d` |

The Linux FX oracle is the static aarch64-linux-musl build from fx `0db4188985` (`zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-musl -Dcpu=baseline+aes+sha2`, 15,367,064 bytes) copied to both the built and installed paths; the runner fails if the `--fx` input digest is not `264d3149…`. The node digest is the `/usr/bin/node` binary from `apk add nodejs` in the pinned `alpine:3` image (`sha256:deacde40308b…`, Node v26.15.1); if the alpine tag or package changes, the grade fails closed on the digest assertion as the frozen evaluator does for macOS node.

## x86_64 (run on threadripper, 2026-12-28)

**Result: native Linux x86_64 is qualified.** On threadripper (`Linux x86_64`, 32 cores, load 13–40 during the runs, alpine:3.25.1 container):

- **Suite and closing sets at `9cda187`** (`dev/linux-qual.sh --target x86_64-linux-musl`, native host): `xsht check src tests dev` ok; `xsht test --jobs 4` **121 passed, 0 failed, 0 skipped**; X4 closing **77/77 native**, `test_status` 0, evaluator `219e01cf80ade160867f7e5d4da72de14357d802a25c04979f8c83194b1750e8`, corpus `c8c78516c4249404f28f173e8c374b72783e37f6a0569dce27947a88da71a49f`, report sha256 `b28070374b9a1dd2682b95e1a838506c82cdfb3033f834a8f07744c38909a26e`; X6 closing **17/17 native**, `test_status` 0, evaluator `7c8df9c010c817cf48ca51174e371d2a95c5115057bd5cd09459b806b377b118`, corpus `1d0c8cdc90de48f8f14e7835a37be9c719b98f35e3283d05423b682b165f3cf9`, report sha256 `d2b8632d32121d2c51fb9bd52f3f49dfce6afd729276a0a4d677d32264b05092`.
- **Prior 100-case grade at `24446b4`** (`dev/linux/run-grade-linux.sh --arch x86_64 --image alpine:3.25.1`): **100/100 prior cases native and matched, zero differing** — evaluator `e7388ceaba44f678ba97b5e0ebee3e4386308ccc2ef1b89f9541c212105603e5`, corpus `7108e45f74be0ea85ed3cb30accd909e296d455b2cfeb715671cbbbfd81dd13b`, report sha256 `92ed05aeaa80853ac23c7c6dda599a69c0120215f6b83df85e752fd1114d028c` (subject `24446b4194d42cffcf8d918dc7054156eaa60e62`, 29,031 bytes; all 100 rows `outcome: native`, `observed: matched`, no reasons, no artifact≠reference).

Three host-side things had to be right, all fixed in the runner or recorded here (no frozen or arm64 file changed):

- **Image pin `alpine:3.25.1`.** `alpine:3` / `alpine:3.25` now resolve to 3.25.2, whose `nodejs` package builds a different `/usr/bin/node` (`49c55c9e…` instead of the recorded `53c16a51…`), so the node digest assertion fails. Pass `--image alpine:3.25.1` (the same release the arm64 ctrs run used).
- **Container git ownership.** The container runs as root over bind mounts owned by the invoking user (`/tree` and the read-only usr checkout). `dev/linux/run-grade-linux.sh` now runs `git config --system --add safe.directory '*'` inside the container before grading (`24446b4`; earlier attempts `ab09cd7`/`d4a7b3f` tried process env, which xsh's `run.text` does not forward to the node driver).
- **usr promisor objects.** The host `~/repos/usr` is a blob:none partial clone mounted read-only into the container; `git -C usr archive <pin>` inside the container cannot lazily fetch. Warm the two pinned commits once on the host before grading (`git -C ~/repos/usr archive 2a7269884d8b01d453c65205d27b83fb2aea9dcb >/dev/null` and the `49d88f95…` pin), after which the read-only mount works.

The section below is the preparation notes kept for hosts that have not run it yet.

- `dev/linux/grade-linux-x64.xsh`, `dev/linux/verify-linux-x64.xsh`, `dev/linux/headless-linux-x64.ts`: x86_64 mirrors of `grade-linux.xsh`, `verify-linux.xsh`, `headless-linux.ts`. The grader asserts a Linux `x86_64` host, target `x86_64-linux-musl`, the x86_64 FX oracle digest, the x86_64 node digest and the x86_64 XSH runtime digest (checked against `bootstrap/buildlib-tasks.lock`); `diskFull()` reads the x86_64 runtime from `TMPDIR`. Its evaluator formula is `sha256(xsh_runtime_digest + sha256(grade-linux-x64.xsh) + sha256(verify-linux-x64.xsh))`; its corpus formula is the arm64 formula with the x86_64 FX, node and runtime digests and the x86_64 Linux file list (`grade-linux-x64.xsh`, `verify-linux-x64.xsh`, `loopback-linux.xsh`, `headless-linux-x64.ts`, `x3-linux.ts`, `consumer-linux.ts`, `consumer-run-linux`, `sandbox-exec-linux`, `sandbox-exec-linux.c`, `build-sandbox.sh`).
- `dev/linux/run-grade-linux.sh`: `--arch auto|aarch64|x86_64` (default from `uname -m`: `arm64`/`aarch64` -> aarch64, `x86_64` -> x86_64), with a per-architecture table for target, FX oracle digest, XSH runtime digest (read from `bootstrap/buildlib-tasks.lock` and checked before staging) and verify script. `--context` defaults to `$DOCKER_CONTEXT`, else `ctrs` on aarch64 (unchanged) and the current docker context on x86_64; on an x86_64 host `alpine:3` pulls the x86_64 image. The x86_64 default FX path is `.work/tmp/linux-x5/x86_64-linux-musl/fx-linux/bin/fx`.
- `dev/linux-qual.sh --target x86_64-linux-musl` was already target-aware (xsh digest `b45f096f…` from the lock, xsht digest `611766be…` from its release `.sha256`); its staging, paths and generated run script were verified offline with a stub docker.

### x86_64 digests (expected table from preparation; the observed values match: FX `4671032e…`, runtime `b45f096f…`, xsht `611766be…`, node `53c16a51…`, evaluator `e7388cea…`, corpus `7108e45f…`)

| artifact | x86_64 value | source |
| --- | --- | --- |
| FX oracle (`--fx`) | `4671032e17054153e7bef80e51d191e8f3994d35c156d9d4a5e158825f853cc5`, 18,382,200 bytes | static build of fx `0db4188985` with zig 0.17.1: `zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline` |
| XSH runtime (`x86_64-linux-musl`) | `b45f096f9ef065e94fb0ab8650437fc42a529ec2dfc43b5434a0268946285dfa`, 31,235,432 bytes | `bootstrap/buildlib-tasks.lock`; asset `.work/tmp/xsh-release-12ec751eb…-x86_64-linux-musl` |
| xsht (`x86_64-linux-musl`) | `611766bed8f86dac0ed4cc156fe37b1f6f015eb1e4c4c3ead9c1824285f7f807`, 44,678,504 bytes | `.work/tmp/xsht-release-12ec751eb…-x86_64-linux-musl.sha256` (checked by `dev/linux-qual.sh`) |
| Node interpreter (`~/.local/bin/node` -> `/usr/bin/node`) | `53c16a51d14c5d1fcb5d15cd64056afdf83ed352cc45b08763c80fdec5acafb4`, 61,497,784 bytes | `/usr/bin/node` extracted from the `nodejs-26.15.1-r0` x86_64 apk of Alpine v3.25; computed offline from the apk (the same extraction reproduces the arm64 `635307e0…`), not yet observed on an x86_64 host |
| evaluator digest | `e7388ceaba44f678ba97b5e0ebee3e4386308ccc2ef1b89f9541c212105603e5` (expected) | `sha256(xsh_runtime_digest + sha256(grade-linux-x64.xsh) + sha256(verify-linux-x64.xsh))` |
| corpus digest | `7108e45f74be0ea85ed3cb30accd909e296d455b2cfeb715671cbbbfd81dd13b` (expected) | corpus formula with the x86_64 FX, node and runtime digests and file list |

The arm64 oracle was built with `-Dcpu=baseline+aes+sha2`. Zig 0.17.1 has no `sha2` CPU feature for x86_64 (`unknown CPU feature: "sha2"`; the x86_64 names are `aes` and `sha`), so the x86_64 oracle uses `-Dcpu=baseline`: it runs on any x86_64 host and performance is out of scope. fx's own x86_64 release CPU (`x86_64_v3+adx+aes+pclmul`) and `+aes+sha` were not used so the oracle does not depend on AVX2/ADX/SHA-NI. Rebuilding the arm64 oracle the same way from a different checkout path reproduces `264d3149…` byte-identically.

### Run on an x86_64 host

The host needs: Linux x86_64, `bash`, `git`, `tar`, `xz`, `docker` able to pull `alpine:3` (the container installs `bash git nodejs procps strace gcc musl-dev linux-headers tar findutils` with `apk`), ~3 GB free disk, at least 4 CPUs. In a checkout of branch `qual/linux-x64-prep`:

1. Put the pinned assets in `.work/tmp` (or an `ASSET_DIR` with the same layout): `xsh-release-12ec751eb…-x86_64-linux-musl`, `xsht-release-12ec751eb…-x86_64-linux-musl` with its `.sha256`, and `xsh/stdlib`. Put the FX oracle at `.work/tmp/linux-x5/x86_64-linux-musl/fx-linux/bin/fx` — copy the prebuilt binary or build it from fx `0db4188985` with `zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl -Dcpu=baseline` and check sha256 `4671032e…`.
2. Native check, test suite and frozen X4/X6 closing sets:

```
dev/linux-qual.sh --target x86_64-linux-musl
```

3. Prior 100-case grade in `alpine:3` (on an x86_64 host `--arch x86_64` is the `uname -m` default and `--fx` is the default x86_64 path):

```
dev/linux/run-grade-linux.sh --arch x86_64 --fx .work/tmp/linux-x5/x86_64-linux-musl/fx-linux/bin/fx
```

Observed: `closing x4: 77/77`, `closing x6: 17/17`, `121 passed; 0 failed; 0 skipped`; grade `evaluator=e7388cea… corpus=7108e45f… cases=100 native=100` (see the result above). Record the `grade-report.json` sha256, the evaluator/corpus digests and the container's `/usr/bin/node` digest in this section. The grade fails closed (before computing the corpus) if the alpine tag or package yields another node digest; record that digest in `NODE_SHA` of `grade-linux-x64.xsh` and recompute the expected corpus digest. None of these numbers exist yet — x86_64 has not run.

## Equivalence and substitution table vs the frozen macOS evaluator

| frozen macOS evaluator | Linux variant | equivalence / substitution argument |
| --- | --- | --- |
| `dev/grade.xsh` asserts Darwin built/installed FX and node digests and runs `loopback.vertical(p"/usr/bin/sandbox-exec", …)`, `dev/headless.ts`, `dev/x3.ts` with `/usr/bin/sandbox-exec` | `dev/linux/grade-linux.xsh` asserts the Linux aarch64 FX oracle (`264d3149…`) for built and installed, the installed node digest (`635307e0…`), and runs the same stages with `dev/linux/sandbox-exec-linux` and Linux drivers | frozen oracle data (`units.json`, `plan.json`, `projections.json`, `x3-projections.json`, `modules.xsh`, `verify.xsh`) unchanged; digest assertions are the platform substitution; same 100 case ids and expectations |
| `/usr/bin/sandbox-exec` with `dev/fixture.sb`, `dev/x3.sb`, `dev/consumer.sb` | `dev/linux/sandbox-exec-linux` parses the same frozen S-expression profiles (`-f` and inline `-p` fault/restriction text) and builds a private user+mount namespace with a fresh tmpfs root, bind mounts, capability drop, and in-place `execv` of the subject | same pid/process-group/signal semantics as `sandbox-exec` execing the subject (cancel/reap SIGINT/SIGKILL and ACP SIGTERM tests pass unchanged); only allow-listed binaries are visible/executable and data mounts are `noexec` |
| `(allow file-read* …)` literals/subpaths | read-only bind mounts of the resolved sources at the same absolute paths | default-deny visibility in the tmpfs root; `/usr/lib` also maps `/lib` (Alpine musl loader/libc location), `/private/etc` maps `/etc`, `/System` and `/opt/homebrew/lib` are absent |
| `(allow file-write* …)` literals/subpaths | read-write bind mounts for `state`, `home` (where the profile allows it), `/dev/null`; everything else read-only | fixture profile writes only `state` + `/dev/null`; x3/consumer allow `home` too; same writable set |
| `(deny file-write* (literal note) (with send-signal SIGKILL))` / `(deny file-read* (literal note) …)` (loopback forbid) | read-only bind of the real note (write fails `EROFS`) / 000-mode placeholder bind (read fails `EACCES`); if the note does not yet exist the overlay is skipped | the projections that exercise note denial (`permissions:*`, `tools:read-only`, loopback `Denied`/`Invalid`) assert the application's own `tool_permission_denied` / `policy_denied` projection before any OS access; the mount still enforces the denial as a kernel backstop where the file exists. Only the reported signal/errno differs from Seatbelt's SIGKILL; no projection asserts a sandbox death |
| `(allow process-exec (literal …))` | only the allow-listed literal binaries are bound executable; library dirs remain mappable; data/subpath mounts are `noexec` | `fx`, `node`, `/bin/sh`, `/bin/bash`, `/bin/ps`, wrapper and anything else are visible only if listed; executing an unlisted binary fails (`ENOENT` in the fixture probe) |
| `(deny process-fork (with send-signal SIGKILL))` / `(allow process-fork)` | allow = no filter; deny = seccomp kill on `clone` without `CLONE_THREAD`, `clone3`, `fork`, `vfork` (thread creation stays allowed as on Darwin); kernel reports SIGSYS | no projection asserts the fork-kill signal itself; process creation is still denied and killed before the syscall |
| `(allow network-outbound (remote tcp (param "endpoint")))` | shared network namespace, no endpoint-only packet filter | Linux cannot filter TCP destinations without a packet filter or a netns that would break the fixture loopback listener; no projection tests non-endpoint sandbox denial, and FX still refuses non-loopback provider URLs at the application layer (`omlx:loopback-only`, `provider:rejected-credentials`) |
| fault policy `(deny network-outbound (with send-signal SIGKILL))` (`sessions:crash-before-submit`) | seccomp kill on `connect`; a small monitor parent re-raises SIGKILL when the child dies by SIGSYS | keeps the frozen projection `["SIGKILL","turn_pending",1,0]` bit-for-bit; the journal is `turn_pending` before the connection, exactly as on macOS |
| Darwin `(allow sysctl-read file-read-metadata mach-lookup file-map-executable)`, `(allow signal)` | ignored/absent for Darwin-only `mach-lookup`; metadata and signal behavior are unrestricted by the Linux sandbox; libraries stay mappable | platform equivalents; no projection depends on Mach lookups |
| macOS system paths `/usr/lib`, `/System`, `/dev`, `/private/etc` | `/usr/lib` + `/lib`, `/etc`, individual `/dev` devices (`null`, `zero`, `full`, `random`, `urandom`, `tty`) with `/dev/null` writable | maps the Darwin system-file allowances to the Linux filesystem layout; no other host paths are visible |
| Darwin runtime resolves its executable via `_NSGetExecutablePath` and handles paths via fds; no procfs | `/proc` is bind-mounted read-only (with submounts) because Linux runtimes and child processes resolve `/proc/self/exe`, `/proc/self/fd`, and xsh `tempdir` through procfs; a fresh procfs cannot be mounted in an unprivileged user namespace | required for correctness (a per-pid `/proc/self` bind broke child xsh `fs-root-path` during MCP tests); this is the widest substitution — it exposes read-only container procfs metadata, unlike Seatbelt. No projection tests procfs denial |
| `diskFull()` runs `docker --context ctrs run … strace -e inject=renameat:error=ENOSPC:when=1` inside a nested container (`--network none --read-only --user 65534`, image `sha256:5506…`) | runs the same pinned Linux XSH runtime (`bdf6f05f…` digest assertion kept) directly under `strace -f -e trace=renameat -e inject=renameat:error=ENOSPC:when=1` with a local `TMPDIR` disk profile | same ENOSPC fault, same stderr regexes (`session write`, `renameat(.*"log.jsonl".*ENOSPC.*INJECTED`), same exit/log assertions and `sessions:disk-full` projection; the grader already runs in a Linux container and nested docker is unavailable inside ctrs |
| `dev/consumer-run` wraps `/usr/bin/sandbox-exec` | `dev/linux/consumer-run-linux` wraps `sandbox-exec-linux` with the same `-D` params and frozen `fixture.sb` | identical consumer qualification (`usr-cli:*` rows passed) |
| `TMPDIR` under the staged `.work/tmp` host bind | container-local `/tmp` in `run-grade-linux.sh`, with the pinned XSH runtime copied there for `diskFull` | avoids host bind-mount write latency that made 3 s/6 s frozen timeouts flaky in the VM; no projection depends on the temp path; modules cache is built under the same local `TMPDIR` |

### Platform findings handled during qualification (no projection edits)

- Default ctrs Docker seccomp blocks `unshare(CLONE_NEWUSER|CLONE_NEWNS)`; the Linux runner passes `--security-opt seccomp=unconfined`. Landlock is compiled out/absent (`ENOSYS`), so a userns+mountns helper is used instead of a Landlock helper. Bubblewrap works only with the same seccomp relaxation; the single-process namespace helper was chosen to keep pid, process-group and signal behavior faithful to `sandbox-exec` execing the subject.
- Running test homes and journals under the ctrs host-bind `.work/tmp` caused occasional 2–3 s per-invocation write spikes that exceeded the frozen 3 s `waitFor` and 6 s subject timers; moving `TMPDIR` inside the container fixed the latency (`--version` ~0.04–0.2 s, full ask ~0.08–0.45 s, vertical sandboxed asks ~0.02–0.45 s) and the grade then passed without changing any frozen timeout or expectation.
- Binding only `/proc/<subject-pid>` at `/proc/self` exposed `/proc/self/exe` for the subject but gave child processes the parent's fd table; MCP child xsh `tempdir` failed with `fs-root-path: No such file or directory`. Binding host `/proc` read-only gives each process its own `/proc/self` and fixed the MCP tests.

## Decision (recorded)

Adopted as the Linux prior-grade evidence for X5 by the coordinator (2026-12-28). The frozen macOS evaluator and frozen projections stay untouched as the accepted X1–X3 oracle and closing corpus. A single cross-platform evaluator is deferred to a future intentional checkpoint; if it is ever folded in, the network-namespace sharing, the read-only `/proc` bind, the `EROFS`/`EACCES` note-deny signalling and the `--security-opt seccomp=unconfined` requirement listed above must be decided explicitly at that checkpoint.
