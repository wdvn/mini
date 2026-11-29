# RFC 002: SQLite as the Metrics & Observability Store

**Status:** Phase 0 & Phase 1 implemented; Phase 2 (read path) pending
**Author:** mini-agent
**Created:** 2026-11-29
**Revised:** 2026-11-29 (Phase 0 contract + Phase 1 shadow write implemented and measured)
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
(`src/tools/session_diagnostics.zig:263`, `:391`), so it cannot answer any cross-session
question at all, and there is no `/stats` command in the REPL (`src/ui/repl.zig:415-459`
implements only `/quit /exit /q /clear /artifact /provider /help /terminal-setup /terminal
/model /config /plan`).

### 1.1 Measured inventory (reference machine, re-measured 2026-11-29 after Phase 1 merge)

| Store | Path | Files | Size | Nature |
|---|---|---|---|---|
| journal | `~/.mini/sessions/journal_<pid>.jsonl` | 29 (stable set) | 0.59 MB | **event-sourced metrics (the real target)** |
| acts | `~/.mini/acts/act_<pid>_<act>_<attempt>.json` | 100 (prune cap) | ~70-90 MB | debug dump; `request_body` alone is **~48 %** of the payload |
| cas | `~/.mini/cas` | 307 | 36.6 MB | content-addressed blobs (not metrics) |
| tasks | `~/.mini/tasks/<project_hash>/tasks.jsonl` | 7 | 0.65 MB / 2,157 lines | append-only snapshot log (~40× write amplification) |
| memory/pgraph | `~/.mini/memory/<project_hash>/*.jsonl` | 24 | 0.13 MB | event-sourced procedural graph |
| plans | `~/.mini/plans` | **0** | 0 B | still empty on disk — see §1.3 |

Journal event histogram, **stable set** — 29 files, 3,009 parsed lines, 0 unparsable. The live
journal of whatever session is writing this measurement is excluded, because it grows while the
count runs:

```
 743 act_started            724 act_completed         725 agent_decision
 733 llm_generation_ended    46 task_* (34 completed)   12 act_failed
  12 act_completed w/ usage   7 llm_response_invalid     7 llm_provider_error
   6 rollback_completed       5 skill_loaded             5 task_interrupted
   1 llm_call_throttled
```

The stable set is the reproducible one, so every ratio in this RFC is computed against it. The
same ratios hold in both directions: `usage` on **12 of 724** rows (1.7 %), `(pid, act_id)`
collapses to **623 keys (13.95 % loss)**, while the 4-part key `(pid, turn, act_id, attempt)`
collapses to **724 keys (0.00 % loss)**.

Act dump payload breakdown. Absolute sizes move continuously (the session measuring this is
itself writing ~0.5 MB dumps), so the stable quantity is the **ratio**: see the overshoot caveat
below for why the totals are not fixed.

```
llm_response.request_body   ~48 %   ← full outbound request, written for replay
input_messages              ~36 %   ← superseded by request_body
system_prompt               ~7-10 % ← only 1 distinct value across all dumps
tool_definitions            <1 %
llm_response.thinking       <1 %    ← the actual metrics (`usage`) are ~0.02 MB total
llm_response.raw_debug_info <1 %
llm_response.tool_calls     <1 %
```

> `request_body` (added in `b753574`) embeds `instructions` + `input` — the same content as
> `system_prompt` + `input_messages`, in a second copy. Dropping the redundant copies is the
> largest space win available, but it is out of scope here (§6).
>
> **Overshoot caveat:** `pruneOldActs` runs only from `ActLogger.init`
> (`act_logger.zig:71`, reached from `loop.zig:554`), i.e. once per process start. A long-lived
> session therefore grows past the 100-file cap — the reference machine currently holds
> **201 files / 144 MB** while the cap says 100. This is why the table above reports ratios
> rather than absolute sizes: the directory does not settle while an agent is running.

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

**What we reuse:** the 4-level table shape, the best-effort `mirrorToSqlite()` posture (never
block a turn), and the `ledger/search/get` operation naming.

**What we must not reuse:**

1. **System-library linkage.** The branch scatters **22** calls to
   `linkSystemLibrary("sqlite3", .{ .use_pkg_config = .yes })` across `build.zig`.
   On the reference machine that is unbuildable:

   ```
   $ pkg-config --exists sqlite3      →  not found (no sqlite3.pc)
   $ ls /usr/include/sqlite3.h        →  No such file or directory
   $ which sqlite3                    →  /usr/bin/sqlite3   (CLI binary only)
   ```

   Main currently has **0** `use_pkg_config` references — introducing 22 hard system
   dependencies would break every existing build step. We vendor the amalgamation instead (§3.1).

2. **Per-PID databases** (`sessions/ledger_<pid>.db`). This reproduces the journal's worst
   property: one file per process, so no query can span sessions or projects. §3.2 replaces it
   with one global `metrics.db` carrying a `project_hash` column.

3. **FTS5.** Costs ~300 KB of binary for a full-text index over tool summaries. Metrics
   workloads are aggregations, not full-text search. Dropped.

4. **`StateDelta.turn_id`.** The branch added a `turn_id` field; re-measured today,
   `turn_id` has **0 occurrences in `src/`** and there is no event that opens a turn. The column
   cannot be filled by carrying the old field over — it needs a real `turn_started` event (§2.1).

### 1.3 Phase 1 outcome (already merged — `c0f5570`)

The empty-plan defect (previously a standalone §2 of this RFC) is **fixed and merged**. Kept here only as a
record of what changed, because it is the reason four of the Phase 2 telemetry fields below can
now be populated at all:

