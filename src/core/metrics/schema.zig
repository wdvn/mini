//! core/metrics/schema.zig — DDL for the metrics store (RFC 002 §3.3).
//!
//! Every act-bearing table keys on the 4-part key
//! `(session_uid, turn_index, act_id, attempt)`. Measured on the reference
//! journal set, the naive `(pid, act_id)` key collapses 1,470 rows to 884
//! (39.9 % loss) while the 4-part key loses nothing, because `act_id` restarts
//! every turn and retries re-use it.
//!
//! No FTS5 (aggregation workload, ~300 KB of binary saved) and no cost/pricing
//! columns (decision 10).

const std = @import("std");
const db_mod = @import("db.zig");

/// Schema v2 (Phase 2.0): `file_snapshot`. Kept as a separate step rather than
/// folded into `ddl_v1` because databases created by Phase 1 already report
/// `user_version = 1`; editing v1 in place would leave them permanently without
/// the table.
///
/// `previous_content_hash` is null for a newly created file (no CAS entry),
/// which is why the column is nullable rather than defaulted to "".
const ddl_v2 =
    \\CREATE TABLE IF NOT EXISTS file_snapshot (
    \\  session_uid   TEXT NOT NULL,
    \\  turn_index    INTEGER NOT NULL,
    \\  act_id        INTEGER NOT NULL,
    \\  attempt       INTEGER NOT NULL,
    \\  path          TEXT NOT NULL,
    \\  previous_hash TEXT,
    \\  seq           INTEGER NOT NULL DEFAULT 0,
    \\  ts_ms         INTEGER NOT NULL,
    \\  PRIMARY KEY (session_uid, turn_index, act_id, attempt, path)
    \\);
    \\CREATE INDEX IF NOT EXISTS ix_snap_path_ts ON file_snapshot(path, ts_ms);
;

/// Schema v3 (Phase 2.A): `act.started_ms` and `plan_event.event_type`.
///
/// `act` stored only `ts_ms` (completion), so per-act wall-clock latency — and
/// therefore the whole thinking profile rendered by `session_diagnostics.detail`
/// — was unreachable from SQL even though `act_started` is the single most
/// frequent journal event (2,003 of 8,049 on the reference set). Nullable
/// because Phase 1/2 rows predate the column and because a crashed act may
/// never have emitted `act_started`.
///
/// `plan_event` had no discriminator, so `plan_phase_changed`,
/// `plan_step_verified` and `plan_review_outcome` were indistinguishable once
/// stored — yet `session_diagnostics` counts all three separately. Both
/// columns ship in one step because neither has been released.
///
/// Spelled as plain strings rather than a multiline literal because ALTER TABLE
/// has no `IF NOT EXISTS`, so each step is applied conditionally (`hasColumn`)
/// instead of being one batch.
pub const ddl_v3_act_started = "ALTER TABLE act ADD COLUMN started_ms INTEGER;";
pub const ddl_v3_plan_event_type = "ALTER TABLE plan_event ADD COLUMN event_type TEXT;";

/// Schema v4 (Phase 2.2): `event_log`, the mirror of the journal *stream*.
///
/// `list`/`detail` are not aggregates: they answer "what happened most recently,
/// in what order" and they render the last 10-20 events verbatim. No table above
/// can serve that. `act` stores one row per act and keeps only the *final*
/// `agent_decision`; the events that dominate a journal (`act_started`,
/// `llm_generation_ended`, `agent_decision`, `task_*`, `skill_loaded`,
/// `rollback_completed`, `post_compact_reinject`) had no mirror at all — 4 of 29
/// types were mapped. Porting `detail` on that store would have silently dropped
/// its Recent Events section and half its thinking profile, which is exactly the
/// regression decision 20 forbids.
///
/// Deliberately a **log**, not an index:
///   - no PRIMARY KEY, so a replayed or duplicated event is a second row rather
///     than an error. The store is a shadow (decision 1 keeps JSONL
///     authoritative until Phase 3), and a dropped or doubled debug line costs a
///     line of `detail` output, not a number.
///   - `act_id` is nullable because half the event types carry none.
///   - the derived columns only exist to make the thinking profile a query
///     (`response_validity` / `recovery_class` / `attempt`) instead of a
///     re-derivation from prose.
///   - retention keeps the `event_log_retention_sessions` most recent sessions
///     (see `writer.zig`), because this is the only unbounded table in the
///     schema: an act costs one row in `act` but ~4 rows here.
pub const ddl_v4_event_log =
    \\CREATE TABLE IF NOT EXISTS event_log (
    \\  session_uid       TEXT NOT NULL,
    \\  ts_ms             INTEGER NOT NULL,
    \\  act_id            INTEGER,
    \\  event_type        TEXT NOT NULL,
    \\  description       TEXT,
    \\  response_validity TEXT,
    \\  recovery_class    TEXT,
    \\  attempt           INTEGER
    \\);
    \\CREATE INDEX IF NOT EXISTS ix_event_uid_ts ON event_log(session_uid, ts_ms);
    \\CREATE INDEX IF NOT EXISTS ix_event_uid_act ON event_log(session_uid, act_id);
