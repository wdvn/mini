//! testcases/test_metrics_cutover.zig — Phase 3.1 cutover tests.
//!
//! 3.1 flips which store answers. The RFC's acceptance is "the agent runs with
//! the flag both ways, no behavioural diff in the transcript" — but a transcript
//! diff cannot express what actually broke, so each test here pins one concrete
//! consequence of the flip instead.
//!
//! The load-bearing case is **a session whose journal is gone**. That is not a
//! Phase 3.1 hypothetical: 3.2 deletes journals after 14 days, and the old
//! `list` used the journal *directory* as its index. A store-only session is the
//! cheapest possible stand-in for "the journal has been vacuumed", and it is the
//! state the store must serve unaided once the flip is real.
//!
//! Hermetic by construction: `MINI_HOME` is redirected to a fresh `/tmp`
//! directory before anything opens a database or a journal (Phase 2 handoff,
//! trap 3), and `MINI_LEDGER_BACKEND` is always restored afterwards, including on
//! failure — a leaked `jsonl` would silently un-flip every later test.

const std = @import("std");
const mini = @import("mini");
const sessions_mod = mini.metrics_mod.sessions;
const writer_mod = mini.metrics_mod.writer;
const backend_mod = mini.metrics_mod.backend;
const session_diag = mini.session_diagnostics;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

/// A `MINI_HOME` under `/tmp`, created before use and removed afterwards.
///
/// Holds both halves a cutover test needs: `<home>/sessions` for the journal
/// side and `<home>/metrics.db` for the store side. `init` takes a pointer
/// because returning the struct by value would leave `dir` pointing into the
/// caller's copy of `buf` — a `BadPathName` several tests later, not a compile
/// error (Phase 2.2 trap).
const TempHome = struct {
    io: std.Io = undefined,
    buf: [256]u8 = undefined,
    dir: []const u8 = "",
    /// True when this instance must restore the backend env var on the way out.
    backend_set: bool = false,

    fn init(self: *TempHome, io: std.Io) !void {
        self.io = io;
        self.dir = try std.fmt.bufPrint(&self.buf, "/tmp/mini_cutover_test_{d}_{d}", .{
            std.c.getpid(),
            mini.utils.milliTimestamp(),
        });
        std.Io.Dir.cwd().createDirPath(io, self.dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        self.buf[self.dir.len] = 0;
        _ = setenv("MINI_HOME", @ptrCast(self.buf[0..self.dir.len :0].ptr), 1);
    }

    fn sessionsDir(self: *TempHome, buf: []u8) ![]const u8 {
        const p = try std.fmt.bufPrint(buf, "{s}/sessions", .{self.dir});
        std.Io.Dir.cwd().createDirPath(self.io, p) catch {};
        return p;
    }

    fn setBackend(self: *TempHome, value: []const u8) void {
        var z: [32]u8 = undefined;
        @memcpy(z[0..value.len], value);
        z[value.len] = 0;
        _ = setenv("MINI_LEDGER_BACKEND", @ptrCast(z[0..value.len :0].ptr), 1);
        self.backend_set = true;
    }

    fn deinit(self: *TempHome) void {
        _ = unsetenv("MINI_HOME");
        if (self.backend_set) _ = unsetenv("MINI_LEDGER_BACKEND");
        std.Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
    }
};

/// Seeds the store with a session that has **no journal file** — the vacuumed
/// state 3.2 leaves behind. Written through the real writer so the rows are the
/// ones production writes.
fn seedStoreOnly(alloc: std.mem.Allocator, home: *TempHome, pid: u32, uid: []const u8) !void {
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/metrics.db", .{home.dir});

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    w.sessionStarted(.{
        .session_uid = uid,
        .pid = pid,
        .project_hash = 0x1234,
        .cwd = "/tmp/proj",
        .backend = "openai-compat",
        .model = "gpt-5",
        .protocol = "responses",
        .mode = "single_shot",
        .started_ms = 1_700_000_000_000,
    });
    w.eventLogged(.{
        .session_uid = uid,
        .ts_ms = 1_700_000_000_100,
        .act_id = 1,
        .event_type = "act_started",
        .description = "Act started",
    });
    w.eventLogged(.{
        .session_uid = uid,
        .ts_ms = 1_700_000_000_200,
        .act_id = null,
        .event_type = "task_completed",
        .description = "done",
    });
}

/// Seeds one journal file and nothing else — the pre-cutover session that the
/// store has never seen (no backfill, decision 11).
fn seedJournalOnly(home: *TempHome, pid: i32) !void {
    var sdir_buf: [300]u8 = undefined;
    const sdir = try home.sessionsDir(&sdir_buf);
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/journal_{d}.jsonl", .{ sdir, pid });
    const file = try std.Io.Dir.cwd().createFile(home.io, path, .{});
    defer file.close(home.io);
    const line =
        \\{"act_id":7,"event_type":"act_started","timestamp":1700000000000,"description":"Act started","delta":null,"error_detail":null}
        \\
    ;
    try file.writeStreamingAll(home.io, line);
}

/// A PID that cannot belong to this process, so `is_alive` is deterministic.
fn deadPid() i32 {
    return 4194303;
}

test "cutover: list names a store-only session when its journal is gone" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();
    home.setBackend("sqlite");

    const pid = deadPid();
    try seedStoreOnly(alloc, &home, @intCast(pid), "4194303@1700000000000");

    const out = try session_diag.listSessions(alloc, std.testing.io);
    defer alloc.free(out);

    // The directory has no journal for this PID; only the store knows it. Before
    // the flip this listing was empty, which is exactly what 3.2 would have made
    // permanent.
    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    try std.testing.expect(std.mem.indexOf(u8, out, pid_str) != null);
}