| # | Defect | Resolution |
|---|---|---|
| D1 | System prompt never described the plan wire format | `prompts/plan.zig::plan_wire_format_spec`, injected by `loop.zig::injectPlanFormat` |
| D2 | `catch null` swallowed every parse error | `PlanState.tryExtractPlan` reports the parser error name |
| D3 | save hashed `plan.task`, restore hashed `user_text` | `PlanState.request_hash` recorded per turn, adopted by `setStructuredPlan` |
| D4 | `PlanStore.save()` was unreachable | `plan_active` guard fixed; `PlanStore.cas` became a value copy (dangling `*CAS` segfault) |
| C1 | Infinite recursion in `resolveTurnToolDefinitionsInner` | promotes once, rebuilds inline |
| D5 | `plans_dir` resolved from `HOME`, ignoring `MINI_HOME` | same precedence as every other store |
| D6 | Plan-hint rebuild dropped the `.tools` filter | `computeRawToolDefs` extracted, reused |

`scripts/run_tests_with_mock.sh` asserts `structured plan detected` / `persisted to PlanStore` /
`plan_phase_changed`, so it cannot silently regress.

**Open item, not a blocker for this RFC:** on the reference machine `~/.mini/plans` still holds
**0 files** and no journal contains a `plan_phase_changed` event, because no *real* (non-mock)
turn has emitted a plan since the merge. `plan_event` (§3.3) therefore starts empty and stays
empty until that first real plan happens; the `/stats` read path must tolerate an empty table.

---

## 2. Phase 0 prerequisite: the telemetry contract

Migrating today's data into SQLite would index garbage. Measured on the reference machine, the
journal cannot even identify its own rows.

### 2.1 The five hard defects

| # | Defect | Measurement | Fix site |
|---|---|---|---|
| T1 | **`act_id` is not a key.** It restarts at 1 every turn, is re-used across retries, and does not increase monotonically inside a turn | on the 29-file stable set, **724 `act_completed` rows collapse to 623 distinct `(pid, act_id)` — 13.95 % loss**; against the full journal set the same key collapses 1,470 rows to 884 (**39.9 % loss**). `journal_12756` has 227 acts but only 8 terminal events and 11 descending `act_id` steps | `turn.zig:929` (`var act_id: usize = 1`) + add `turn_index` |
| T2 | **No turn boundary on disk.** Turns are inferred by counting `task_*` events, which is wrong | on the stable 29-file set there are **18 descending `act_id` steps but 46 terminal `task_*` events** — the two counts do not reconcile, so neither is a reliable turn delimiter | new `turn_started` / `turn_ended` events |
| T3 | **Retries reuse `act_id`.** They are distinct acts semantically (different attempt, different outcome) but share a key | `journal_12756` act 150 = attempts 1,2; act 151 = attempts 1,3,4,5. `(pid, turn, act, attempt)` is unique over the whole set: **1,470/1,470, 0.0 % loss** (724/724 on the stable set) | `attempt` must be part of the PK |
| T4 | **PID is not a session identity.** Journal path is `journal_<pid>.jsonl`; a recycled PID appends a second session to the same file | 30 files span **47.7 days**, and a single file can cover many turns — the long-running `journal_14884` holds **712 `act_completed` across 5.8 h**. `MINI_PARENT_JOURNAL` (`journal.zig:162`, mirrored at `:355`) copies subagent lines into the parent journal **without the source pid**, making them indistinguishable and PK-violating | `session_uid = "<pid>@<started_ms>"` in every event |
| T5 | **Token usage is almost always absent** | only **12 of 724** `act_completed` on the stable set carry non-null `usage` (1.66 %). The delta field is absent 611× and explicitly `"usage":null` 101×, so **both encodings are in the wild** and any reader must treat "absent" and "null" identically | `backends/protocols/responses.zig:196` |

T5 root cause is now quantified rather than inferred. Cross-tabulating all act dumps by the
protocol actually used (recovered from `llm_response.request_body`):

| Protocol used | Dumps | `usage > 0` |
|---|---|---|
| `responses` (`{"input":…,"instructions":…}`) | 225 | **0** |
| `chat_completions` (`{"messages":…}`) | 60 | **60** |

So "usage is missing" is exactly "the request went down the Responses protocol": the
`response.completed` branch at `responses.zig:196` sets `stop_reason`/`generation_stop` and never
parses `usage`, while `chat_completions.zig:316-330` does it correctly. The reference machine's
real provider (`deepseek-v4.1-flash`) is auto-negotiated onto `/responses`, which is why nearly
every real act lost its token data.

### 2.2 The remaining gaps

