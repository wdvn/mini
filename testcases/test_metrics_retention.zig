//! testcases/test_metrics_retention.zig — `event_log` retention semantics
//! (RFC 002 Phase 3, decision 21).
//!
//! `event_log` is the only table whose row count scales with acts x ~4, so it is
//! the only one that needs a cap. Phase 2.2 capped it by global `rowid`, which is
//! wrong in a way that only shows up once the cap is actually reached: a trim can
//! cut *through* a session, leaving `detail` with a plausible-looking but
//! incomplete history and no way to tell.
//!
//! Decision 22 fixed the *unit* as well as the granularity. The cap counts
//! **sessions** (`schema.event_log_retention_sessions`, default 100), not rows and
//! not days: rows is proportional to event verbosity, so one chatty session could
//! evict a dozen quiet ones, and a day cutoff cannot be reconciled with the
//! journal's own retention without both rules deleting overlapping history twice
//! over. Sessions is the one unit the journal — one `journal_<pid>.jsonl` file per
//! session, `journal.default_max_journal_sessions` = 100 — can share.
//!
//! That mattered less while JSONL was authoritative; under decision 21 (SQLite is
//! the source of truth, the journal is retained for humans) a silently partial
//! read is the worst possible outcome, because nothing else is left to contradict
//! it. These tests pin the two properties that make the failure detectable:
//!
//!   1. the trim is whole-session, so a session is either fully present or fully
//!      absent — never sliced;
//!   2. absence is *reported as absence* (`loadSession` returns null), which is
//!      what makes the caller fall back to the journal instead of rendering a
//!      zeroed report.
//!
//! Hermetic: `MINI_HOME` is redirected to a fresh `/tmp` directory (Phase 2
//! handoff, trap 3).

const std = @import("std");
const mini = @import("mini");
const writer_mod = mini.metrics_mod.writer;
const sessions_mod = mini.metrics_mod.sessions;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

const TempHome = struct {
    io: std.Io = undefined,
    buf: [256]u8 = undefined,
    dir: []const u8 = "",

    fn init(self: *TempHome, io: std.Io) !void {
        self.io = io;
        // `pid` alone is not unique enough: two tests in the same process can
        // run back to back within one millisecond under the cached test runner.
        self.dir = try std.fmt.bufPrint(&self.buf, "/tmp/mini_retention_test_{d}_{d}", .{
            std.c.getpid(),
            mini.utils.milliTimestamp(),
        });
        std.Io.Dir.cwd().createDirPath(io, self.dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        // `bufPrint` leaves no sentinel; `setenv` needs one.
        self.buf[self.dir.len] = 0;
        _ = setenv("MINI_HOME", @ptrCast(self.buf[0..self.dir.len :0].ptr), 1);
    }

    fn deinit(self: *TempHome) void {
        _ = unsetenv("MINI_HOME");
        std.Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
    }
};

/// `<home>/metrics.db`, as a slice of exactly the written length.
///
/// Returns a slice rather than leaving the caller with the backing array: `&buf`
/// coerces to a `[400]u8`, so passing it directly hands SQLite a path followed by
/// 380 bytes of undefined memory — which fails as an opaque `Error.OpenFailed`.
fn dbPath(home: *TempHome, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/metrics.db", .{home.dir});
}

/// Opens a writer over a fresh `<home>/metrics.db`.
fn openWriter(alloc: std.mem.Allocator, home: *TempHome, db_buf: []u8) !writer_mod.Writer {
    const db_path = try dbPath(home, db_buf);
    return writer_mod.Writer.init(alloc, db_path) orelse error.WriterInitFailed;
}

/// Writes `n` events for `uid`, all of one type. Returns nothing: the only thing
/// these tests assert about is the row bookkeeping, not the payload.
fn seedEvents(w: *writer_mod.Writer, uid: []const u8, n: usize) void {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        w.eventLogged(.{
            .session_uid = uid,
            .ts_ms = @intCast(i),
            .act_id = @intCast(i),
            .event_type = "act_started",
            .description = "Act started",
        });
    }
}