;

/// Sessions whose events `event_log` keeps (RFC 002 decision 22).
///
/// The cap counts **sessions**, not rows and not days. Rows is the wrong unit: it
/// is proportional to event verbosity, so one chatty session can evict a dozen
/// quiet ones. Days is worse: it is not monotonic in history size, and a day
/// cutoff in the journal plus a row cap here could delete the same events twice
/// over — the exact conflict the Phase 3 handoff told step 3.2 to avoid.
///
/// 100 is the same window the journal keeps (`journal.default_max_journal_sessions`,
/// one file per session), so both stores hold the same sessions and neither can
/// contradict the other about which history exists. Sized from the measured shape
/// of a journal — ~300 events/session — so 100 sessions stay well under a few MB
/// while `list`/`detail` still find everything they are asked about.
pub const event_log_retention_sessions: usize = 100;

/// The v1 DDL, exposed only so tests can construct a pre-v2 database.
pub const ddl_v1_test = ddl_v1;

/// Current schema version. Bump together with a new step in `migrate`.
pub const current_version: i64 = 4;

pub const ddl_v1 =
    \\CREATE TABLE IF NOT EXISTS session (
    \\  session_uid  TEXT PRIMARY KEY,
    \\  pid          INTEGER NOT NULL,
    \\  project_hash INTEGER,
    \\  cwd          TEXT,
    \\  backend      TEXT,
    \\  model        TEXT,
    \\  protocol     TEXT,
    \\  mode         TEXT,
    \\  started_ms   INTEGER NOT NULL,
    \\  closed_ms    INTEGER
    \\);
    \\CREATE TABLE IF NOT EXISTS turn (
    \\  session_uid  TEXT NOT NULL,
    \\  turn_index   INTEGER NOT NULL,
    \\  user_prompt  TEXT,
    \\  prompt_bytes INTEGER,
    \\  started_ms   INTEGER NOT NULL,
    \\  ended_ms     INTEGER,
    \\  act_count    INTEGER,
    \\  PRIMARY KEY (session_uid, turn_index)
    \\);
    \\CREATE TABLE IF NOT EXISTS act (
    \\  session_uid       TEXT NOT NULL,
    \\  turn_index        INTEGER NOT NULL,
    \\  act_id            INTEGER NOT NULL,
    \\  attempt           INTEGER NOT NULL DEFAULT 1,
    \\  ts_ms             INTEGER NOT NULL,
    \\  stop_reason       TEXT,
    \\  generation_stop   TEXT,
    \\  response_validity TEXT,
    \\  agent_decision    TEXT,
    \\  recovery_class    TEXT,
    \\  gen_ms            INTEGER,
    \\  exec_ms           INTEGER,
    \\  ctx_tokens        INTEGER,
    \\  is_error          INTEGER DEFAULT 0,
    \\  PRIMARY KEY (session_uid, turn_index, act_id, attempt)
    \\);
    \\CREATE TABLE IF NOT EXISTS usage (
    \\  session_uid      TEXT NOT NULL,
    \\  turn_index       INTEGER NOT NULL,
    \\  act_id           INTEGER NOT NULL,
    \\  attempt          INTEGER NOT NULL,
    \\  in_tokens        INTEGER DEFAULT 0,
    \\  out_tokens       INTEGER DEFAULT 0,
    \\  cached_tokens    INTEGER DEFAULT 0,
    \\  reasoning_tokens INTEGER DEFAULT 0,
    \\  total_tokens     INTEGER DEFAULT 0,
    \\  PRIMARY KEY (session_uid, turn_index, act_id, attempt)
    \\);
    \\CREATE TABLE IF NOT EXISTS tool (
    \\  session_uid TEXT NOT NULL,
    \\  turn_index  INTEGER NOT NULL,
    \\  act_id      INTEGER NOT NULL,
    \\  attempt     INTEGER NOT NULL,
    \\  seq         INTEGER NOT NULL,
    \\  tool_name   TEXT NOT NULL,
    \\  ok          INTEGER DEFAULT 1,
    \\  dur_ms      INTEGER,
    \\  ts_ms       INTEGER NOT NULL,
    \\  PRIMARY KEY (session_uid, turn_index, act_id, attempt, seq)
    \\);
    \\CREATE TABLE IF NOT EXISTS err (
    \\  session_uid  TEXT NOT NULL,
    \\  turn_index   INTEGER,
    \\  act_id       INTEGER,
    \\  attempt      INTEGER,
    \\  ts_ms        INTEGER NOT NULL,
    \\  event_type   TEXT NOT NULL,
    \\  error_name   TEXT,
    \\  http_code    INTEGER,
    \\  server_error TEXT
    \\);
    \\CREATE TABLE IF NOT EXISTS plan_event (
    \\  session_uid TEXT,
    \\  ts_ms       INTEGER NOT NULL,
    \\  phase       TEXT,
    \\  steps       INTEGER,
    \\  reason      TEXT
    \\);
    \\CREATE INDEX IF NOT EXISTS ix_act_ts       ON act(ts_ms);
    \\CREATE INDEX IF NOT EXISTS ix_act_turn     ON act(session_uid, turn_index);
    \\CREATE INDEX IF NOT EXISTS ix_usage_tokens ON usage(total_tokens);
    \\CREATE INDEX IF NOT EXISTS ix_tool_name_ts ON tool(tool_name, ts_ms);
    \\CREATE INDEX IF NOT EXISTS ix_err_type_ts  ON err(event_type, ts_ms);
    \\CREATE INDEX IF NOT EXISTS ix_session_prj  ON session(project_hash, started_ms);
