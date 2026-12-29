# Segmented session journal

A session keeps one durable journal under `sessions/v2/<id>/` that can grow without a cumulative lifetime limit. The active append target `log.jsonl` stays bounded by `MAX_LOG` (524288 bytes, `src/session/store.xsh`); when a settled record would not fit, the active segment is sealed into `segments/NNNNNN.jsonl` and a fresh active segment continues the session with the same identity and the next global sequence number. Compaction ([docs/compaction.md](compaction.md)) keeps the effective inference history bounded; segments keep the durable record history unbounded in lifetime while every individual file stays small and validated.

## On-disk layout

```
sessions/v2/<id>/
  log.jsonl              active segment (mutable, replaced atomically, mode 0600, at most MAX_LOG bytes)
  segments/000001.jsonl  sealed segment 1 (immutable once sealed)
  segments/000002.jsonl  sealed segment 2
  ...
```

`segments/` is created by the first roll. Sealed segments are numbered `1..N` contiguously in the order they were active; the active `log.jsonl` is the newest segment (number `N+1`). Sessions that never fill a segment have no `segments/` directory and keep the single-file shape byte-for-byte: their `log.jsonl` is segment 1 and no migration is needed. A rolled session reads as one journal.

## Records and sequence numbers

Every segment is newline-terminated JSONL in the v1 record format and begins with a `session_created` identity header (`v:1, seq, ts, kind:"session_created", id, workspace, role:"root", provider, model`). Segment 1's header is the original session creation record (`seq: 1`, original `ts`). Each continuation header carries the same identity fields and the next global `seq`; its `ts` is the roll time (a synthesized header in the missing-active crash window carries the last sealed record's `ts`).

`seq` increases by one per record across the whole session, headers included: if sealed segment k's last record has seq `S`, the next segment's header has seq `S+1` and its first record has seq `S+2`. There is no segment-local numbering and no sequence restart. `turn` continues across segments and counts completed turns (`turn_committed` and `turn_interrupted`); a compaction record's `through_seq` is the global `seq` current when it was recorded. `created` is the first header's `ts`; `updated` is the last record's `ts`.

Reads fail closed on: a missing or unexpected entry in `segments/` (a gap such as `000001` then `000003`, or a name that is not `NNNNNN.jsonl`), an oversized segment (> `MAX_LOG`), a torn segment (missing final newline), an empty or malformed record, a non-object record, a foreign `v`, a sequence gap, a negative `ts`, a missing or mismatched identity field in any header, an unknown kind, a mismatched turn, an out-of-range compaction, and a sealed segment that ends in a non-settled phase (`pending session segment`). `xfx observe --json` fails closed the same way for gaps, oversized segments, torn segments and malformed records.

## Roll trigger and ordering

A roll is decided before a record is appended and only while the session is settled (`phase == Ready`), never mid-turn:

- A settled `turn_pending` submission reserves room for the `turn_committed` record that follows (it is at least as large as the submission), so the turn's pending and committed records fit one segment: when `active + 2 * record > MAX_LOG`, the active segment is sealed first and the submission starts a fresh segment.
- A `turn_compacted` record rolls when `active + record > MAX_LOG`; compaction only exists in the settled phase.
- Mid-turn records (`effect_pending`, `turn_committed`, `turn_interrupted`, a re-ask submission after an effect) never roll: they fail closed with `session log exceeds limit` when they do not fit the active segment.
- A roll is refused before touching the filesystem when the record cannot fit a fresh segment (`header + record (+ reserved room) > MAX_LOG`). That is the only journal-size failure left: one turn's pending and committed records must fit in one 524288-byte segment.

Roll order (the single writer holds `writer-<id>.lock`, from `src/turn/runtime.xsh` and `src/session/compact.xsh`):

1. `mkdir sessions/v2/<id>/segments` (0700, idempotent).
2. `rename log.jsonl -> segments/NNNNNN.jsonl` (atomic; the bytes never change; an existing destination is refused).
3. `fsync` the `segments/` directory so the seal is durable.
4. `write_atomic log.jsonl` with `header(seq S+1) + record(seq S+2)` (temp sibling, fsync, rename, parent-directory fsync).

Nothing is written into a sealed segment after the rename; old bytes are never rewritten.

## Crash windows

