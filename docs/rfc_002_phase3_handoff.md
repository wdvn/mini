# RFC 002 — handoff note (Phase 2.1 done, next is 2.2)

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
| Phase 2.2 (`list`/`detail` from SQL) | **next — not started** |
| Phase 3 (flip the default) | not started; must stay last |

Suite: `zig build test-metrics` → 29/29, no leaks, no logged errors.
`zig build test-unit` → 625/631 (4 skipped, 2 failed); **both failures are
pre-existing on `main`** — `test_skills_lazy_index.issue9` (the compact index
exceeds its 2560 B budget) and `runtime.process_manager.test.killJob` (needs a
real background process). Neither touches a file this branch modifies; confirmed
by running `test-unit` on `main` at the merge base and getting the same two.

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

## What to do next (2.2)

Serve `list` / `detail` from SQL with the current JSONL scan retained as
fallback. Hard constraints already decided:

- **`detail`'s thinking profile must keep reading JSONL** until it has a SQL
  source. `computeThinkingProfile` needs `act_started` +
  `llm_generation_ended` + `act_completed`; only `act_completed` has a mirror,
  so a ported `detail` that silently drops the section would be a regression
  disguised as a port (RFC decision 20).
- `detail`'s plan section has a SQL source now (`plan_event`, written in 2.A.6),
  but `plan_event == 0` remains a valid state.
- `list` maps well to `session` + `turn` + `act` (state can come from the last
  act's `is_error`/`ts_ms`), but "is the PID alive" is a `kill(pid, 0)` probe, not
  a database question — keep that from `checkIsAlive`.

Useful checks while working:

```bash
zig build test-metrics --summary all      # 29/29
zig build test-unit --summary all         # 625/631, 2 pre-existing failures
MINI_HOME=/tmp/mh_x ./zig-out/bin/mini -e "run: echo ok"
python3 -c "import sqlite3;c=sqlite3.connect('/tmp/mh_x/metrics.db');print(c.execute('pragma user_version').fetchone())"
```

Note: the `session_diagnostics` tool is denied by policy inside a nested agent
run, so end-to-end checks of `stats` are done by querying `metrics.db` directly.

## Unrelated issues noticed, deliberately not fixed

- Piping a prompt into the REPL fails with `error: NotATerminal` (pre-existing).
- `test_skills_lazy_index.issue9` and `process_manager.killJob` fail on `main`.
