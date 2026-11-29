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