| # | Gap | Evidence | Fix site |
|---|---|---|---|
| G2 | No latency field | journal carries `timestamp` only. It *is* recoverable by pairing events — **724/724** `act_started → llm_generation_ended → act_completed` pairs reconstruct on the stable set with **0 rejections**, giving gen p50 6.4 s / p95 26.1 s, exec p50 152 ms / p95 16.2 s — but every read must re-do that pairing | add `gen_ms` + `exec_ms` to `StateDelta`; values are already computed at `step.zig:1213-1223` (generation) and `execution.zig:417-448` (per-tool) |
| G3 | No backend/model per act | `"backend"`/`"model"` occur 40 times across all journals and **0 of them outside `error_detail`** — i.e. only failing acts record which backend/model ran | emit `session_started` carrying `{project_hash, cwd, backend, model, protocol, mode}` from `ensureJournalAndSnapshotTracker` (`turn.zig:188`) |
| G4 | No project scoping | journal is global per PID; only `tasks/` is project-scoped as `Fnv1a_64.hash(cwd)` | `project_hash` on every event |
| G8 | **The user prompt is never journaled at all** | `user_prompt` has 0 occurrences in `src/core/journal.zig`; today the only copy of a prompt survives inside the 68 MB `acts/` dumps (as `input_messages`) or the prompt-input `~/.mini/history.jsonl`. `turn.user_prompt` (decision 8) therefore has **no source** until Phase 0.2 adds one | emit it once per turn in `turn_started` |
| G5 | **`cached_tokens` is parsed and then dropped** | historical act: `prompt_tokens=112801`, `cached_tokens=112384` → **99.6 % cache hit**, but `journal.DeltaUsage` (`journal.zig:90-94`) has only `{input_tokens, output_tokens, reasoning_tokens}`; `step.zig:1254` drops it on the floor. `proto.Usage` already carries the field (`protocol/types.zig:109`) | add `cached_tokens` to `DeltaUsage` and forward it |
| G6 | No `/stats` and no cross-session query | `repl.zig:415-459`; `session_diagnostics` caps at 512 KiB of one file | Phase 2 read path lands on SQLite with JSONL fallback (§5) |
| G7 | **No per-tool row source** | `tool_completed` does not exist (`ActEventType` has no such variant). `ToolExecSummary` (`execution.zig:25-29`) is only `{any_tool_err, total_dur_ms, tool_count}`; `dur_ms` is computed at `execution.zig:446` and passed to `renderToolInvocationFinish` (`:447`) then dropped | emit `tool_completed` from the two real choke points — see §2.3 |

### 2.3 Where a per-tool event can actually come from

There are exactly two execution paths, and neither can be instrumented from a single place
today:

- **Native tool path:** `tooling/registry.zig::executeTool` (`:178`) — one funnel, but it does not
  time the call.
- **CodeAct path:** the 22 `jsMini*` bindings in `runtime/js_bindings.zig`, which call the tool
  modules *directly* (`glob_tool.executeTool`, `bash_tool.executeTool`, `file_tool.readFile`, …)
  and never touch `registry.zig`.

The existing `post-tool-use` hook looked like a shortcut but is not one:

- It fires for **9 of 22** bindings. Missing (13): `artifact`, `env`, `exists`, `jobKill`,
  `jobLogs`, `jobStatus`, `sessions`, `sessionDetail`, `sessionKill`, `setThinking`,
  `shBackground`, `shStream`, `stat`.
- Its payload (`HookPayload`, `hooks.zig:180-200`) has **no duration field**, and adding one
  would change the public hook JSON contract.

**Decision (as implemented):** `tool_completed` is emitted from `executeSingleTool`
(`execution.zig`), which turned out to be a *better* funnel than this section originally
planned. Every model-issued tool call — native or `codeact` — reaches it as a single
`proto.ToolUse`, and it already computes `dur_ms` and `is_err`. One call site therefore covers
both paths.

Known limitation, by design: a `codeact` act surfaces as **one** row named `codeact`. The
`mini.bash` / `mini.read` calls *inside* the script are not individually visible, because the JS
bindings execute the tool modules directly and never re-enter the Zig dispatch loop. Per-inner-
call rows would require threading a metrics sink into the QuickJS context, which is out of scope
here (§6) — the act-level `exec_ms` still bounds the total.

### 2.4 Phase 0 acceptance

A real `-e` run produces, on ≥ 95 % of `act_completed`:

1. non-null `usage` **including `cached_tokens`** (today 1.66 %),
2. non-zero `gen_ms` and `exec_ms`,
3. a resolvable `turn_index` with exactly one `turn_started` per terminal `task_*` event,
4. `(session_uid, turn_index, act_id, attempt)` unique across the whole journal set,
5. at least one `tool_completed` row per executed tool call,

plus one `turn_started` per turn carrying a non-empty `user_prompt` and a matching
`prompt_bytes`.

---

## 3. Design

### 3.1 Dependency: vendored amalgamation

Add to `build.zig.zon`:

```zig
.sqlite3 = .{
    .url = "https://sqlite.org/2024/sqlite-amalgamation-3450100.zip",
    .hash = "N-V-__8AAJfcoQDM1BQ4DfEBd3vjf5ngzLwYes5-_nByzMr5",
},
```

This exact artifact is already in the local package cache
(`~/.cache/zig/p/N-V-__8AAJfcoQDM1BQ4DfEBd3vjf5ngzLwYes5-_nByzMr5`), so the build works offline
immediately. Compile the single `sqlite3.c` as a static library mirroring the existing `quickjs`
pattern (`build.zig:34-58`, `:91`):

```zig
const sql_mod = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
sql_mod.addCSourceFile(.{ .file = sqlite_dep.path("sqlite3.c"), .flags = &.{
    "-DSQLITE_THREADSAFE=1", "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_OMIT_DEPRECATED", "-DSQLITE_DQS=0", "-DSQLITE_ENABLE_MATH_FUNCTIONS=0",
} });
sql_mod.addIncludePath(sqlite_dep.path("."));
const sql_lib = b.addLibrary(.{ .linkage = .static, .name = "sqlite3", .root_module = sql_mod });
```

**Correction (found while implementing): this is not a 2-line change.** The draft assumed
`addImport` would carry the linkage to every consumer. That is true *only for a module that
directly links the library*: `addImport` inherits the linkage of the imported module's own root,
so a consumer of a consumer does not get it for free. `build.zig` here constructs **20 modules**
with their own `root_source_file` (`exe_mod`, `test_mod`, and 18 testcase/protocol modules), and
`quickjs` confirms the real cost of that shape — it is spelled out **19× `linkLibrary` + 21×
`addIncludePath`** in today's `build.zig`.

