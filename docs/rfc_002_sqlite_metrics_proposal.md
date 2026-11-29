# RFC 002: SQLite as the Metrics & Observability Store

**Status:** Proposal (awaiting review)
**Author:** mini-agent
**Created:** 2026-11-29
**Supersedes (unmerged):** `rfc_002_queryable_ledger_proposal.md`, `rfc_003_sqlite_ledger_proposal.md` — both authored on the never-merged branch `feat/plan-only-history`
**Related:** `docs/durable_tasks_and_sessions.md` §3, `docs/architecture.md` (Atomic Journaling), issue #4 / #10 (context bloat)

---

## 1. Problem Statement

`mini-agent` persists all observability data as append-only JSONL/JSON under `~/.mini`. This
was the correct choice while the stores were small, but the data now answers questions that
line-oriented files cannot answer cheaply:

- "How many tokens did the last 30 sessions burn, by model, by project?"
- "Which tool is the slowest, p95, across all projects?"
- "What is the provider error rate this week, grouped by HTTP code?"
- "Show me the latency of acts that used prompt caching."

Today every one of those requires scanning N files and hand-rolling percentile math in Zig.
`session_diagnostics` reads only the **first 512 KiB** of a **single** journal
(`src/tools/session_diagnostics.zig:266-276`), so it cannot answer any cross-session question
at all, and there is no `/stats` command in the REPL
(`src/ui/repl.zig:415-459` implements only `/quit /exit /q /clear /artifact /provider /help /terminal-setup /terminal /model /config /plan`).

### 1.1 Measured inventory (this machine, 2026-11-29)

| Store | Path | Size | Rows/Lines | Nature |
|---|---|---|---|---|
| journal | `~/.mini/sessions/journal_<pid>.jsonl` (30 files) | 740 KB | 3,590 events | **event-sourced metrics (the real target)** |
| acts | `~/.mini/acts/*.json` (226 files) | **68 MB** | 226 | debug dump; `system_prompt` + `input_messages` ≈ **91 %** of each file |
| cas | `~/.mini/cas` | 36 MB | 289 blobs | content-addressed blobs (not metrics) |
| tasks | `~/.mini/tasks/<project_hash>/tasks.jsonl` | 4.4 MB | **1,912 lines / 47 tasks** | append-only snapshot log, ~40× write amplification |
| memory/pgraph | `~/.mini/memory/<project_hash>/*.jsonl` | 216 KB | 292 events | event-sourced procedural graph |
| plans | `~/.mini/plans` | 0 B | **0 files** | never written — see §2 |
| artifacts | `~/.mini/artifacts` | 92 KB | — | user-facing catalog |

Journal event histogram across all 30 files:

```
822 act_started      812 llm_generation_ended   804 agent_decision
867 act_completed     12 act_failed              7 llm_provider_error
 34 task_completed     7 llm_response_invalid    6 skill_loaded
  6 rollback_completed 5 task_interrupted        1 llm_call_throttled
```

A single act dump payload breakdown (worst observed, 498 KB total):

```
system_prompt        64,955 B
input_messages      391,171 B      ← 91 % of the file
llm_response          1,788 B      ← the only part that is metrics
execution               132 B
tool_definitions      3,235 B
```

### 1.2 Prior art in this repository

The branch `feat/plan-only-history` (5 commits, 1,511 lines) already implemented a
SQLite ledger. It is **not merged** and **must not be revived as-is**:

| Commit | Content |
|---|---|
| `4fb05ff` | `src/core/ledger_db.zig` (397 lines), 4-table schema `sessions→turns→acts→tool_calls` + FTS5 |
| `38e1a24` | `journal.zig` mirrors events into SQLite, keeps JSONL fallback (`MINI_LEDGER_BACKEND`) |
| `4735932` | emits `tool_completed`, adds `turn_id` to `StateDelta` |
| `f82d4cd` | `session_diagnostics` gains `ledger` / `search` / `get` operations |
| `04809d7` | `plan_only` history injection — author's own note: *"KNOWN ISSUE: real-model test timed out (180s) … Not ready to merge"* |

**What we reuse:** the 4-level table shape, `StateDelta{turn_id, tool_name, tool_use_id,
obs_id, summary}`, the best-effort `mirrorToSqlite()` posture (never block a turn), and the
`ledger/search/get` operation naming.

