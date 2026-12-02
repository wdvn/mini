//! testcases/test_metrics_shadow.zig — Phase 1 shadow-write verification.
//!
//! The RFC's Phase 1 acceptance is "SQL count == JSONL count": every act, token
//! and tool call observed by the journal must be readable back as a row.
//! These tests drive the real writer against a temp database and then read the
//! rows back with real SQL, so they fail if the schema, the bindings or the
//! transaction handling drift.

const std = @import("std");
const mini = @import("mini");
const writer_mod = mini.metrics_mod.writer;
const db_mod = mini.metrics_mod.db;
const journal_mod = mini.journal_mod;
const schema_mod = mini.metrics_mod.schema;

// libc env access, same pattern as journal.zig's own tests.
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

const uid = "4242@1700000000000";

fn tmpDbPath(buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/mini_metrics_shadow_{d}_{d}.db", .{
        std.c.getpid(),
        @import("mini").utils.milliTimestamp(),
    });
}

test "act + usage land in one transaction with a stable 4-part key" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    // Same act_id, different turns: the naive (session_uid, act_id) key would
    // collapse these two rows into one.
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .attempt = 1, .gen_ms = 2261, .exec_ms = 54, .usage = .{
            .input_tokens = 112801,
            .output_tokens = 42,
            .cached_tokens = 112384,
            .reasoning_tokens = 7,
        } },
    });
    // Retry of the same act: distinct attempt.
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1100,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .attempt = 2, .gen_ms = 100, .exec_ms = 5 },
    });
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 1,
        .act_id = 1,
        .ts_ms = 1200,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .attempt = 1 },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 3), try db.queryInt(alloc, "SELECT count(*) FROM act;"));
    // cached_tokens is the field Phase 0 added; without it a cost figure is
    // up to ~250x wrong on cached traffic.
    try std.testing.expectEqual(
        @as(i64, 112384),
        try db.queryInt(alloc, "SELECT cached_tokens FROM usage;"),
    );
    try std.testing.expectEqual(
        @as(i64, 2261),
        try db.queryInt(alloc, "SELECT gen_ms FROM act WHERE attempt = 1 AND turn_index = 0;"),
    );
}

test "turn stores the full prompt and prompt_bytes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    const prompt = "refactor the metrics store";
    w.turnStarted(.{
        .session_uid = uid,
        .turn_index = 0,
        .user_prompt = prompt,
        .prompt_bytes = prompt.len,
        .started_ms = 1000,
    });
    w.turnEnded(uid, 0, 2000, 3);

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(prompt, try db.queryText(alloc, "SELECT user_prompt FROM turn;", &out));
    try std.testing.expectEqual(
        @as(i64, @intCast(prompt.len)),
        try db.queryInt(alloc, "SELECT prompt_bytes FROM turn;"),
    );
    try std.testing.expectEqual(@as(i64, 3), try db.queryInt(alloc, "SELECT act_count FROM turn;"));
}

test "tool rows are queryable by name and duration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    // One act issuing two tools: `seq` must distinguish them.
    w.toolCompleted(.{ .session_uid = uid, .turn_index = 0, .act_id = 1, .attempt = 1, .seq = 0, .tool_name = "bash", .ok = true, .dur_ms = 54, .ts_ms = 1000 });
    w.toolCompleted(.{ .session_uid = uid, .turn_index = 0, .act_id = 1, .attempt = 1, .seq = 1, .tool_name = "file_read", .ok = false, .dur_ms = 7, .ts_ms = 1001 });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 2), try db.queryInt(alloc, "SELECT count(*) FROM tool;"));
    try std.testing.expectEqual(@as(i64, 54), try db.queryInt(alloc, "SELECT dur_ms FROM tool WHERE tool_name = 'bash';"));
    // The slowest-tool query the whole migration exists to enable.
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "bash",
        try db.queryText(alloc, "SELECT tool_name FROM tool ORDER BY dur_ms DESC LIMIT 1;", &out),
    );
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM tool WHERE ok = 0;"));
}

test "a corrupt database degrades instead of aborting" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    // Write garbage where a database should be.
    {
        const cwd = std.Io.Dir.cwd();
        var f = try cwd.createFile(io, path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "this is not a sqlite database");
    }

    // init must return null, and every write must be a no-op rather than a crash.
    try std.testing.expect(writer_mod.Writer.init(alloc, path) == null);
}

test "empty usage is stored as no usage row, not a zeroed one" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .attempt = 1 },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    // Precision matters: a zero row would fake a 0-token act and drag every
    // average down, so absence must stay absence.
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM act;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc, "SELECT count(*) FROM usage;"));
}