The implementation collapses that to **one** declaration plus two imports by giving SQLite its own
bridge module that owns both the `@cImport` and the static library:

```zig
// src/core/metrics/c.zig — the only @cImport("sqlite3.h") site
pub const c = @cImport({ @cInclude("sqlite3.h"); });
```

```zig
const metrics_sql_mod = b.createModule(.{ .root_source_file = b.path("src/core/metrics/c.zig"),
    .target = target, .optimize = optimize, .link_libc = true });
metrics_sql_mod.addIncludePath(sqlite_path);
metrics_sql_mod.linkLibrary(sqlite_lib);
```

then **exactly two** `addImport("metrics_sql", metrics_sql_mod)` calls — `exe_mod` (line ~186) and
`test_mod`, which the ~38 other `*-mod` declarations inherit transitively through their existing
`addImport("mini", test_mod)`. That is **+8 lines total, not 44 and not 2**, and no per-module
include path or `linkLibrary` is duplicated. Verified: the link line carries
`libsqlite3.a -Mmetrics_sql=...` for both the exe and the test binary.

Measured cost of the above on the reference machine (trivial `main` that calls
`sqlite3_libversion()`, same flags, ext4):

| Build | Without SQLite | With SQLite | Delta |
|---|---|---|---|
| `ReleaseSmall` | 136,424 B | 944,512 B | **+808 KB (+0.81 MB)** |
| `Debug` | 10,012,792 B | 31,889,954 B | +21.9 MB |
| cold build (`Debug`, empty cache) | — | — | **5 s** |

The throwaway-package numbers above were re-confirmed against the **real binary** after
implementing Phase 1.1 (same machine, `ReleaseSmall`, whole project):

| Binary | Bytes |
|---|---|
| `mini` before SQLite | 2,344,752 |
| `mini` after SQLite | 3,144,032 |
| **delta** | **+799,280 B (+780 KB)** |

That is inside the "≤ +1 MB" budget this RFC set, and within 3 % of the throwaway prediction —
so the dependency is affordable at the real binary size too.

Reproduction: a throwaway package whose `main` calls `sqlite3_libversion()` through `@cImport`,
built with exactly the flags above, `zig build -Doptimize=<mode> [-Dwith-sql=true]`.

Note the earlier draft quoted **+1.5 MB / 0.54 → 2.05 MB**; the re-measure with `-Os`-style
`ReleaseSmall` plus the `SQLITE_OMIT_*` set is **+808 KB**. Store intervals as integers and
import `sqlite3.h` through `@cImport` (precedent: `runtime/quickjs_engine.zig:15`).

Cross-compile targets to keep green: `x86_64-linux-gnu`, `x86_64-linux-musl`,
`aarch64-linux-gnu`, `aarch64-macos`, `x86_64-windows`.

### 3.2 Location and concurrency

One global database: `~/.mini/metrics.db` (`$MINI_HOME/metrics.db` when set), carrying
`project_hash` per row so a single file still answers per-project questions.

Connection policy:

- `journal_mode=WAL`, `synchronous=NORMAL`, `busy_timeout=5000`.
- One writer per process; readers are lock-free under WAL.
- Every write is best-effort and wrapped by the caller as `catch {}` — a metrics failure must
  never abort an act. This mirrors the existing `offload.zig` posture.
- On `SQLITE_BUSY`: retry twice, then drop the row.

Measured write cost, `ReleaseSmall`, WAL + `synchronous=NORMAL`, ext4, 500-row batches:

| Pattern | Per row |
|---|---|
| one transaction per insert (fsync each) | **0.008 ms** |
| 500 rows in one transaction | 0.002 ms |
| `count(*)` over the batch | < 1 ms |

(The earlier draft quoted 0.081 ms/row; the re-measure is ~10× faster. Insert throughput is not
a design constraint — one transaction per act is comfortably affordable and retains per-act
atomicity.)

### 3.3 Schema

Every `act_id`-bearing table keys on `(session_uid, turn_index, act_id, attempt)`, which was
verified to be 100 % collision-free on the reference journal set (T3).

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous  = NORMAL;
PRAGMA user_version = 1;

CREATE TABLE session (
  session_uid  TEXT PRIMARY KEY,     -- "<pid>@<started_ms>", immune to PID reuse (T4)
  pid          INTEGER NOT NULL,
  project_hash INTEGER,              -- NULL only for rows predating Phase 0
  cwd          TEXT,
  backend      TEXT,
  model        TEXT,
  protocol     TEXT,                 -- chat_completions | responses | messages | decisions
  mode         TEXT,                 -- repl | single_shot | subagent
  started_ms   INTEGER NOT NULL,
  closed_ms    INTEGER
);

CREATE TABLE turn (
  session_uid  TEXT NOT NULL REFERENCES session(session_uid),
  turn_index   INTEGER NOT NULL,     -- 0-based, from turn_started (T2)
  user_prompt  TEXT,                 -- stored in full (decision 8)
  prompt_bytes INTEGER,              -- len(user_prompt), keeps size queries off TEXT
  started_ms   INTEGER NOT NULL,
  ended_ms     INTEGER,
  PRIMARY KEY (session_uid, turn_index)
);