**What we must not reuse:**

1. **System-library linkage.** The branch scatters **22** calls to
   `linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes })` across `build.zig`
   (lines 77, 113, 126, 146, 160, 176, 192, 208, 221, 237, 253, 269, 286, 303, 320, 337, 354, …).
   On this machine that is unbuildable:

   ```
   $ pkg-config --exists sqlite3      →  not found (no sqlite3.pc)
   $ ls /usr/include/sqlite3.h        →  No such file or directory
   $ which sqlite3                    →  /usr/bin/sqlite3   (CLI binary only)
   ```

   Main currently has **0** `use_pkg_config` references — introducing 22 hard system
   dependencies would break every existing build step. We vendor the amalgamation instead (§4.1).

2. **Per-PID databases** (`sessions/ledger_<pid>.db`). This reproduces the journal's worst
   property: one file per process, so no query can span sessions or projects. §4.2 replaces it
   with one global `metrics.db` carrying a `project_hash` column.

3. **FTS5.** Costs ~300 KB of binary for a full-text index over tool summaries. Metrics
   workloads are aggregations, not full-text search. Dropped.

---

## 2. Phase 1 prerequisite: the empty-plan defect

Structured planning is **enabled by default** (`config/types.zig:211`,
`config/resolvers.zig:305` — `MINI_ENABLE_STRUCTURED_PLANNING` defaults to `true`) yet it has
never produced a single plan on this machine:

| Evidence | Measurement |
|---|---|
| `~/.mini/plans/metadata.jsonl` | **does not exist** (0 files in `~/.mini/plans`) |
| `plan_phase_changed` journal events | **0** of 3,590 |
| `Structured plan detected` logged | **0** occurrences in any journal |

Root cause is a chain of four independent defects. Fixing only one leaves the feature dead.

**D1 — The model is never told the plan format.**
`src/core/prompts/plan.zig` contains only *reactive advisories* (drift feedback, replan
suggestion, progress checkpoint). Neither it nor `prompts/system.zig` (125 lines) nor any
re-export in `prompts/root.zig` specifies the wire format that
`plan_parser.parsePlanJson()` expects (`{"task": "...", "phase": "...", "steps": [...]}`,
`parser.zig:145-155`). The parser can only ever match a fenced JSON block or a
`Plan`/`Kế hoạch` headed Markdown checklist that the model has no reason to emit.

**D2 — Extraction failure is swallowed.**
`integration.zig:258` and `:320` call
`plan_parser.extractStructuredPlan(text, self.alloc) catch null` — every
`error.EmptyPlan` / `error.MissingTaskField` / malformed-JSON outcome is discarded with no
event, no counter, and no stderr note.

**D3 — Save and restore hash different strings.**
`Plan.init(alloc, task, std.hash.Fnv1a_64.hash(task))` (`parser.zig:148`) hashes the plan's own
`task` field, while `PlanState.tryRestoreFromStore()` hashes the user prompt:
`std.hash.Fnv1a_64.hash(user_text)` (`integration.zig:346`). Unless the model echoes the prompt
verbatim into `task`, `restoreRunning()` can never match.

**D4 — Nothing reaches the store anyway.**
`PlanStore.save()` is invoked only on step transition (`execution.zig:304`) and on completion
(`execution.zig:317`) — both gated on `self.plan.plan_store`, hence on a non-null
`current_plan`, which D1 guarantees is always null.

**Phase 1 acceptance:** one real task that emits a plan yields ≥1 line in
`~/.mini/plans/metadata.jsonl`, ≥1 `plan_phase_changed` journal event, `/plan list` renders it,
and re-running the same prompt logs `Running plan restored from store`.

---

## 3. Phase 2 prerequisite: telemetry gaps

Migrating today's data into SQLite would index garbage. Six gaps must be closed first.