test "cutover: list still shows a journal-only session the store never saw" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();
    home.setBackend("sqlite");

    const pid = deadPid() - 1;
    try seedJournalOnly(&home, pid);

    const out = try session_diag.listSessions(alloc, std.testing.io);
    defer alloc.free(out);

    // No backfill (decision 11): the store is empty, so the directory listing is
    // the only thing that can name this session, and it must keep doing so.
    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    try std.testing.expect(std.mem.indexOf(u8, out, pid_str) != null);
}

test "cutover: a PID present in both stores is listed once, not twice" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();
    home.setBackend("sqlite");

    const pid = deadPid() - 2;
    try seedStoreOnly(alloc, &home, @intCast(pid), "4194301@1700000000000");
    try seedJournalOnly(&home, pid);

    const out = try session_diag.listSessions(alloc, std.testing.io);
    defer alloc.free(out);

    // Merging the two indexes must not duplicate the row: the store names the
    // PID and the directory scan has to skip a PID already listed.
    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    var seen: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, out, idx, pid_str)) |at| : (idx = at + pid_str.len) seen += 1;
    try std.testing.expectEqual(@as(usize, 1), seen);
}

test "cutover: detail serves a store-only session without a journal file" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();
    home.setBackend("sqlite");

    const pid = deadPid() - 3;
    try seedStoreOnly(alloc, &home, @intCast(pid), "4194300@1700000000000");

    const out = try session_diag.detailSession(alloc, std.testing.io, pid);
    defer alloc.free(out);

    // Before the flip this was "Session not found ... (error: FileNotFound)",
    // because `analyzeJournal` was the only source and the file was gone.
    try std.testing.expect(std.mem.indexOf(u8, out, "Session not found") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Act started") != null);
}

test "cutover: the jsonl backend does not read the store" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();
    home.setBackend("jsonl");

    const pid = deadPid() - 4;
    // A store-only session is invisible to the old path *by design*: the flag
    // must reproduce the pre-Phase-3 behaviour exactly, not a merged best-of.
    try seedStoreOnly(alloc, &home, @intCast(pid), "4194299@1700000000000");

    const out = try session_diag.listSessions(alloc, std.testing.io);
    defer alloc.free(out);

    var pid_buf: [16]u8 = undefined;
    const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}", .{pid});
    try std.testing.expect(std.mem.indexOf(u8, out, pid_str) == null);
}

test "cutover: backend flag resolves sqlite by default and jsonl when asked" {
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    _ = unsetenv("MINI_LEDGER_BACKEND");
    try std.testing.expectEqual(backend_mod.Backend.sqlite, backend_mod.active());

    home.setBackend("jsonl");
    try std.testing.expectEqual(backend_mod.Backend.jsonl, backend_mod.active());
}