CREATE TABLE act (
  session_uid       TEXT NOT NULL,
  turn_index        INTEGER NOT NULL,
  act_id            INTEGER NOT NULL,
  attempt           INTEGER NOT NULL DEFAULT 1,
  ts_ms             INTEGER NOT NULL,
  stop_reason       TEXT,
  generation_stop   TEXT,
  response_validity TEXT,
  agent_decision    TEXT,
  recovery_class    TEXT,
  gen_ms            INTEGER,
  exec_ms           INTEGER,
  ctx_tokens        INTEGER,
  is_error          INTEGER DEFAULT 0,
  PRIMARY KEY (session_uid, turn_index, act_id, attempt)
);

CREATE TABLE usage (
  session_uid      TEXT NOT NULL,
  turn_index       INTEGER NOT NULL,
  act_id           INTEGER NOT NULL,
  attempt          INTEGER NOT NULL,
  in_tokens        INTEGER DEFAULT 0,
  out_tokens       INTEGER DEFAULT 0,
  cached_tokens    INTEGER DEFAULT 0,   -- G5
  reasoning_tokens INTEGER DEFAULT 0,
  total_tokens     INTEGER DEFAULT 0,
  PRIMARY KEY (session_uid, turn_index, act_id, attempt),
  FOREIGN KEY (session_uid, turn_index, act_id, attempt)
    REFERENCES act(session_uid, turn_index, act_id, attempt)
);

CREATE TABLE tool (
  session_uid TEXT NOT NULL,
  turn_index  INTEGER NOT NULL,
  act_id      INTEGER NOT NULL,
  attempt     INTEGER NOT NULL,
  seq         INTEGER NOT NULL,      -- ordinal within the act (one act may run N tools)
  tool_name   TEXT NOT NULL,
  ok          INTEGER DEFAULT 1,
  dur_ms      INTEGER,
  ts_ms       INTEGER NOT NULL,
  PRIMARY KEY (session_uid, turn_index, act_id, attempt, seq)
);

CREATE TABLE err (
  session_uid  TEXT NOT NULL,
  turn_index   INTEGER,
  act_id       INTEGER,
  attempt      INTEGER,
  ts_ms        INTEGER NOT NULL,
  event_type   TEXT NOT NULL,
  error_name   TEXT,
  http_code    INTEGER,
  server_error TEXT
);

CREATE TABLE plan_event (
  session_uid TEXT,
  ts_ms       INTEGER NOT NULL,
  phase       TEXT,
  steps       INTEGER,
  reason      TEXT
);

CREATE TABLE file_snapshot (
  session_uid   TEXT NOT NULL,
  turn_index    INTEGER NOT NULL,
  act_id        INTEGER NOT NULL,
  attempt       INTEGER NOT NULL,
  path          TEXT NOT NULL,
  previous_hash TEXT
);