| # | Gap | Evidence | Fix site |
|---|---|---|---|
| G1 | Token usage is almost always absent | only **12 of 867** `act_completed` have non-zero `usage` (`"usage":null` ×243 vs `"usage":{…}` ×12) | `backends/protocols/responses.zig:196` — the `response.completed` branch sets `stop_reason`/`generation_stop` but **never parses `usage`**; every provider auto-negotiated onto the Responses protocol loses all token data. `chat_completions.zig:316-330` does it correctly. |
| G2 | No latency field | journal carries `timestamp` only; `computeThinkingProfile()` reconstructs duration as `act_started → llm_generation_ended` deltas (`session_diagnostics.zig:436-470`) | add `gen_ms` + `exec_ms` to `StateDelta`; the values are already computed at `step.zig:1213-1223` and `execution.zig:411-439` |
| G3 | No backend/model per act | `"backend"`/`"model"` appear **20** times, only inside `error_detail` | emit a `session_started` event carrying `{project_hash, cwd, backend, model, protocol}` from `agent/turn.zig:ensureJournalAndSnapshotTracker()` (`:170-183`) |
| G4 | No project scoping | journal is global per PID; only `tasks/` is project-scoped (`manager.zig:97`, `Fnv1a_64.hash(cur_cwd)`) | add `project_hash` to every event header |
| G5 | **`cached_tokens` is parsed and then dropped** | real act: `prompt_tokens=112801`, `cached_tokens=112384` → **99.6 % cache hit**, but `journal.DeltaUsage` has only `{input, output, reasoning}` | add `cached_tokens` to `DeltaUsage`; without it any cost figure is wrong by up to ~250× on prompt-cached providers |
| G6 | No `/stats` and no cross-session query | `repl.zig:415-459`; `analyzeJournal` caps at 512 KiB of one file | Phase 2 read-path lands on SQLite with JSONL fallback (§5.3) |

G5 was not in the original gap list; it was discovered while measuring defects A2 of the survey
and is included here because accurate token accounting is the stated purpose of the migration.

**Phase 2 acceptance:** a real `-e` run produces `usage` + `gen_ms` ≠ 0 on ≥95 % of
`act_completed`, and `sum(cached_tokens)/sum(input_tokens)` is plausible against the sampled
99.6 % figure.

---

## 4. Design

### 4.1 Dependency: vendored amalgamation

Add to `build.zig.zon`:

```zig
.sqlite3 = .{
    .url = "https://sqlite.org/2024/sqlite-amalgamation-3450100.zip",
    .hash = "N-V-__8AAJfcoQDM1BQ4DfEBd3vjf5ngzLwYes5-_nByzMr5",
},
```

This exact artifact is already resolved in the local package cache
(`~/.cache/zig/p/N-V-__8AAJfcoQDM1BQ4DfEBd3vjf5ngzLwYes5-_nByzMr5`), so the build works
offline immediately. Compile the single `sqlite3.c` as a static library mirroring the existing
`quickjs` pattern (`build.zig:34-58`): one `libsqlite` module, `linkLibrary` from `exe_mod`,
`test_mod`, and `testcase_mod` only — **no** per-step `linkSystemLibrary` repetition.

Compile-time flags: `SQLITE_OMIT_LOAD_EXTENSION`, `SQLITE_OMIT_DEPRECATED`,
`SQLITE_DQS=0`, `SQLITE_THREADSAFE=1`, `SQLITE_ENABLE_MATH_FUNCTIONS=0`, `-Os`.

Measured from the spike (`/tmp/zon-spike`): stripped binary **0.54 MB → 2.05 MB (+1.5 MB)**;
insert **0.081 ms/row**; aggregate over 3,000 rows **5 ms**; a 3,000-row batch commit **0.01 s**
with `journal_mode=WAL` at both `synchronous=FULL` and `NORMAL` (i.e. per-event durability is
affordable, and batching barely matters). Builds for `x86_64-linux-gnu`, `x86_64-linux-musl`,
`aarch64-linux-gnu`, `aarch64-macos`, `x86_64-windows`.

### 4.2 Location and concurrency

One global database: `~/.mini/metrics.db` (`$MINI_HOME/metrics.db` when set), carrying
`project_hash` per row so a single file still answers per-project questions.

Connection policy:

