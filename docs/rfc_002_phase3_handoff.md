# RFC 002 — handoff note (Phase 2.2 done, next is Phase 3)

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
| Phase 3 (flip the default) | not started; must stay last |

Suite: `zig build test-metrics` → 37/37, no leaks, no logged errors.
`zig build test-unit` → 635 pass / 0 fail. Full `zig build test` exits 0 with E2E
11/11. The two failures recorded in the 2.1 note (`test_skills_lazy_index.issue9`,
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

## What to do next (Phase 3)

The flip. Read `### Phase 3` in the RFC first: 3.3 is still an open decision, not
a task — the RFC states plainly that "JSONL becomes the fallback" has **no
consumer** (nothing reads a journal to make a decision), so the honest options are
"stop writing it, keep the files 14 days" or "keep writing it for human grep".
Settle that before writing code.

3.1 (`MINI_LEDGER_BACKEND`, default `sqlite`) is a one-line default change but is
only safe now that 2.A.1–2.A.6 and 2.2 closed the coverage gaps. Before flipping,
confirm the gap list in the sequencing note is empty on this branch: `act_started`,
`task_completed`, `rollback_completed` and every `plan_*` event now have a stream
mirror, so nothing is discarded by flipping.

Open at the flip: `event_log` retention (50k) stops being a shadow trim and
becomes a real data-loss bound once JSONL is no longer written. Re-measure, and
make sure Phase 3's 14-day file retention and the 50k cap cannot delete the same
events twice over.

## Unrelated issues noticed, deliberately not fixed

- Piping a prompt into the REPL fails with `error: NotATerminal` (pre-existing).
- `test_skills_lazy_index.issue9` and `process_manager.killJob` fail on `main`.