test "retention trims whole sessions, never slicing one" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    var w = try openWriter(alloc, &home, &db_buf);
    defer w.deinit();

    // Three sessions of 100 events each. A two-session window has to drop the
    // oldest *whole* session and keep the other two intact; the event counts do
    // not enter into it, because the cap counts sessions.
    seedEvents(&w, "old@1", 100);
    seedEvents(&w, "mid@2", 100);
    seedEvents(&w, "new@3", 100);

    w.pruneEventLog(2);

    var db = try mini.metrics_mod.db.Db.open(try dbPath(&home, &db_buf), alloc);
    defer db.close();

    // The newest session survives in full: a cap that would delete the report a
    // caller is about to render is worse than one that overshoots its target.
    try std.testing.expectEqual(@as(i64, 100), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'new@3';"));
    // And it was not partly eaten on the way: 100 written, 100 present.
    try std.testing.expectEqual(@as(i64, 100), try db.queryInt(alloc,
        "SELECT count(DISTINCT act_id) FROM event_log WHERE session_uid = 'new@3';"));

    // The older session is gone entirely — absent, not truncated.
    try std.testing.expectEqual(@as(i64, 100), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'mid@2';"));
    for ([_][]const u8{"old@1"}) |uid| {
        var q: [128]u8 = undefined;
        const sql = try std.fmt.bufPrint(&q, "SELECT count(*) FROM event_log WHERE session_uid = '{s}';", .{uid});
        try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc, sql));
    }
}

test "a session larger than the cap is kept intact rather than corrupted" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    var w = try openWriter(alloc, &home, &db_buf);
    defer w.deinit();

    // A 300-event session outside a one-session window. It cannot be made to
    // "fit" — eviction is whole-session — so it is dropped entirely rather than
    // handed to `detail` minus its first 200 events.
    seedEvents(&w, "giant@1", 300);
    seedEvents(&w, "newer@2", 50);

    w.pruneEventLog(1);

    var db = try mini.metrics_mod.db.Db.open(try dbPath(&home, &db_buf), alloc);
    defer db.close();

    // Gone entirely, never truncated to a plausible-looking 100.
    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'giant@1';"));
    try std.testing.expectEqual(@as(i64, 50), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'newer@2';"));
}

test "the newest session survives even when it alone exceeds the cap" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    var w = try openWriter(alloc, &home, &db_buf);
    defer w.deinit();

    // The newest session is what a `detail` call actually targets, so it is not
    // eligible for eviction — not even against a window of zero. Staying over-cap
    // costs disk; dropping or slicing it costs the answer the caller asked for.
    seedEvents(&w, "old@1", 50);
    seedEvents(&w, "current@2", 300);

    w.pruneEventLog(0);

    var db = try mini.metrics_mod.db.Db.open(try dbPath(&home, &db_buf), alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 0), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'old@1';"));
    try std.testing.expectEqual(@as(i64, 300), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE session_uid = 'current@2';"));
}

test "loadSession reports a pruned stream as absent so callers fall back" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    var w = try openWriter(alloc, &home, &db_buf);
    const pid: i32 = @intCast(std.c.getpid());

    // A real session row plus a real event stream, so the store *does* know this
    // PID — the distinction that matters here is "knows the session" versus
    // "can still render it".
    const uid_buf = try std.fmt.allocPrint(alloc, "{d}@1", .{std.c.getpid()});
    defer alloc.free(uid_buf);
    w.sessionStarted(.{
        .session_uid = uid_buf,
        .pid = @intCast(pid),
        .project_hash = 1,
        .cwd = "/tmp/proj",
        .backend = "openai-compat",
        .model = "gpt-5",
        .protocol = "responses",
        .mode = "single_shot",
        .started_ms = 1,
    });
    seedEvents(&w, uid_buf, 10);
    w.deinit();

    {
        var store = sessions_mod.openStore(alloc, std.testing.io) orelse return error.StoreMissing;
        defer store.close();
        var stored = (try sessions_mod.loadSession(&store, alloc, pid)) orelse return error.SessionNotMirrored;
        defer stored.deinit();
        try std.testing.expectEqual(@as(i64, 10), stored.total_events);
    }

    // Now evict the stream while leaving the `session` row in place, which is
    // exactly the state a rowid trim used to create by accident.
    {
        var db = try mini.metrics_mod.db.Db.open(try dbPath(&home, &db_buf), alloc);
        defer db.close();
        try db.exec("DELETE FROM event_log;");
    }

    var store = sessions_mod.openStore(alloc, std.testing.io) orelse return error.StoreMissing;
    defer store.close();
    // Null, not a zeroed summary: `list`/`detail` read null as "use the journal".
    // Returning a struct here would render "0 events, no last event" for a
    // session that has 10 events on disk — a wrong answer that looks like a fact.
    try std.testing.expectEqual(@as(?sessions_mod.StoreSession, null),
        try sessions_mod.loadSession(&store, alloc, pid));
}