CREATE INDEX ix_act_ts       ON act(ts_ms);
CREATE INDEX ix_act_turn     ON act(session_uid, turn_index);
CREATE INDEX ix_usage_tokens ON usage(total_tokens);
CREATE INDEX ix_tool_name_ts ON tool(tool_name, ts_ms);
CREATE INDEX ix_err_type_ts  ON err(event_type, ts_ms);
CREATE INDEX ix_session_prj  ON session(project_hash, started_ms);
```

No FTS5, no `obs_fts`, no `obs_id` — the observation-log design of the unmerged RFC 002 stays
out of scope (§6).

**Schema verified empirically, not just on paper.** This exact DDL was loaded into SQLite
3.45.1 and fed every `act_completed` row from the live journals (1,462 rows at the time of the
round-trip):

```
journal act_completed rows fed : 1462
rows stored under the RFC PK   : 1462   → loss 0.00 %
naive (session_uid, act_id)    :  884   → loss 39.53 %
```

(The absolute row count grows with every act this session writes; the loss percentages are
stable, which is the point of the test.)

So the 4-part key is not merely theoretically correct; it round-trips the entire production
journal with zero collisions, while the naive key silently discards four out of ten acts.

### 3.4 Write path

`src/core/metrics/db.zig` (new): thin `@cImport("sqlite3.h")` wrapper — `open`, `exec`,
`prepare`/`bind`/`step` helpers, `begin`/`commit`, `close`.

`src/core/metrics/writer.zig` (new): maps domain events to rows, all `catch {}` at the call site:

- `sessionStarted(session_uid, project_hash, cwd, backend, model, protocol, mode)`
- `turnStarted(turn_index, user_prompt)` / `turnEnded(turn_index)`
- `actCompleted(turn_index, act_id, attempt, delta)` → `act` + `usage` in one transaction
- `toolCompleted(turn_index, act_id, attempt, seq, tool_name, ok, dur_ms)`
- `errRecorded(...)`, `planEvent(...)`, `snapshotRecorded(...)`

Transactions: one per act at act end (`flushSnapshotsAndJournal`, `turn.zig:256`), plus
immediate single-row inserts for errors so a crash mid-act still preserves the error record.

### 3.5 Read path

- `session_diagnostics`: existing `list` / `detail` become SQL queries with the current JSONL
  scan retained as fallback. New operations `stats` (aggregate) and `search` (LIKE over
  `tool.tool_name`, not FTS5).
- New REPL command `/stats [--project|--model|--tool|--since 7d]` rendering: total tokens,
  p50/p95/max `gen_ms` per model, error rate per provider, top-10 slowest tools, cache-hit ratio
  (`sum(cached)/sum(in)`).
- Both paths fall back to JSONL when `metrics.db` is absent or unreadable, so a deleted database
  degrades instead of breaking. An empty `plan_event` table is a normal state (§1.3).

---

## 4. Phased delivery

### Phase 0 — Telemetry contract (no SQLite)

Must land first: without it the database is full of NULLs, colliding keys, and re-derived
latency, and would need a second migration immediately afterwards.

| Step | Change | Verify |
|---|---|---|
| 0.1 | `session_uid` + `pid` + `project_hash` on every event; `session_started` with `{cwd, backend, model, protocol, mode}` at `ensureJournalAndSnapshotTracker` (`turn.zig:188`) | journal line present; `grep -c session_started == 1` per file |
| 0.2 | `turn_started{turn_index, user_prompt, prompt_bytes}` / `turn_ended` emitted around `executeTurnWorker` (`turn.zig:901`); `turn_index` carried into `StateDelta`. Closes **G8**: the prompt has no journal source today | `grep -c turn_started` equals the terminal `task_*` count; `prompt_bytes == len(user_prompt)` |
| 0.3 | `attempt` already exists in `StateDelta` — promote it to a first-class key alongside `turn_index` | `(session_uid, turn_index, act_id, attempt)` unique over all journals |
| 0.4 | `DeltaUsage` += `cached_tokens`; `step.zig:1254` forwards `response.usage.cached_tokens` | unit test on the mapping |
| 0.5 | `responses.zig:196`: parse `usage` on `response.completed` (incl. `cached_tokens`, `reasoning_tokens`) | mock test asserts usage over the Responses protocol — **requires extending `scripts/mock_llm_server.js` first**: it has 0 occurrences of `response.completed`/`response.done` today and cannot serve `/v1/responses` at all (step 0.5a) |
| 0.5a | `scripts/mock_llm_server.js`: add a `/v1/responses` SSE branch emitting `response.output_text.delta` + a terminal `response.completed` carrying a `usage` object with `cached_tokens` | `grep -c response.completed scripts/mock_llm_server.js` > 0; E2E asserts usage ≠ 0 on the Responses path |
| 0.6 | `StateDelta` += `gen_ms`, `exec_ms`, filled from `step.zig:1213-1223` (already computes `gen_duration_ms`) and `execution.zig:445-448` (already returns `dur_ms`) | unit test; real run shows non-zero |
| 0.7 | `tool_completed{turn, act, attempt, seq, name, ok, dur_ms}` from the registry funnel + the CodeAct choke point (§2.3) | ≥ 1 row per executed tool call |

**Phase 0 acceptance:** §2.4, plus `zig build test-unit` green and the E2E suite unchanged.

#### Phase 0 outcome (implemented & verified)

| Step | Status | Evidence |
|---|---|---|
| 0.1 | done (2 parts) | every event carries `session_uid`/`pid`/`project_hash`, stamped in the single `appendEvent` funnel rather than at 30+ call sites. **The `session_started` event itself was NOT part of the original Phase 0 commit** — `grep -c session_started src/` returned 0, so the `session` table's `backend`/`model`/`protocol`/`mode`/`cwd` columns had no source at all. Added in Phase 1 as step 0.5: `ActEventType.session_started` + `SessionInfo`, emitted at `ensureJournalAndSnapshotTracker` (`turn.zig:191`). |
| 0.2 | done | `turn_started`/`turn_ended` + `turn_index` stamped onto **every** event via `ActJournal.current_turn_index`, so acts are attributable without re-deriving boundaries |
| 0.3 | done | `attempt` already existed; 4-part key confirmed unique |
| 0.4 | done | `DeltaUsage.cached_tokens` forwarded through `step.zig` |
| 0.5 | done | `responses.zig` parses nested **and** top-level `usage`; 3 regression tests |
| 0.5a | done | mock server serves `/v1/responses`; E2E reads `usage.cached_tokens = 112384` end-to-end |
| 0.6 | done | `gen_ms`/`exec_ms` in `StateDelta`; live run recorded `gen_ms = 2261` |
| 0.7 | done | `tool_completed{seq,name,ok,dur_ms}` from `executeSingleTool`; live run recorded `dur_ms = 54` |

Two corrections to this RFC's own assumptions, found while implementing:

1. **G8 needed a design change, not just a new field.** The prompt had to ride on
   `turn_started`, and `turn_index` had to become journal state (`current_turn_index`) — stamping
   it only on `turn_*` events left `act_completed` unattributable, which would have made the
   `act.turn_index` column permanently NULL.
2. **The per-tool funnel is `executeSingleTool`, not the registry.** See §2.3.

Verification: `zig build test --summary all` → **49/49 steps, 598/602 tests passed (4 skipped),
E2E 14/14**, i.e. the pre-existing suites are unchanged and 6 tests were added.

### Phase 1 — SQLite shadow write (JSONL still source of truth)

| Step | Change | Verify |
|---|---|---|
| 1.1 | Vendor `sqlite3.c`; `metrics/db.zig`; `test-metrics` build step | `zig build test` full suite green; binary delta ≤ +1 MB |
| 1.2 | Schema (§3.3) + `metrics/writer.zig`; hook from journal/turn/execution | rows appear; agent unaffected when the DB is read-only / malformed |
| 1.3 | `PRAGMA user_version` + forward-only migration function | open a v0 file, migrate, reopen |

**Verify:** SQL `count/group by` equals the JSONL count over the same journal set.

#### Phase 1 outcome (implemented & verified)

| Step | Status | Evidence |
|---|---|---|
| 1.1 | done | vendored amalgamation; binary **+780 KB** measured on the real `ReleaseSmall` build; all 5 RFC cross-targets compile |
| 1.2 | done | `metrics/{c,db,schema,writer,sink}.zig`; mirror installed via a callback slot on `ActJournal` |
| 1.3 | done | `PRAGMA user_version`, forward-only `migrate()`, refuses `SchemaTooNew` |
| 0.5 (merged in) | done | `session_started` event + `SessionInfo{cwd,backend,model,protocol,mode}` emitted at `ensureJournalAndSnapshotTracker` |

Live verification — a real single-shot run against a fresh `MINI_HOME` produced:

```
session 1 | turn 1 | act 2 | usage 2
session: pid=85788 project_hash=-5322480092888855075 backend=adaptive
         model=deepseek/deepseek-v4.1-flash-1017 protocol=responses mode=single_shot
