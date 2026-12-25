# Vertical proof on Darwin arm64

Use the pinned tools and FX checkout in the roadmap. The campaign tools use the immutable hillclimb distribution release `hillclimb-release-faa7bfd9fe6e23779552e608a4607b66e3117f02` in joshuarli/usr: `dev/hillclimb.xsh` verifies `hillclimb-faa7bfd9fe6e23779552e608a4607b66e3117f02.tar.xz` (13528 bytes, SHA-256 `d32342437c48a31659423af5dc31cdca470c33de1ab9a3860dffe8ac6589be75`), extracts it with XSH into `${XDG_CACHE_HOME:-$HOME/.cache}/xfx-hillclimb/<sha>` after checking the exact tree and file digests, and runs `tools/hillclimb/runner.xsh` through its `bootstrap/xsh-run` and runtime lock. Set `X1_HILLCLIMB_CACHE` to choose another cache directory or `X1_HILLCLIMB_ARCHIVE` to an absolute local archive. The default is the local review lane. Keep the coordinator checkout and bridge records private. The application itself uses only XSH.

Start in a clean coordinator checkout on main at the pre-product controller revision. Run `make check baseline`, then `make init` once. This creates disposable x1.git and x1-trust.git under .work/tmp. The controller is a Git snapshot of dev. The initial verification must see eight unsupported IDs. Save the base, controller and lease from the following operations.

```sh
make status next
make brief UNIT=vertical
make claim UNIT=vertical
make controls
```

The controls use a disposable mirror while the claim is held. They test the sandbox against a real subprocess attempt and unauthorized note access, attack the ledger and try to land an incorrect candidate. Work in a separate linked checkout based at the claim revision. Commit only src/vertical. Supply full commit IDs from that repository. Run the following from the coordinator.

```sh
make unit UNIT=vertical CANDIDATE="$head"
make replay FOCUS=tools:invalid-arguments CANDIDATE="$head"
make sweep CANDIDATE="$head"
make accept UNIT=vertical CANDIDATE="$head" LEASE="$nonce" REVIEW="$review"
make land UNIT=vertical CANDIDATE="$head" LEASE="$nonce" REVIEW="$review"
make sweep
make qualify REVIEW="$review"
```

Review requires an explicitly authorized independent read-only usr scout. The coordinator selects a completed session under .work/worker-bridge after checking its actual findings and unchanged checkout. The adapter checks the scope, termination and exact standalone approval line `APPROVE HEAD CONTROLLER` with both full IDs in that order. A candidate cannot provide these files. The bridge transport and record format are specific to this pilot. Recheck the accepted head in the private store before fast-forwarding the coordinator checkout. Reconcile an interrupted run with `make status`. Only after confirming the prior worker has stopped use `make recover UNIT=vertical LEASE="$nonce"`.

The host gate runs both FX oracles outside the candidate sandbox and checks real HTTP, receipts, files and process exit. The candidate runs under sandbox-exec with one loopback port, a temporary home, writes confined to private state and child creation denied. This is a local fixture gate for reviewed source. It makes no general host containment guarantee. A failed assertion aborts the entire sweep. Preserve the failed revision and rerun with the affected case as FOCUS. The score hashes canonical observations after equality checks on random IDs and file contents. New evaluator or runtime bytes require a fresh reviewed epoch.

## Accepted pilot

The [baseline](x1/baseline.json) belongs to a51836a6114a32d6eeaef2f52725276aca3833ba. The [accepted report](x1/accepted.json) belongs to 2b28e4adb1ff4457522c4523746e2ff7a52c5c15. Both files are unmodified Git blobs from the integration store. To verify the saved delta without scratch state, run from the XFX root after `make init` or `make controls` has extracted the pinned hillclimb artifact.

```sh
root=$PWD
cd "${X1_HILLCLIMB_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/xfx-hillclimb}/d32342437c48a31659423af5dc31cdca470c33de1ab9a3860dffe8ac6589be75" &&
sh bootstrap/xsh-run aarch64-apple-darwin bootstrap/xsh-runtime.lock tools/hillclimb/compare.xsh -- \
  "$root/conformance/x1/baseline.json" a51836a6114a32d6eeaef2f52725276aca3833ba \
  "$root/conformance/x1/accepted.json" 2b28e4adb1ff4457522c4523746e2ff7a52c5c15 --qualify
```

To exercise the product again in a clean current checkout with X0 prerequisites staged, run `make check baseline` and then the following. This runs the eight observations on both FX profiles and the checked-out XFX source. Treat a direct invocation as a local smoke check only. The runner supplies a clean detached checkout for admission and checks its identity and all residue afterward.

```sh
X1_ROOT="$PWD" XSH_MODULE_PATH="" XSH_PREPARED_CACHE=off \
  .work/tmp/xsh/target/debug/xsh dev/grade.xsh -- "$PWD" "$(git rev-parse HEAD)" ""
```

For a new transaction use the initial controller commit as main in a separate clone with the candidate available as a local commit. A new controller commit requires fresh independent approval. Keep actual bridge records private.

## Run one isolated turn

Use the pinned xsh with src/vertical/main.xsh. Provide a private HOME with .fx/settings.json following the settings record in dev/loopback.xsh. Configure omlx with a loopback HTTP base ending in /v1, auth type none and a selected model. Only individual simple filenames explicitly allowed under permission.read are readable, relative to the working directory, up to 16 KiB. The CLI does not start a provider. Use an authorized local fixture.

```sh
.work/tmp/xsh/target/debug/xsh src/vertical/main.xsh -- ask --json \
  --provider omlx --model "$model" --effort low --config max_agent_steps=2 -- "$prompt"
```

Supply `--resume SESSION_ID` before the prompt separator for a saved conversation. Session files are local to that HOME. The verifier adds its own host sandbox. Running the CLI directly does not install that sandbox.