- `journal_mode=WAL`, `synchronous=NORMAL`, `busy_timeout=5000`.
- One writer per process; readers are lock-free under WAL.
- Every write is best-effort and wrapped by the caller as `catch {}` — a metrics failure must
  never abort an act. This mirrors the existing `offload.zig` posture ("All writes are
  best-effort: a failure to offload must never break tool").
- On `SQLITE_BUSY`: retry twice, then drop the row.

### 4.3 Schema

Normalised like the unmerged `4fb05ff` schema, extended with the Phase 2 fields.

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous  = NORMAL;

CREATE TABLE session (
  session_pid   INTEGER PRIMARY KEY,
  project_hash  INTEGER NOT NULL,
  cwd           TEXT,
  backend       TEXT,
  model         TEXT,
  protocol      TEXT,                -- chat_completions | responses | messages | decisions
  mode          TEXT,                -- repl | single_shot | subagent
  started_ms    INTEGER NOT NULL,
  closed_ms     INTEGER
);

CREATE TABLE turn (
  turn_id      INTEGER PRIMARY KEY,
  session_pid  INTEGER NOT NULL REFERENCES session(session_pid),
  user_prompt  TEXT,                 -- stored in full (decision 8), no truncation
  prompt_bytes INTEGER,              -- len(user_prompt) so a "biggest prompts" query needs no TEXT read
  started_ms   INTEGER NOT NULL,
  ended_ms     INTEGER
);

CREATE TABLE act (
  act_id             INTEGER NOT NULL,
  session_pid        INTEGER NOT NULL REFERENCES session(session_pid),
  turn_id            INTEGER REFERENCES turn(turn_id),
  ts_ms              INTEGER NOT NULL,
  stop_reason        TEXT,
  generation_stop    TEXT,
  response_validity  TEXT,
  agent_decision     TEXT,
  recovery_class     TEXT,
  attempt            INTEGER DEFAULT 1,
  gen_ms             INTEGER,
  exec_ms            INTEGER,
  ctx_tokens         INTEGER,
  is_error           INTEGER DEFAULT 0,
  PRIMARY KEY (session_pid, act_id)
);

CREATE TABLE usage (
  session_pid     INTEGER NOT NULL,
  act_id          INTEGER NOT NULL,
  in_tokens       INTEGER DEFAULT 0,
  out_tokens      INTEGER DEFAULT 0,
  cached_tokens   INTEGER DEFAULT 0,   -- Phase 2 / G5
  reasoning_tokens INTEGER DEFAULT 0,
  total_tokens    INTEGER DEFAULT 0,
  PRIMARY KEY (session_pid, act_id),
  FOREIGN KEY (session_pid, act_id) REFERENCES act(session_pid, act_id)
);

CREATE TABLE tool (
  session_pid  INTEGER NOT NULL,
  act_id       INTEGER NOT NULL,
  turn_id      INTEGER,
  tool_name    TEXT NOT NULL,
  ok           INTEGER DEFAULT 1,
  dur_ms       INTEGER,
  ts_ms        INTEGER NOT NULL
);

CREATE TABLE err (
  session_pid   INTEGER NOT NULL,
  act_id        INTEGER,
  ts_ms         INTEGER NOT NULL,
  event_type    TEXT NOT NULL,
  error_name    TEXT,
  http_code     INTEGER,
  server_error  TEXT
);

CREATE TABLE plan_event (        -- Phase 1 observability
  session_pid  INTEGER,
  ts_ms        INTEGER NOT NULL,
  phase        TEXT,
  steps        INTEGER,
  reason       TEXT
);

CREATE TABLE file_snapshot (     -- rollback record, currently in journal delta
  session_pid      INTEGER NOT NULL,
  act_id           INTEGER NOT NULL,
  path             TEXT NOT NULL,
  previous_hash    TEXT
);

CREATE INDEX ix_act_ts        ON act(ts_ms);
CREATE INDEX ix_act_turn      ON act(turn_id);
CREATE INDEX ix_usage_tokens  ON usage(total_tokens);
CREATE INDEX ix_tool_name_ts  ON tool(tool_name, ts_ms);
CREATE INDEX ix_err_type_ts   ON err(event_type, ts_ms);
CREATE INDEX ix_session_prj   ON session(project_hash, started_ms);
```

No FTS5, no `obs_fts`, no `obs_id` — the observation-log design of the unmerged RFC 002 stays
out of scope (§7).

### 4.4 Write path

`src/core/metrics/db.zig` (new): thin `@cImport("sqlite3.h")` wrapper — `open`, `exec`,
`prepare`/`bind`/`step` helpers, `begin`/`commit`, `close`. `@cImport` already has precedent
(`runtime/quickjs_engine.zig:15`).

`src/core/metrics/writer.zig` (new): maps domain events to rows, all `catch {}` at the call
site:

- `sessionStarted(project_hash, cwd, backend, model, protocol, mode)`
- `turnStarted(turn_id, user_prompt)` / `turnEnded(turn_id)`
- `actCompleted(act_id, delta)` → `act` + `usage` in one transaction
- `toolCompleted(act_id, turn_id, tool_name, ok, dur_ms)`
- `errRecorded(act_id, event_type, detail)`
- `planEvent(phase, steps, reason)`
- `snapshotRecorded(act_id, path, previous_hash)`

Transactions: one per act at act end (`flushSnapshotsAndJournal`, `agent/turn.zig:238+`), plus
immediate single-row inserts for errors so a crash mid-act still preserves the error record.

### 4.5 Read path

- `session_diagnostics`: existing `list` / `detail` become SQL queries with the current JSONL
  scan retained as fallback. New operations `stats` (aggregate) and `search` (LIKE over
  `tool.tool_name`, not FTS5).
- New REPL command `/stats [--project|--model|--tool|--since 7d]` rendering:
  total tokens, p50/p95/max `gen_ms` per model, error rate per provider,
  top-10 slowest tools, cache-hit ratio (`sum(cached)/sum(in)`).
- Both paths fall back to JSONL when `metrics.db` is absent or unreadable, so a deleted
  database degrades instead of breaking.

---

## 5. Phased delivery

### Phase 1 — Fix the empty-plan defect (pre-requisite, no SQLite)

| Step | Change | Verify |
|---|---|---|
| 1.1 | Add plan wire-format spec to `prompts/plan.zig` + inject it into the system prompt when `enable_structured_planning` is on. Exact parser-accepted keys: `{"task","phase","steps":[{"id","description","dependencies","tool_hint","verification","executor_mode"}]}` plus the Markdown-checklist alternative | unit test: a sample model output parses via `extractStructuredPlan` |
| 1.2 | Replace `catch null` at `integration.zig:258,320` with explicit handling that logs the reason to stderr and, once the event type exists, journals it | stderr shows the parse error for malformed plan text |
| 1.3 | Unify `request_hash`: hash `user_text` at both save and restore (pass it in rather than re-deriving from `plan.task`) | round-trip test: save then `restoreRunning(user_text)` returns the plan |
| 1.4 | Guard `stepCount() == 0` before `setStructuredPlan`; journal `plan_extract_failed` on `EmptyPlan` | no empty plan stored |
| 1.5 | Emit `plan_phase_changed` on every transition (proposed→approved→executing→complete). `execution.zig:317` already does it for executing→complete; `proposed→executing` is missing | `/plan list` shows the plan |

#### Phase 1 outcome (implemented & verified)

Measurement against the mock LLM server turned up **three latent crashes** that the
draft's D1–D4 list did not know about. All four defects and all three crashes are fixed;
the feature works end-to-end for the first time:

| # | Defect | Why it was fatal |
|---|---|---|
| D1 | Prompt never described the wire format | Fixed in `prompts/plan.zig::plan_wire_format_spec`, appended by `loop.zig::injectPlanFormat` when planning is enabled. Verified by reading the actual request body: `[Structured Planning]` present in a 41 KB system prompt. The spec's own fenced example is now parse-tested, so prompt and parser cannot drift again. |
| D2 | `catch null` swallowed every parse error | Replaced by `PlanState.tryExtractPlan`, which reports the parser error name. A reply with no plan still yields `null` silently, so the noise floor is unchanged. |
| D3 | save hashed `plan.task`, restore hashed `user_text` | `tryRestoreFromStore` now records the turn hash in `PlanState.request_hash` and `setStructuredPlan` adopts it. Verified: rerunning the same prompt logs `Running plan restored from store: 2 steps`. |
| D4 | `PlanStore.save()` was unreachable | Two independent causes, both fixed. (a) `execution.zig:499` called `clearPlan()` before every non-exploratory tool because `setStructuredPlan` sets `plan_active`; the guard now excludes structured plans. (b) `PlanStore` held a `*CAS` aimed at a **local** in `AgentLoop.init` — the agent is returned by value, so the pointer dangled and `cas.store()` segfaulted on the first save. `PlanStore.cas` is now a value copy (`CAS` owns only `{alloc, dir_path}` and is copy-safe). |
| C1 | **Infinite recursion → stack overflow** in `resolveTurnToolDefinitionsInner` | Under a plan, the function promoted the hinted tool and called itself with `deferred=true`. `promoteTool` is a no-op for essential tools such as `bash`, so the hint was still returned and the rebuild recursed forever. The crash surfaced — deceptively — as a fault inside `std.process.Environ.get`. Now promotes once and rebuilds inline. |

Two further defects were found while wiring the regression test:

| # | Defect | Why it was fatal |
|---|---|---|
| D5 | `plans_dir` resolved from `HOME`, ignoring `MINI_HOME` | Every other store (CAS, memory, tasks) prefers an explicit dir, then `MINI_HOME`, then `<HOME>/.mini`. Plans were the exception, so a run with `MINI_HOME=/tmp/...` still wrote to the real `~/.mini/plans` — the E2E suite was silently polluting the developer's home directory. Now follows the same precedence. |
| D6 | The plan-hint rebuild dropped the `.tools` filter | The first C1 fix called `resolveDeferredTools` directly to break the recursion, which lost the pre-existing "`.tools` drops `codeact`" rule. `computeRawToolDefs` is now extracted so the rebuild reuses the exact same switch. |

Verification (reference machine): `~/.mini/plans/metadata.jsonl` receives
`{"steps_completed":1,"phase":"executing",...}` and the journal records
`plan_phase_changed`. `scripts/run_tests_with_mock.sh` now asserts all of it
(`structured plan detected` / `persisted to PlanStore` / `plan_phase_changed`),
so Phase 1 cannot silently regress. Full suite: **49/49 steps, 592/596 tests
passed (4 skipped)**.

### Phase 2 — Close the six telemetry gaps (2.5 + G5)

| Step | Change | Verify |
|---|---|---|
| 2.1 | `responses.zig`: parse `usage` (incl. `cached_tokens`, `reasoning_tokens`) on `response.completed` | mock streaming test asserts usage |
| 2.2 | `StateDelta`: `cached_tokens`, `gen_ms`, `exec_ms` | `zig build test-unit` |
| 2.3 | `session_started` event with `project_hash`/`cwd`/`backend`/`model`/`protocol` | journal line present |
| 2.4 | `project_hash` on all events (`Fnv1a_64.hash(cwd)`, matching `manager.zig:97`) | journal line present |
| 2.5 | `/stats` + `session_diagnostics.stats` on JSONL (temporary, pre-SQLite) | p50/p95 over 3,000 acts < 200 ms |

Phase 2 still writes JSONL only; `/stats` over JSONL is a throwaway bridge that Phase 3
replaces. Its purpose is to prove G1–G5 produce correct numbers *before* any schema decision is
locked.

### Phase 3 — SQLite becomes the store

| Step | Change | Verify |
|---|---|---|
| 3.1 | Vendor `sqlite3.c`, `metrics/db.zig`, `test-metrics` build step | `zig build test` 14/14, binary ≤ +2 MB |
| 3.2 | Schema + `metrics/writer.zig`; hook from journal/turn/execution | rows appear, agent unaffected on error |
| 3.3 | `session_diagnostics` + `/stats` read SQLite with JSONL fallback | identical numbers to Phase 2.5 |
| 3.4 | Backfill importer: 30 journals + 226 act dumps (`execution.duration_ms`, `llm_response.usage`) | `count(act)` matches the journal's terminal-act count; `sum(out_tokens)` = 1,122,703 |
| 3.5 | Stop writing JSONL (`MINI_LEDGER_BACKEND` flag, default `sqlite`); keep files 14 days | agent runs with the flag flipped both ways |
| 3.6 | `--vacuum-legacy` opt-in command deletes JSONL | DB queries unaffected |

**Scope of Phase 3:** only metrics/journal data. **Not** migrated: `cas/` (36 MB blobs),
`acts/` debug dumps (68 MB, 91 % duplicated prompt text — `offload/` already caps pathological
output), `history.jsonl` (replay log with its own append semantics), `pgraph.jsonl`
(event-sourced graph).

---

## 6. Risks

| Risk | Quantified | Mitigation |
|---|---|---|
| Binary growth | 0.54 → 2.05 MB (+1.5 MB) | `SQLITE_OMIT_*`, `SQLITE_DQS=0`, `-Os`; accept as the cost of the feature |
| Concurrent writers (subagents) | WAL + `busy_timeout=5000`; 2 retries then drop | metrics must never block an act |
| Insert throughput | 0.081 ms/row; 3,000-row commit 0.01 s | one transaction per act |
| Data loss at Phase 3 | JSONL deletion is irreversible | JSONL retained through Phase 2, backfill verified (step 3.4) **before** 3.6 |
| Plan-store writes on every step | append-only `metadata.jsonl` grows like `tasks.jsonl` (40× amplification) | acceptable at current volume; compaction is a `plan/store.zig` TODO, out of scope |
| Schema churn during Phase 3 | features land mid-flight | `PRAGMA user_version` + forward-only migration function |

---

## 7. Non-goals

- Replacing the procedural graph (`pgraph.jsonl`) or MemAct memory stores.
- A full-text observation ledger / `obs_fts` / `obs_id` naming (that was unmerged RFC 002 §3).
- `plan_only` context injection (unmerged `04809d7`) — separate problem, separate review.
- Migrating `cas/` blobs or `acts/` debug dumps.
- Blob/observation storage in SQLite.
- Changing any public API of the `session_diagnostics` tool.
- **Cost / pricing / USD figures** (decision 10). No `pricing.json`, no `price` table, no
  per-provider rate constants. `/stats` reports tokens, latency, error rate and cache-hit
  ratio only. Rationale: the wire carries token counts but never prices, so any USD number
  depends on an external rate table that rots the day a provider reprices.

---

## 8. Decisions locked

| # | Decision | Rationale |
|---|---|---|
| 1 | SQLite is the **source of truth** after Phase 3 (option "B") | Owner decision; JSONL kept as a transitional fallback until backfill is verified |
| 2 | **Vendored amalgamation**, not `linkSystemLibrary` | §1.2 — no `sqlite3.pc` / `sqlite3.h` on the reference machine; 22 `use_pkg_config` sites would break every build step |
| 3 | **One global** `~/.mini/metrics.db` with `project_hash`, not per-PID | the unmerged branch's per-PID DB reproduced the journal's un-queryable shape |
| 4 | **No FTS5** | aggregation workload; ~300 KB saved |
| 5 | Phase 3 **stops writing** JSONL and retains the files for 14 days; deletion is an explicit `--vacuum-legacy` | reversible by default |
| 6 | `acts/` debug dumps are **out of scope** | 68 MB, 91 % duplicated prompt; not metrics |
| 7 | Reuse the unmerged schema *shape* and `StateDelta` extensions; reuse nothing else | see §1.2 |
| 8 | `turn.user_prompt` is stored **in full**, no truncation | Owner decision. Measured on the reference machine: 964 user messages total **0.01 MiB**, max 2,129 B, p95 182 B, **0 rows > 4 KiB** — the "it can be large" premise was wrong, so the cross-reference to `history.jsonl` buys nothing and is dropped. A derived `prompt_bytes` column keeps size queries off the TEXT column. |
| 9 | `usage.total_tokens` is stored **verbatim**; recomputed as `in + out` only when the wire sends 0 | Owner accepted the proposal; verbatim preserves provider divergence instead of hiding it |
| 10 | **No cost/pricing anywhere in Phase 3.** `/stats` has no USD line | Owner decision (option A). `src/` has zero cost/pricing concept today (grep-verified); the DB stores tokens, not money, so any USD figure needs an external price table that silently rots when a provider reprices. A `price` table can be added later with no data migration, so deferring is cheap. §7 lists it as an explicit non-goal. |

## 9. Open questions

None. All three open questions from the draft are resolved and promoted to decisions 8–10.