;

/// Applies forward-only migrations until `current_version` is reached.
///
/// PSEUDOCODE:
///   1. Read PRAGMA user_version (0 on a fresh file).
///   2. Refuse to run against a *newer* file rather than corrupting it.
///   3. Apply each step in its own transaction, then bump user_version.
///
/// Every statement is `IF NOT EXISTS`, so re-running after a crash between DDL
/// and the version bump is safe.
pub fn migrate(db: *db_mod.Db) !void {
    const version = try db.userVersion();
    if (version > current_version) return error.SchemaTooNew;
    if (version == current_version) return;

    if (version < 1) {
        try db.begin();
        errdefer db.rollbackQuiet();
        try db.exec(ddl_v1);
        try db.exec("PRAGMA user_version = 1;");
        try db.commit();
    }
    if (version < 2) {
        try db.begin();
        errdefer db.rollbackQuiet();
        try db.exec(ddl_v2);
        try db.exec("PRAGMA user_version = 2;");
        try db.commit();
    }
    if (version < 3) {
        // ALTER TABLE is not `IF NOT EXISTS`-guarded, and re-running after a
        // crash between the DDL and the version bump would fail on the
        // duplicate column. A fresh v3 file reaches here too, so the step is
        // skipped only when the column already exists.
        try db.begin();
        errdefer db.rollbackQuiet();
        if (!try hasColumn(db, "act", "started_ms")) try db.exec(ddl_v3_act_started);
        if (!try hasColumn(db, "plan_event", "event_type")) try db.exec(ddl_v3_plan_event_type);
        try db.exec("PRAGMA user_version = 3;");
        try db.commit();
    }
    if (version < 4) {
        try db.begin();
        errdefer db.rollbackQuiet();
        try db.exec(ddl_v4_event_log);
        try db.exec("PRAGMA user_version = 4;");
        try db.commit();
    }
}

/// True when `table` already has `column`. Used to make the v3 step re-runnable.
fn hasColumn(db: *db_mod.Db, table: []const u8, column: []const u8) !bool {
    var buf: [256]u8 = undefined;
    const sql = try std.fmt.bufPrintZ(&buf, "SELECT count(*) FROM pragma_table_info('{s}') WHERE name = '{s}';", .{ table, column });
    return (try db.queryInt(std.heap.page_allocator, sql)) > 0;
}

/// Opens the database at `path` and migrates it to `current_version`.
pub fn openAndMigrate(path: []const u8, alloc: std.mem.Allocator) !db_mod.Db {
    var db = try db_mod.Db.open(path, alloc);
    errdefer db.close();
    try migrate(&db);
    return db;
}

test "migrate creates the schema and is idempotent" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/mini_metrics_schema_test_{d}.db", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        var db = try openAndMigrate(path, alloc);
        defer db.close();
        try std.testing.expectEqual(current_version, try db.userVersion());
    }
    {
        // Re-open: must be a no-op, not an error.
        var db = try openAndMigrate(path, alloc);
        defer db.close();
        try std.testing.expectEqual(current_version, try db.userVersion());
    }
}

test "migrate refuses a newer schema version" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/mini_metrics_future_test_{d}.db", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try db.exec("PRAGMA user_version = 99;");
    try std.testing.expectError(error.SchemaTooNew, migrate(&db));
}
