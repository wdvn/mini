# RFC 002 — handoff note (Phase 3 done: 3.1 flipped, 3.2 as a session count)

> [!NOTE]
> Historical handoff note — RFC 002 Phases 0–3 have been merged into `main`; retained for the metrics implementation pitfalls checklist below.

Working state as of branch `pr/rfc002-metrics-sqlite`. This is a scratch note for
resuming work, not part of the RFC. The authoritative design lives in
`rfc_002_sqlite_metrics_proposal.md`; this file records only what was verified,
what was surprising, and what to do next.

## Where things stand

| Stage | State |
|---|---|
| Phase 0 (telemetry contract) | merged |
| Phase 1 (SQLite shadow write) | merged (`eec2ab4`) |
| Phase 2.0 (`file_snapshot`, schema v2) | done (`1b5c96d`) |
| Phase 2.A (write-path defects, schema v3) | done (`022a97d`) |
| Phase 2.1 (`stats` + `/stats` + JSONL fallback) | **done** — 6 commits |
| Phase 2.2 (`list`/`detail` from SQL, schema v4) | **done** — 6 steps |
| Phase 3.3 (JSONL retention) | **done** — option B, decision 21 |
| Phase 3.2 (retention: 100 most recent sessions) | **done** — decision 22 |
| Phase 3.1 (flip the default) | done (`75c934c`) |

Suite: `zig build test-metrics` → 41/41, no leaks, no logged errors.
`zig build test-unit` → 639 pass / 0 fail. Full `zig build test` exits 0 (61/61 steps)
with E2E 11/11. The two failures recorded in the 2.1 note (`test_skills_lazy_index.issue9`,
`process_manager.killJob`) no longer reproduce.

## What landed in 2.1

- `db.zig`: `Param`, `queryRow`, `queryEach`, `RowReader` (with explicit
  `intOpt`/`textOpt` so NULL and zero stay distinguishable).
- `stats.zig`: `collectTotals`, `collectLatency`, `collectExecLatency`,
  `collectTools`, `collectErrors`, `format`, `parseSince`, `collectJsonl`.
- `session_diagnostics`: operation `stats`.
- REPL: `/stats [--project|--model|--tool|--since]`.

Live check on a real run: 9 `gen_ms` samples → SQL returned
`p50 = 6025 / p95 = 11064 / max = 11064`, exactly matching a hand computation;
`sum(is_error) = 1`, which is D1's fix holding on a real failed act.

## Traps that already cost time (read before touching this code)

1. **`act_started` must not become a row** (Phase 2.A). It carries no `attempt`;
   inserting on it fabricates an attempt-1 row per retry.
2. **`Sink.deinit` must not read `journal.session_uid`** — `AgentLoop.deinit`
   frees the journal first. The sink keeps its own copy.
3. **A test that opens `~/.mini/metrics.db` is not hermetic.** Redirect
   `MINI_HOME`; `sqlite3_open_v2` will not create the directory.
4. **`openDir` resolves relative to its handle.** `MINI_HOME` is absolute, so the
   JSONL fallback must use `openDirAbsolute` or it silently reads nothing.
5. **`utils.readAll` errors on `EndOfStream`.** Stat the file and size the buffer
   exactly; a larger buffer fails outright.
6. **`Report.deinit` owns every text column.** Never alias `filter_model` into a
   report field — that is a double free.
7. **`StringHashMapUnmanaged` frees neither keys nor values.** Any map that
   inserts duped keys must walk `keyIterator()` in `deinit`.
8. **`since_ms = 0` means "no constraint"**, so `parseSince` returns null on a
   malformed spec rather than 0 — otherwise a typo widens the report to all
   history.
9. **Never compare a SQL aggregate against JSONL line counts.** A subagent's act
   is on disk twice (`MINI_PARENT_JOURNAL`). Key on `session_uid`.
10. **`err` counts only rows with a non-null detail column.** The sink writes
    *every* error-shaped event into `err`, including terminal `task_failed` /
    `task_stalled` / `task_interrupted`, which arrive with all three detail
    columns null (their journal line has `error_detail: null`). An unfiltered
    read over `err` over-counts errors and reports a blank terminal event as the
    "most recent error" instead of the provider failure three rows earlier. That
    is what `sessions.err_detail_present` is for.
11. **`event_log` order is `rowid`, never `ts_ms`.** Two events can share a
    millisecond; the journal's order is insertion order, and `detail` renders a
    tail. Sorting by `ts_ms` re-orders real runs.
12. **Do not `Db.open` the store just to read it.** `Db.open` passes
    `SQLITE_OPEN_CREATE`, so a bare open fabricates an empty `metrics.db` in a
    fresh `MINI_HOME` and the caller reports "no session" instead of falling back
    to the journal. `sessions.openStore` guards on existence first.
13. **`&array` is not a `[]const u8` of the written length.** `bufPrint` into a
    `[400]u8` returns a correctly-sized slice, but passing `&buf` to `Db.open`
    hands SQLite the path plus ~380 bytes of undefined memory and fails as an
    opaque `Error.OpenFailed`. Return the slice, never the array.