test "session_started is mirrored when the sink is installed first" {
    // Regression: the sink only sees events appended AFTER setMirror. Emitting
    // session_started before installing it silently left the session table
    // empty while every other table populated — a failure no row count on
    // `turn`/`act` would ever reveal.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var wire = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer wire.deinit();
    var sink = mini.metrics_mod.sink.Sink{ .writer = &wire, .alloc = alloc };
    // deinit frees the captured session uid; without it the `dupe` the sink
    // takes for `closed_ms` shows up as a leak under the testing allocator.
    defer sink.deinit();

    var j = try journal_mod.ActJournal.init(alloc, io, "/tmp/mini_metrics_shadow_journal.jsonl");
    defer j.deinit();
    defer std.Io.Dir.deleteFileAbsolute(io, "/tmp/mini_metrics_shadow_journal.jsonl") catch {};

    j.setMirror(sink.handle());
    j.recordSessionStarted(io, .{
        .cwd = "/home/x/project",
        .backend = "adaptive",
        .model = "deepseek-v4.1-flash",
        .protocol = "responses",
        .mode = "single_shot",
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM session;"));
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "responses",
        try db.queryText(alloc, "SELECT protocol FROM session;", &out),
    );
    try std.testing.expectEqualStrings(
        "single_shot",
        try db.queryText(alloc, "SELECT mode FROM session;", &out),
    );
    // project_hash must match the journal's own hash so `session` joins to the
    // per-project stores (~/.mini/tasks/<project_hash>).
    try std.testing.expectEqual(
        @as(i64, @bitCast(j.project_hash)),
        try db.queryInt(alloc, "SELECT project_hash FROM session;"),
    );
}

// Regression: Sink.deinit must detach the mirror and free the Writer.
//
// The bug this guards against shipped once: AgentLoop.deinit never called
// Sink.deinit, so the Writer and its sqlite3 handle leaked on every exit while
// the journal kept a callback pointing into the freed AgentLoop. The suite did
// not catch it — only a real run with DebugAllocator did. This test asserts the
// two observable consequences directly.
test "Sink.deinit detaches the mirror and frees an owned Writer" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    const journal_path = "/tmp/mini_metrics_shadow_deinit_journal.jsonl";
    var j = try journal_mod.ActJournal.init(alloc, io, journal_path);
    defer j.deinit();
    defer std.Io.Dir.deleteFileAbsolute(io, journal_path) catch {};

    // An owned sink, exactly as AgentLoop builds it. `Sink.init` resolves the
    // real `~/.mini/metrics.db`, so the test must redirect MINI_HOME: opening
    // the developer's actual database makes the result depend on its schema
    // version, and a v3 file fails a v2-mode build with SchemaTooNew.
    var home_buf: [128]u8 = undefined;
    const home = try std.fmt.bufPrintZ(&home_buf, "/tmp/mini_metrics_home_{d}", .{std.c.getpid()});
    // sqlite3_open_v2 will not create missing directories, so the home must
    // exist before the sink opens `<home>/metrics.db` under it.
    std.Io.Dir.cwd().createDirPath(io, home) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, home) catch {};
    _ = setenv("MINI_HOME", home.ptr, 1);
    defer _ = unsetenv("MINI_HOME");

    var sink = mini.metrics_mod.sink.Sink.init(alloc, io) orelse return error.SinkInitFailed;
    sink.journal = &j;
    j.setMirror(sink.handle());

    // Detaching is what makes teardown safe: events appended afterwards must
    // not reach a freed context.
    sink.deinit();
    try std.testing.expect(!j.hasMirror());

    // The Writer was allocated by init, so this call is where it gets freed.
    // testing.allocator reports the leak at the end of the test if it is not.
    j.recordSessionStarted(io, .{
        .cwd = "/home/x/project",
        .backend = "adaptive",
        .model = "m",
        .protocol = "responses",
        .mode = "single_shot",
    });
}


// Phase 2.0: a database created by Phase 1 must gain `file_snapshot` in place.
//
// This is the migration path every existing user takes: their db already says
// user_version = 1 and contains real rows. Folding the table into ddl_v1 would
// have skipped them permanently, so v2 is a separate, additive step.
test "a Phase 1 database migrates to v2 and gains file_snapshot" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    // Simulate a Phase 1 file: v1 schema, one real row, no v2 table.
    {
        var db = try db_mod.Db.open(path, alloc);
        defer db.close();
        try db.exec(schema_mod.ddl_v1_test);
        try db.exec("PRAGMA user_version = 1;");
        try db.exec("INSERT INTO session (session_uid, pid, started_ms) VALUES ('1@2', 1, 2);");
    }

    // Opening it must migrate rather than refuse.
    var db = try schema_mod.openAndMigrate(path, alloc);
    defer db.close();
    try std.testing.expectEqual(schema_mod.current_version, try db.userVersion());
    // The v1 row survived...
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM session;"));
    // ...and the new table exists.
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc, "SELECT count(*) FROM file_snapshot;"));
}