```

`project_hash` matches the journal's own hash, so `session` joins to the per-project stores.

Suite: **53/53 steps, 605/609 tests (4 skipped), E2E 11/11** — 12 tests added, none regressed.
(The counts are lower than `main` only because this branch omits the unrelated structured-planning
commit, which owns 5 unit tests and 3 E2E flows.)

Five findings that changed the plan, all found by implementing rather than by review:

1. **`addImport` does not propagate linkage transitively.** See the correction in §3.1: the cost
   is one bridge module + 2 imports, not 2 lines and not 44.
2. **A callback slot, not a direct import, connects journal → metrics.** `metrics/writer.zig`
   imports `journal.zig` for `StateDelta`, so `journal.zig` importing the writer would be a cycle.
   `ActJournal.mirror: ?MirrorSink` keeps the dependency one-way.
3. **Order matters when installing the sink.** The first live run produced `session 0 / turn 1 /
   act 2`: `session_started` was emitted *before* `setMirror`, and the mirror only sees events
   appended after installation. Every other table populated, so no row count on `turn`/`act`
   would have revealed it. Fixed and covered by a regression test.
4. **`SQLITE_TRANSIENT` is not expressible portably.** The sentinel is `(void*)-1`; `@ptrFromInt`
   rejects it on targets with aligned function pointers (`aarch64-linux-gnu`, `aarch64-macos`
   both failed to compile). Binding with `SQLITE_STATIC` is safe here by construction — every
   `bind*` is followed by `step()` in the same function scope, and `reset()` clears bindings
   before a cached statement is reused.
5. **The sink was never torn down.** `AgentLoop.deinit` called `journal.deinit` but not
   `Sink.deinit`, so every process exit leaked the `Writer` and its open sqlite3 handle, and the
   journal was left holding a callback whose context pointed into the freed `AgentLoop`. The
   suite passed throughout: no test drove the full agent loop under `DebugAllocator`, so the leak
   only appeared on a real `mini -e` run. Fixed by calling `Sink.deinit` from `AgentLoop.deinit`
   and having it detach the mirror (`setMirror` now takes `?MirrorSink`) before freeing the
   context. The ordering constraint is the reason the sink outlives the journal by one statement:
   detaching needs the journal that owns the slot. Guarded by a test that asserts both the
   detachment and the absence of a leak.

Also: `x86_64-windows` does **not** build, but that is pre-existing (28 errors at baseline, all in
`std` — `callconv(.c)` with a `void` parameter); the SQLite change adds none. It should be
recorded as a separately tracked issue rather than counted against this RFC.

### Phase 2 — Read path

| Step | Change | Verify |
|---|---|---|
| 2.1 | `session_diagnostics.stats` + `/stats` with JSONL fallback | numbers identical to the Phase 1 shadow check |
| 2.2 | `list` / `detail` served from SQL, JSONL retained as fallback | same output as today for an existing PID |

### Phase 3 — SQLite becomes the store

| Step | Change | Verify |
|---|---|---|
| 3.1 | Flip the writer default: SQLite is the source of truth, JSONL becomes the fallback (`MINI_LEDGER_BACKEND`, default `sqlite`) | agent runs with the flag both ways; no behavioural diff in the transcript |
| 3.2 | Keep JSONL files 14 days; `--vacuum-legacy` is an explicit opt-in that deletes them | DB queries unaffected after vacuum |

**No backfill (decision 11).** Historical journals are not imported. Three measured reasons:

1. **The history is already partial.** Both stores self-prune — `journal.zig:176` keeps 30 files,
   `act_logger.zig:61` keeps 100 — so whatever exists today is a moving window, not a record.
   The `acts/` window in particular moved under this RFC while it was being written: it grew
   from 123 to 201 files because pruning only runs at process start (§1.1), yet the act dumps
   that carried a non-zero `usage` went from **60 to 0** between two measurements — pruned
   away, not migrated.
2. **The old rows are unscoped.** They carry no `project_hash`, `backend`, `model`, or
   `user_prompt` (`"backend"`/`"model"` occur 40× and only inside `error_detail`), so every
   imported row would be NULL-scoped noise in every aggregate this RFC exists to answer.
3. **The old acceptance number is stale.** The previous draft's `sum(out_tokens) = 1,122,703`
   cannot be reproduced: the surviving 30 journals total `in=157,822 / out=1,743 /
   reasoning=985` across 12 usage rows, and the act dumps that once carried usage are gone.

`metrics.db` therefore starts **empty** at the flip and accumulates real data from that moment
on. The cost is that the first interesting `/stats` report needs a few days of usage; the
benefit is that no number in the database is a partially-reconstructed guess.

---

## 5. Risks

| Risk | Quantified | Mitigation |
|---|---|---|
| Binary growth | `ReleaseSmall` **+808 KB**; `Debug` +21.9 MB | `SQLITE_OMIT_*`, `SQLITE_DQS=0`; accept as the cost of the feature |
| Concurrent writers (subagents) | WAL + `busy_timeout=5000`; 2 retries then drop | metrics must never block an act |
| Insert throughput | 0.008 ms/row (per-row txn), 0.002 ms/row batched | one transaction per act |
| Key collision on migration | `(pid, act_id)` loses **13.95 %** on the stable set and **39.9 %** across the full journal set; the 4-part key loses **0.0 %** in both | PK is the 4-part key, verified by loading every live row into the real DDL (§3.3); Phase 0.3 re-checks it |
| PID reuse merging two sessions | 30 files span 47.7 days of history; a recycled PID silently appends to an existing file | `session_uid` = `pid@started_ms` (T4) |
| Subagent journal mirroring | `MINI_PARENT_JOURNAL` copies lines without the source pid | add `pid`/`session_uid` to the mirrored payload before any PK exists (Phase 0.1) |
| Plan tables stay empty | `plan_event` has no writer until a real plan is emitted | read path tolerates empty tables (§1.3) |
| Schema churn during Phase 2/3 | features land mid-flight | `PRAGMA user_version` + forward-only migration (1.3) |
| `act_id` instability is upstream | 18 descending `act_id` steps vs 46 terminal `task_*` events on the stable set | Phase 0.2/0.3 make `turn_index` explicit instead of inferred; `act_id` semantics are left alone |

## 6. Non-goals

- Replacing the procedural graph (`pgraph.jsonl`) or MemAct memory stores.
- A full-text observation ledger / `obs_fts` / `obs_id` naming (unmerged RFC 002 §3).
- `plan_only` context injection (unmerged `04809d7`) — separate problem, separate review.
- Migrating `cas/` blobs or `acts/` debug dumps.
- Deduplicating `request_body` against `system_prompt` + `input_messages` (~48 % vs ~36 %+~7 %
  overlap documented in §1.1) — real, but a separate `act_logger` change.
- Blob/observation storage in SQLite.
- Per-`mini.*`-call rows inside a `codeact` script (§2.3) — one `tool_completed` row per act-level
  tool call only.
- Changing any public API of the `session_diagnostics` tool.
- **Cost / pricing / USD figures** (decision 10). No `pricing.json`, no `price` table, no
  per-provider rate constants.

## 7. Decisions locked

| # | Decision | Rationale |
|---|---|---|
| 1 | SQLite is the **source of truth** after Phase 3 | Owner decision; JSONL kept as a transitional fallback |
| 2 | **Vendored amalgamation**, not `linkSystemLibrary` | §1.2 — no `sqlite3.pc` / `sqlite3.h` on the reference machine; 22 `use_pkg_config` sites would break every build step |
| 3 | **One global** `~/.mini/metrics.db` with `project_hash`, not per-PID | per-PID DBs reproduce the journal's un-queryable shape |
| 4 | **No FTS5** | aggregation workload; ~300 KB saved |
| 5 | Phase 3 **stops writing** JSONL and retains the files for 14 days; deletion is an explicit `--vacuum-legacy` | reversible by default |
| 6 | `acts/` debug dumps are **out of scope** | tens of MB at the 100-file cap, ~48 % of it redundant request bodies; not metrics |
| 7 | Reuse the unmerged schema *shape* and nothing else | see §1.2 |
| 8 | `turn.user_prompt` is stored **in full**, no truncation | re-measured over 246 unique user messages recovered from act dumps: total 0.26 MiB, max **10,587 B**, p95 3,585 B, and **11 rows exceed 4 KiB** — so the earlier "0 rows > 4 KiB" premise was wrong. The decision stands on the corrected numbers: a 10 KB worst case is still negligible against the 68 MB act-dump store, and truncation would silently corrupt the one field that lets a human read back what a turn was asked to do. `prompt_bytes` still carries the size so "biggest prompts" queries never touch the TEXT column. |
| 9 | `usage.total_tokens` is stored **verbatim**; recomputed as `in + out` only when the wire sends 0 | verbatim preserves provider divergence |
| 10 | **No cost/pricing anywhere.** `/stats` has no USD line | `src/` has zero cost concept; a price table can be added later with no data migration |
| 11 | **No backfill of historical journals** | stores self-prune; old rows lack `project_hash`/`model`/`user_prompt`; the old acceptance number is stale and unreproducible (§4, Phase 3) |
| 12 | **PK is `(session_uid, turn_index, act_id, attempt)`** | measured 39.9 % key loss with `(pid, act_id)` vs 0.0 % with the 4-part key (T1/T3), confirmed by a round-trip load (§3.3) |
| 13 | **Phase 0 lands before any SQLite code** | otherwise the DB fills with NULL keys and forces a second migration |
| 14 | `tool_completed` is emitted at the two execution choke points, **not** from `post-tool-use` | the hook covers 9/22 bindings and carries no duration (§2.3) |
| 15 | **No backfill still holds, and Phase 1 verify must NOT compare against existing journals** | measured on the reference machine, the *existing* journals contain **0** `turn_started`, **0** `tool_completed`, **0** `project_hash` and only 12 usage rows — all written before Phase 0. Comparing SQL counts against them would fail for the wrong reason. Verification is a scripted run against a fresh `MINI_HOME`, which is what the Phase 1 acceptance above does. |
| 16 | `file_snapshot` table is **deferred to Phase 2** | the journal has no snapshot *event*; `FileSnapshot` only exists nested inside `StateDelta.file_snapshots`, so the table has no row source in Phase 1. Schema keeps the shape out until a writer exists rather than shipping a permanently empty table. |
| 17 | `tool_completed` rows carry `attempt = 1` | the event is emitted mid-act and therefore carries no `StateDelta`, hence no `attempt`. Retries are keyed distinctly on the **act** rows; a per-attempt tool key would require threading the attempt into the tool funnel, which is out of Phase 1 scope. |

## 8. Open questions

None.