14. **Prune by session, not by row.** `event_log` retention is the one place where
    a row-granular trim silently corrupts a report (decision 21, see above). Any
    new table that mirrors a *stream* inherits the same rule.

## What landed in 2.2

Schema **v4** adds `event_log`, the mirror of the journal *stream* (not an index):
`(session_uid, ts_ms, act_id, event_type, description, response_validity,
recovery_class, attempt)`, no PRIMARY KEY, retention = last 50,000 events pruned
one delete per 256 writes. Read side is `metrics/sessions.zig`
(`openStore`/`loadSession`/`loadTail`/`loadProfileRows`), written into
`testcases/test_metrics_sessions.zig` (8 tests).

`detail` could not be ported onto the Phase 1 schema at all — that is why 2.2 grew
a new table rather than reusing `session`+`turn`+`act`. It renders the event
*stream* (10-line tail + thinking profile from `act_started` /
`llm_generation_ended` / `act_completed`), and only 4 of 29 types had a mirror
while `act_started` will never get an `act` row (2.A trap 1). Porting on the old
store would have silently dropped the tail and half the profile.

Nothing here is a second implementation: `profileFromRows` is the single
percentile implementation and both sources reduce to `ActEventRow`;
`summaryFromStore` calls the same `evaluateAliveState`/`evaluateExitedState` as
the journal scan, so the two cannot disagree about what "between acts" means.

Acceptance = byte equality, not an expectation. Verified by moving `metrics.db`
aside and re-rendering the same PID from JSONL: `diff` reports no difference
across header + thinking profile + event tail.

Two write-path defects surfaced while building the mirror (both fixed):
`err` lost its row for every failure outside an open turn (the `turn_index orelse
return` ran before `errRecorded`, and `err.turn_index` is nullable while `act`'s
is not), and `llm_call_throttled` was absent from the `err` event set, so the
`/stats` provider-error table counted every failure except rate limits.

## 3.3 decided: JSONL stays (option B)

Verified before deciding: nothing reads a journal to make a decision. `--resume` /
`--continue` read the RFC-030 durable task manager; `session_diagnostics` is the
only journal reader left, in a fallback role. Option B keeps a plain-text,
append-only, greppable stream for human debugging, at one write per event.

Consequence is decision 21, and it is what forced the `event_log` fix below —
once the journal is a *retained artifact*, the store is the only stream serving
`list`/`detail`, so a silently partial read has nothing left to contradict it.

## Defect found and fixed on the way (`event_log` retention)

Phase 2.2 capped `event_log` by global `rowid`:

```sql
DELETE FROM event_log WHERE rowid <= (SELECT max(rowid) - N FROM event_log);
```

That slices through whichever session straddles the boundary. Measured: three
sessions of 100 events against a cap of 150 left `mid@2` holding **50 of 100**
events and `old@1` gone; a single 300-event session against a cap of 100 was
truncated to 50. `detail` then renders a report missing its first N events, which
looks identical to a session that started later.

Invariant now enforced: **a session is fully present or fully absent.**

- `pruneEventLog` evicts whole sessions, oldest-first by newest `rowid`. The
  newest session is never evicted, so one session larger than the cap leaves the
  table over-cap — deliberate: disk is cheaper than a wrong answer.
- `loadSession` returns **null** (not a zeroed summary) when the `session` row
  exists but the stream is empty. `logEvent` mirrors every event, so emptiness can
  only mean eviction; a zeroed summary would render "0 events" for a session with
  a full journal on disk — a wrong answer shaped like a fact.

Encoded in `testcases/test_metrics_retention.zig` (4 tests). Both fail on the
pre-fix code: restoring the rowid trim fails 5 build steps.

## What to do next (3.1 / 3.2)

3.3 and 3.2 are closed and 3.1 is flipped; what remains before closing the MR is
review, not code:

- **3.1** — `MINI_LEDGER_BACKEND`, default `sqlite`. One line, but decided by the
  ordering note, and every coverage gap it named is now closed. Verification is
  "no behavioural diff in the transcript", run both ways.
- **3.2** — ~~14-day journal retention~~ → **done, as a session count** (decision
  22). The unit question resolved against days: a day cutoff is not monotonic in
  history size (a burst of short sessions is deleted while one idle session
  survives) and two clocks over the same history can delete overlapping events
  twice over. `MINI_JOURNAL_KEEP` now means "most recent sessions" (default 100,
  `journal.zig`), and `event_log` keeps the same 100 sessions
  (`schema.event_log_retention_sessions`), so the two caps name one window.
  The store-side prune also moved off the per-event modulus: the row counter
  never reached it because every process opens its own `Writer`, so the prune was
  dead code. It now runs once per launch in `sessionStarted`.

`event_log` retention stops being a shadow trim and becomes a data-loss bound
once the store is authoritative. Decision 21 kept the journal as a backstop, which
is why the session-granular rule landed first; decision 22 then removed the last
way the two caps could disagree, by giving both the same unit and the same window
(100 sessions). A session is fully present or fully absent on both sides.

## Unrelated issues noticed, deliberately not fixed

- Piping a prompt into the REPL fails with `error: NotATerminal` (pre-existing).
- `test_skills_lazy_index.issue9` and `process_manager.killJob` fail on `main`.