// ---------------------------------------------------------------------------
// Phase 2.A — write-path defects measured before the read path was ported.
// ---------------------------------------------------------------------------

// D1: `act_failed` / `act_cancelled` arrive through `recordError`, which emits
// no StateDelta. The old sink opened the act arm with `event.delta orelse
// return`, so every failed act vanished from both `act` and `err` and an
// error-rate query read 0 % over real failures.
test "D1: an act_failed without a delta still lands in act and err" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var pbuf: [256]u8 = undefined;
    const path = try tmpDbPath(&pbuf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    var jbuf: [256]u8 = undefined;
    const jpath = try std.fmt.bufPrint(&jbuf, "/tmp/mini_metrics_d1_{d}.jsonl", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, jpath) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    var sink = mini.metrics_mod.sink.Sink{ .writer = &w, .alloc = alloc };
    var j = try journal_mod.ActJournal.init(alloc, io, jpath);
    defer j.deinit();
    sink.journal = &j;
    j.setMirror(sink.handle());
    defer sink.deinit();

    j.recordSessionStarted(io, .{ .cwd = "/tmp", .backend = "b", .model = "m", .protocol = "p", .mode = "single_shot" });
    j.recordTurnStarted(io, 0, "prompt");
    // The real production path for a failed act: no delta, error detail only.
    try j.recordError(io, 1, .act_failed, "Backend auth error", .{
        .backend = "openai-compat",
        .model = "m",
        .error_name = "LLMAuthenticationError",
        .http_code = 403,
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM act;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM act WHERE is_error = 1;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM err;"));
    try std.testing.expectEqual(@as(i64, 403), try db.queryInt(alloc, "SELECT http_code FROM err;"));
    // The sparse row must not invent timing data it cannot know.
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc, "SELECT count(*) FROM act WHERE gen_ms IS NOT NULL;"));
}

// D2: `last_act_exec_ms` was reset per turn, so a tool-less act inherited the
// previous act's tool duration. The writer already maps 0 -> NULL, so the fix
// is at the source; this asserts the contract the writer depends on.
test "D2: exec_ms of 0 is stored as NULL, not as a stale duration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .exec_ms = 22 },
    });
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 2,
        .ts_ms = 2000,
        .delta = .{ .act_id = 2, .file_snapshots = &.{}, .exec_ms = 0 },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 22), try db.queryInt(alloc, "SELECT exec_ms FROM act WHERE act_id = 1;"));
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc, "SELECT count(*) FROM act WHERE act_id = 2 AND exec_ms IS NOT NULL;"));
}

// D3: decision 9 says the wire total is stored verbatim. The writer used to
// recompute `in + out` unconditionally, erasing provider divergence.
test "D3: a wire total that differs from in+out is preserved verbatim" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        // in+out = 12, but the wire says 99 (reasoning/cache accounting).
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .usage = .{
            .input_tokens = 10,
            .output_tokens = 2,
            .total_tokens = 99,
        } },
    });
    // No wire total: synthesise in + out rather than storing 0.
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 2,
        .ts_ms = 2000,
        .delta = .{ .act_id = 2, .file_snapshots = &.{}, .usage = .{
            .input_tokens = 7,
            .output_tokens = 5,
        } },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 99), try db.queryInt(alloc, "SELECT total_tokens FROM usage WHERE act_id = 1;"));
    try std.testing.expectEqual(@as(i64, 12), try db.queryInt(alloc, "SELECT total_tokens FROM usage WHERE act_id = 2;"));
}

// 2.A.4: `act.started_ms` gives the read path a real per-act start, which is
// what the thinking profile needs (it was computed from journal timestamps).
test "started_ms is stored and survives the v2 -> v3 migration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        .delta = .{ .act_id = 1, .file_snapshots = &.{}, .started_ms = 750 },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 750), try db.queryInt(alloc, "SELECT started_ms FROM act WHERE act_id = 1;"));
}

// A v2 database (Phase 2.0) must be upgraded in place: it already has
// file_snapshot and real rows, so the v3 ALTERs must not lose them.
test "a v2 database migrates to v3 keeping its rows" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    {
        var db = try db_mod.Db.open(path, alloc);
        defer db.close();
        try db.exec(schema_mod.ddl_v1_test);
        try db.exec("PRAGMA user_version = 1;");
        // Apply v2 by hand: a Phase 2.0 file.
        try db.exec(
            \\CREATE TABLE IF NOT EXISTS file_snapshot (
            \\  session_uid TEXT NOT NULL, turn_index INTEGER NOT NULL,
            \\  act_id INTEGER NOT NULL, attempt INTEGER NOT NULL,
            \\  path TEXT NOT NULL, previous_hash TEXT,
            \\  seq INTEGER NOT NULL DEFAULT 0, ts_ms INTEGER NOT NULL,
            \\  PRIMARY KEY (session_uid, turn_index, act_id, attempt, path)
            \\);
        );
        try db.exec("PRAGMA user_version = 2;");
        try db.exec("INSERT INTO session (session_uid, pid, started_ms) VALUES ('9@9', 9, 9);");
    }

    var db = try schema_mod.openAndMigrate(path, alloc);
    defer db.close();
    try std.testing.expectEqual(schema_mod.current_version, try db.userVersion());
    // v1 row survived, and both v3 columns exist.
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM session;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM pragma_table_info('act') WHERE name = 'started_ms';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM pragma_table_info('plan_event') WHERE name = 'event_type';"));
}