| Window | On disk | Behavior |
| --- | --- | --- |
| Before the rename | old active log, no new sealed segment | Plain pre-roll session; stray `.log.jsonl.*.tmp` files are ignored; the next write re-attempts the roll |
| After the rename, before the new active log is published | valid sealed segments `1..N`, no `log.jsonl` | Self-healing: reads (`store.committed`, `store.history`, `store.inspect`, `begin(..., resume: true)`, observation, TUI/ACP resume) use the sealed segments; the next write creates `log.jsonl` with the continuation header and the record |
| After the new active log is published | sealed segments + `log.jsonl` starting with the continuation header | Normal rolled session |
| Power-loss reordering: the stale pre-roll active log reappears beside its own seal (active bytes identical to the last sealed segment) | sealed segments + duplicate `log.jsonl` | Self-healing: the duplicate adds no record; reads use the sealed segments and the next write replaces `log.jsonl` with the continuation header and the new record |
| Torn write of the new active log | sealed segments and no active segment, or a stray temp file | Same as the missing-active window: publication is atomic, so the old or new bytes are visible, never a partial record |

A crash never produces a hole: sealed segments only grow, old bytes are never rewritten, and reads never silently truncate committed history. A sealed segment that ends mid-turn (only a foreign writer could produce one) fails closed.

## Compaction across segments

`store` replays sealed segments oldest to newest and then the active segment as one journal: phase transitions, turn numbers, effective history and usage continue across segment boundaries. A `turn_compacted` record in the active segment may summarize messages committed in earlier sealed segments; `summarized` counts leading effective-history messages over the whole session and the retained tail may live in either segment. Compactions apply in order across segments. `store.abort` rewrites only the active segment back to its own committed prefix (always including its header), leaving sealed segments untouched. Rolling happens before a compaction record when the active segment is full.

Automatic compaction is unchanged except for the hard journal check: the trigger still projects the submission into the active segment with `store.project_submit` (`threshold_bytes`, `MAX_LOG`, token estimate), and the pre-submission hard limit is `store.project_turn` (continuation header, `turn_pending` record and room for a `turn_committed` record at least as large as the submission). A projection above the active segment rolls at the settled submission instead of failing; a turn that cannot fit a fresh segment fails closed with `session log exceeds limit` before submission.

## Observation and navigation

`xfx observe --json` reads all segment texts in order through `store.journal_texts` and projects the same `session.observe/v1` document (`provenance: "legacy"`): `entries` (original committed messages plus compaction markers and summaries) in journal order across segments, exact `usage` rows and totals, `tool_calls`, `lifecycle` (including interrupted turns), `session.created_at` from segment 1's header and `session.updated_at` from the last record. `store.inspect` (TUI `/sessions`, `/resume`) reads the identity header from segment 1 and replays all segments, so rolled sessions list, order by update time and resume like single-file ones. ACP reads session identity from the active segment (or segment 1 in the roll window) and recovers a pending turn in the newest segment by appending one `turn_interrupted` record there.

## What remains bounded

- Each segment file is at most `MAX_LOG` (524288 bytes); the active append target is one such segment.
- One turn's `turn_pending` and `turn_committed` records must fit one segment; the pending record is therefore at most about half of `MAX_LOG`. Automatic compaction keeps the effective history well below that, and a turn that cannot fit fails closed before submission.
- The journal's total size is unbounded in lifetime: historical committed records stay in sealed segments for audit and observation.

## Limits and recorded gaps

- **Read cost grows with the journal.** `store.committed`, `store.history`, `store.compact`, `store.inspect` and every append replay all sealed segments; there is no index or sidecar state. Compaction keeps the effective history small, not the audit journal. A multi-megabyte history is readable and resumable but each operation reads the whole journal once.
- **No archival or retention.** Sealed segments are never garbage-collected; every committed byte remains under `sessions/v2/<id>/`. A retention or archive policy would be a separate feature.
- **Per-segment turn bound.** A pending record larger than about half of `MAX_LOG` after compaction, or any mid-turn record that does not fit the active segment, fails closed with `session log exceeds limit`.
- **Default observation pick in the roll window.** `observe --json` without `--session` chooses the newest session from `checkpoint.json`/`log.jsonl` modification times; during the short missing-active roll window the session is still observed by explicit id (and listed by `sessions.list`) but is not the default pick.
- **No independent checksum.** Sealed segments are validated structurally (JSON, sequence, identity, bounds) on every read; their bytes are never rewritten, but no digest is stored beside them.
