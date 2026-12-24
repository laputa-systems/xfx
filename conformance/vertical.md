# Vertical proof on Darwin arm64

Use the pinned tools and FX checkout in the roadmap. Set X1_USR to a clean checkout of joshuarli/usr faa7bfd9fe6e23779552e608a4607b66e3117f02 with its bootstrap runtime. The default is the local review lane. Keep the coordinator checkout and bridge records private. The application itself uses only XSH.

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