// 2.A.6: the three plan event types share one table, so the discriminator has
// to keep them countable separately — `session_diagnostics` reports each.
test "plan events are stored with a distinguishing event_type" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [256]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    var jbuf: [256]u8 = undefined;
    const jpath = try std.fmt.bufPrint(&jbuf, "/tmp/mini_metrics_plan_{d}.jsonl", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, jpath) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    var sink = mini.metrics_mod.sink.Sink{ .writer = &w, .alloc = alloc };
    var j = try journal_mod.ActJournal.init(alloc, io, jpath);
    defer j.deinit();
    sink.journal = &j;
    j.setMirror(sink.handle());
    defer sink.deinit();

    j.recordSessionStarted(io, .{ .cwd = "/tmp", .backend = "b", .model = "m", .protocol = "p", .mode = "repl" });
    try j.recordEvent(io, 0, .plan_phase_changed, "approved -> executing");
    try j.recordEvent(io, 1, .plan_step_verified, "step \"add test\" -> passed");
    try j.recordEvent(io, 1, .plan_review_outcome, "verdict: Critical");

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 3), try db.queryInt(alloc, "SELECT count(*) FROM plan_event;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM plan_event WHERE event_type = 'plan_phase_changed';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM plan_event WHERE event_type = 'plan_step_verified';"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM plan_event WHERE event_type = 'plan_review_outcome';"));
}

// 2.A.5: `closed_ms` had no writer, so every session looked permanently open.
//
// The first implementation of this called `journal.session_uid`, which is a
// use-after-free: `AgentLoop.deinit` frees the journal before the sink, so the
// UPDATE matched zero rows and the column stayed NULL — invisible to a test
// that only closed the sink while the journal was still alive. This drives the
// real teardown order (sink destroyed *after* its journal) so the lifetime bug
// cannot come back silently.
test "closing the sink after the journal still writes closed_ms" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var pbuf: [256]u8 = undefined;
    const path = try tmpDbPath(&pbuf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    var jbuf: [256]u8 = undefined;
    const jpath = try std.fmt.bufPrint(&jbuf, "/tmp/mini_metrics_close_{d}.jsonl", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, jpath) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    var sink = mini.metrics_mod.sink.Sink{ .writer = &w, .alloc = alloc };

    {
        var j = try journal_mod.ActJournal.init(alloc, io, jpath);
        defer j.deinit();
        sink.journal = &j;
        j.setMirror(sink.handle());
        j.recordSessionStarted(io, .{ .cwd = "/tmp", .backend = "b", .model = "m", .protocol = "p", .mode = "repl" });
    }
    // Journal is now freed; the sink must still close the row it captured.
    sink.deinit();

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM session;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, "SELECT count(*) FROM session WHERE closed_ms IS NOT NULL;"));
}

// Phase 2.0 also supplies the row source, not just the table: a delta carrying
// file snapshots must write them inside the act's transaction (decision 16).
test "file snapshots in a delta become rows bound to their act" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var buf: [128]u8 = undefined;
    const path = try tmpDbPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    const snaps = [_]journal_mod.FileSnapshot{
        .{ .path = "/tmp/a.zig", .previous_content_hash = "deadbeef" },
        // Null hash = file did not exist before (newly created), which is why
        // the column is nullable rather than defaulted to "".
        .{ .path = "/tmp/b.zig", .previous_content_hash = null },
    };
    w.actCompleted(.{
        .session_uid = uid,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1000,
        .delta = .{ .act_id = 1, .file_snapshots = &snaps },
    });

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 2), try db.queryInt(alloc, "SELECT count(*) FROM file_snapshot;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM file_snapshot WHERE path = '/tmp/a.zig' AND previous_hash IS NOT NULL;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM file_snapshot WHERE path = '/tmp/b.zig' AND previous_hash IS NULL;"));
    // Every snapshot belongs to the act that produced it.
    try std.testing.expectEqual(@as(i64, 2), try db.queryInt(alloc,
        "SELECT count(*) FROM file_snapshot WHERE act_id = 1 AND turn_index = 0;"));
}
