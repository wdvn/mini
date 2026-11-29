# RFC 002 — handoff note (Phase 2.0 & 2.A done, next is 2.1)

Working state as of commit `022a97d` on branch `pr/rfc002-metrics-sqlite`
(2 commits ahead of `origin/pr/rfc002-metrics-sqlite`, not pushed).

This is a scratch note for resuming work, not part of the RFC. The authoritative
design lives in `rfc_002_sqlite_metrics_proposal.md`; this file records only what
was verified, what was surprising, and what to do next.

## Where things stand

| Stage | State |
|---|---|
| Phase 0 (telemetry contract) | merged |
| Phase 1 (SQLite shadow write) | merged (`eec2ab4`) |
| Phase 2.0 (`file_snapshot`, schema v2) | **done** (`1b5c96d`) |
| Phase 2.A (write-path defects, schema v3) | **done** (`022a97d`) |
| Phase 2.1 (`stats` + `/stats`) | **next — not started** |
| Phase 2.2 (`list`/`detail` from SQL) | not started |
| Phase 3 (flip the default) | not started; must stay last |

Suite at `022a97d`: `zig build test` → 53/53 steps, 614/618 tests (4 skipped, 0 failed).
`zig build test-metrics` → 16/16.

## What was fixed in 2.A (do not regress)

- **D1** — `act_failed`/`act_cancelled` arrive with `delta = null`; they used to be dropped
  from *both* `act` and `err`. Now `Writer.actEndedWithoutDelta` writes a sparse `act` row and
  `err` gets the detail as well.
- **D2** — `last_act_exec_ms` is reset per act, so a tool-less act stores NULL rather than the
  previous act's duration.
- **D3** — `DeltaUsage.total_tokens` carries the wire value; the writer binds it verbatim and
  only synthesises `in + out` when the provider sends 0.
- **Schema v3** — `act.started_ms` and `plan_event.event_type`. Migration step is guarded by
  `hasColumn` because the `ALTER TABLE`s are not idempotent.
- **`closed_ms`** — now written from `Sink.deinit`.

## Traps that already cost time (read before touching this code)

1. **`act_started` must not become a row.** It is the most frequent event and looks like the
   obvious source for `started_ms`, but it carries no `attempt`; inserting on it fabricates an
   attempt-1 row for every retry (the collision class decision 12 exists to prevent). The
   timestamp rides on `StateDelta.started_ms`, and the sink remembers the last `act_started` so
   a delta-less failure can still recover its start time.
2. **`Sink.deinit` must not read `journal.session_uid`.** `AgentLoop.deinit` frees the journal
   *before* the sink, so that pointer is freed memory and the UPDATE silently matches zero rows.
   The sink keeps its own copy, captured from the first event. There is a test that drives this
   exact teardown order.
3. **A test that opens `~/.mini/metrics.db` is not hermetic.** It makes the result depend on the
   developer's schema version; a v3 file fails a v2-mode build with `SchemaTooNew`. Redirect
   `MINI_HOME` (and remember `sqlite3_open_v2` will not create the directory).
4. **Any `Sink` that receives an event must be `deinit`ed**, or the captured uid shows up as a
   leak under `testing.allocator`.
5. **`plan_event == 0` is a valid state** on a run that never produced a plan.

## What to do next (2.1)

`session_diagnostics.stats` + a `/stats` REPL command. Constraints that are already decided:

- **Acceptance is keyed on `session_uid`, never on JSONL line counts.** A subagent's events
  appear once in its own journal and again in the parent via `MINI_PARENT_JOURNAL`, so line
  counts double-count while `session_uid` keys do not.
- The database starts **empty** (no backfill, decision 11), so a first report will look thin
  until some real runs accumulate. That is intended, not a bug.
- `db.zig` has no multi-row read API yet — only `queryInt`/`queryText` (first column of the
  first row). A `SELECT` that iterates rows has to be added before aggregates can be rendered.
- `test-metrics` is the right place for the query tests; it runs without Node or a mock server.

Useful checks while working:

```bash
zig build test-metrics --summary all      # write-path + schema tests
zig build test --summary all              # everything (53 steps)
MINI_HOME=/tmp/mh_x ./zig-out/bin/mini -e "run: echo ok"
python3 -c "import sqlite3;c=sqlite3.connect('/tmp/mh_x/metrics.db');print(c.execute('pragma user_version').fetchone())"
```

## Unrelated issue noticed, deliberately not fixed

Piping a prompt into the REPL fails with `error: NotATerminal`. It reproduces identically on the
pre-change baseline, so it is not a Phase 2 regression and was left alone.
