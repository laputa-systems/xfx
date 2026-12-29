# Bounded live qualification lane (owner-gated)

The [usr retirement corpus](https://github.com/joshuarli/usr/blob/main/docs/xfx-xd-retirement-corpus.json)
owns the qualification rows. Check `fleet/fleet decisions --repo joshuarli/usr --all`
from Stuff before resuming. Each route has a separate authorization boundary.

| Scope | Canonical usr record |
| --- | --- |
| OpenCode Go | [USR-302/opencode-go](https://github.com/joshuarli/usr/blob/main/work/decisions/usr-302-opencode-go.json) |
| Gateway | [USR-303/gateway](https://github.com/joshuarli/usr/blob/main/work/decisions/usr-303-gateway.json) |
| OpenRouter | [USR-304/openrouter](https://github.com/joshuarli/usr/blob/main/work/decisions/usr-304-openrouter.json) |
| Subscription sign-in | [USR-305/subscription-login](https://github.com/joshuarli/usr/blob/main/work/decisions/usr-305-subscription-login.json) |
| Live subscription qualification | [USR-306/subscription-live](https://github.com/joshuarli/usr/blob/main/work/decisions/usr-306-subscription-live.json) |

Keep staging offline. An absent record, a staged archive or a successful sign-in
grants no permission for a live call. Plan sharing requires explicit consent.
The original staging scope covered `FX-01`, `FX-02`, `FX-08`, `FX-17`, `PI-01`,
`PI-02`, `PI-03`, `PI-04`, `CX-01`, `CX-02`, `CG-07` and `XD-06`. The route
table below only lists direct coverage. A provider turn alone cannot establish
interactive harness integration (`FX-17`) or workflow parity (`CX-02`).

## One command

```sh
# stage only (no provider call): verifies the archive against usr's pin and prints the go command
integrations/live-qual/stage.sh --archive out/xfx-darwin-arm64.tar.xz --route opencode-go

# go: stages if needed, then runs one real worker turn through the usr bridge and the pinned artifact
OPENCODE_API_KEY=... integrations/live-qual/stage.sh --archive out/xfx-darwin-arm64.tar.xz --route opencode-go --go
```

`stage.sh` takes `--usr` (default `~/repos/usr`), `--namespace` (default
`.work/tmp/live-qual/<route>`), `--pin FILE` (default `<usr>/tools/sync/xfx.pin.json`)
and needs the usr XSH runtime already in `~/.cache/usr-xsh/<digest>` (any usr test or
`bootstrap/xsh-run` run populates it). The archive must be the host asset matching the
pin (the archives recorded in `docs/usr-worker.md` for the pinned XFX tree).

## Routes

| Route | Switch set in the scratch checkout | Token at go time | Ledger rows it feeds |
| --- | --- | --- | --- |
| `opencode-go` (default, the D7 live turn) | `subagent-bridge`, `xfx`, `xfx-worker`, `fx`, `fx-worker`, `opencode-go`, `openrouter`, `vercel-token-pass` | active OpenCode token from `opencode auth export opencode` (the runner writes the trusted `auth.json` and rewrites the scratch policy `authCommand` to `/bin/cat` it) | FX-01, PI-01, PI-04, CX-01, FX-08 (resume after the turn), XD-06 (D6 live evidence) |
| `gateway` | `subagent-bridge`, `xfx`, `xfx-worker`, `vercel-token-pass` | `VERCEL_TOKEN_PASS_API_KEY` in the caller environment (the bridge materializes it into a mode-0600 file outside the worker profile; the worker env never sees it) | FX-02, PI-02 |
| `openrouter` | `subagent-bridge`, `xfx`, `xfx-worker`, `openrouter` | `OPENROUTER_API_KEY` in the caller environment (same materialization) | PI-03 |

`subscription` is not in this runner: it needs the owner's ChatGPT sign-in consent
(CG-02, `xfx subscription login`) and the broker; `CG-06` (matched cohort comparison) and
`CG-07` stay gated on that.

## What one run does

`prepare.sh USR NS ARCHIVE` checks the archive SHA-256 against the usr pin and extracts
it to `NS/home/.local/share/buildlib/cache/xfx/<digest>/`, writing the
`NS/home/.local/bin/xfx` launcher. `live-turn.xsh USR NS ROUTE` (run through the usr
pinned XSH runtime) copies a usr checkout into the namespace, tunes only the scratch
`harnesses.json` switches for the route, writes a one-line scout scope (`attempt_limit: 1`,
`writable_paths: []`, brief "Reply with the single word READY"), starts the worker through
`subagent-bridge start` and the real bridge admission path, polls `status` (bounded 180 s),
reads the job record, receipt and `xfx observe --json --session <native id>`, scans the
whole namespace for the token (the only allowed hit is the trusted auth file), and writes
`NS/evidence.json` with the terminal state, acceptance claim, usage, native session and
canary count.

## Notes from the 2026-12-26 attempt

- The OpenCode Go weekly usage limit was reached during that attempt
  (`GoUsageLimitError`, weekly reset); check `opencode auth export` / the account's usage
  before saying go.
- `USR_ADMISSION=off`, `USR_BRIDGE_PARENT_ID=live-turn` and the pinned XSH cache are set
  in the runner's overlay, matching the D7 pilot reproduction
  (usr `docs/verification/xfx-xd-d7-pilot-2026-12-26.md`).
- The runner is a generalization of the 2026-12-26 disposable `live.xsh` (the same
  checks; PAYLOAD/DIGEST constants were unused and are removed).
