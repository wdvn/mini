//! testcases/test_metrics_stats.zig — Phase 2.1 read-path tests.
//!
//! `stats.collectSql` resolves its database through `MINI_HOME`, exactly like
//! the writer does. That is the only way to test the *real* entry point rather
//! than a hand-built connection, and it is also the trap the Phase 2 handoff
//! records: a test that reads `~/.mini/metrics.db` is not hermetic, because the
//! result would depend on the developer's schema version. Every test here
//! therefore redirects `MINI_HOME` to a fresh `/tmp` directory.
//!
//! The tests are keyed on `session_uid`, never on JSONL line counts (RFC 002
//! Phase 2.1 acceptance note): a subagent's events appear once in its own
//! journal and again in the parent, so a line-count comparison double-counts
//! while `session_uid` keys do not.

const std = @import("std");
const mini = @import("mini");
const stats_mod = mini.metrics_mod.stats;
const writer_mod = mini.metrics_mod.writer;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

const uid_a = "100@1700000000000";
const uid_b = "200@1700000001000";
const project_hash: u64 = 0xfeed_face_dead_beef;

/// Creates `/tmp/mini_stats_<pid>_<ms>/` and points `MINI_HOME` at it.
/// Returns the directory path (caller-owned) so the test can delete it.
fn useTempMiniHome(io: std.Io, buf: []u8) ![]const u8 {
    const dir = try std.fmt.bufPrint(buf, "/tmp/mini_stats_{d}_{d}", .{
        std.c.getpid(),
        mini.utils.milliTimestamp(),
    });
    std.Io.Dir.cwd().createDirPath(io, dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    // setenv needs a NUL-terminated value, and `dir` borrows a caller buffer
    // that is not NUL-terminated, so a short stack copy is used here.
    var z: [256]u8 = undefined;
    @memcpy(z[0..dir.len], dir);
    z[dir.len] = 0;
    _ = setenv("MINI_HOME", @ptrCast(z[0..dir.len :0].ptr), 1);
    return dir;
}

fn removeTempMiniHome(io: std.Io, dir: []const u8) void {
    _ = unsetenv("MINI_HOME");
    // metrics.db plus its WAL side files; a directory delete is not recursive
    // in std, so each entry is removed explicitly.
    const suffixes = [_][]const u8{ "/metrics.db", "/metrics.db-wal", "/metrics.db-shm" };
    for (suffixes) |suffix| {
        var buf: [512]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}{s}", .{ dir, suffix }) catch continue;
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    }
    std.Io.Dir.cwd().deleteDir(io, dir) catch {};
}

/// Seeds a store through the real writer, so the read path is verified against
/// the same rows production writes rather than against hand-rolled INSERTs.
fn seed(alloc: std.mem.Allocator, dir: []const u8) !void {
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/metrics.db", .{dir});

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    w.sessionStarted(.{
        .session_uid = uid_a,
        .pid = 100,
        .project_hash = project_hash,
        .cwd = "/tmp/proj",
        .backend = "openai-compat",
        .model = "gpt-5",
        .protocol = "responses",
        .mode = "single_shot",
        .started_ms = 1_700_000_000_000,
    });
    w.sessionStarted(.{
        .session_uid = uid_b,
        .pid = 200,
        .project_hash = 7,
        .cwd = "/tmp/other",
        .backend = "claude",
        .model = "claude-x",
        .protocol = "messages",
        .mode = "repl",
        .started_ms = 1_700_000_001_000,
    });

    w.turnStarted(.{
        .session_uid = uid_a,
        .turn_index = 0,
        .user_prompt = "hello",
        .prompt_bytes = 5,
        .started_ms = 1_700_000_000_100,
    });
    w.turnEnded(uid_a, 0, 1_700_000_000_900, 2);

    // Two acts, one failing; only the first carries usage, so act 2 must not
    // inherit its predecessor's tokens (RFC 002 D2 in spirit).
    w.actCompleted(.{
        .session_uid = uid_a,
        .turn_index = 0,
        .act_id = 1,
        .ts_ms = 1_700_000_000_500,
        .delta = .{
            .act_id = 1,
            .file_snapshots = &.{},
            .attempt = 1,
            .gen_ms = 800,
            .exec_ms = 40,
            .started_ms = 1_700_000_000_200,
            .usage = .{
                .input_tokens = 1000,
                .output_tokens = 100,
                .cached_tokens = 800,
                .reasoning_tokens = 20,
                .total_tokens = 1100,
            },
        },
    });
    w.actEndedWithoutDelta(.{
        .session_uid = uid_a,
        .turn_index = 0,
        .act_id = 2,
        .ts_ms = 1_700_000_000_800,
        .is_error = true,
        .started_ms = 1_700_000_000_700,
    });
}

test "totals are keyed on session_uid and empty is not zero" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    // Before any row exists the database has to be *absent*, not empty: a
    // deleted store is the documented JSONL fallback, not a 0-row report.
    try std.testing.expect(!stats_mod.storeExists(alloc, io));
    try std.testing.expectError(stats_mod.Error.NoStore, stats_mod.collectSql(alloc, io, .{}));

    try seed(alloc, dir);
    try std.testing.expect(stats_mod.storeExists(alloc, io));

    var report = try stats_mod.collectSql(alloc, io, .{});
    defer report.deinit();

    try std.testing.expectEqual(stats_mod.Source.sqlite, report.source);
    try std.testing.expectEqual(@as(i64, 2), report.totals.sessions);
    try std.testing.expectEqual(@as(i64, 1), report.totals.turns);
    try std.testing.expectEqual(@as(i64, 2), report.totals.acts);
    try std.testing.expectEqual(@as(i64, 1), report.totals.errors);
    try std.testing.expectEqual(@as(?i64, 1000), report.totals.in_tokens);
    try std.testing.expectEqual(@as(?i64, 100), report.totals.out_tokens);
    try std.testing.expectEqual(@as(?i64, 800), report.totals.cached_tokens);
    try std.testing.expectEqual(@as(?i64, 20), report.totals.reasoning_tokens);
    // Decision 9: the wire total is stored verbatim, not re-derived as 1100.
    try std.testing.expectEqual(@as(?i64, 1100), report.totals.total_tokens);

    // 800 / 1000 — cache hits are a ratio over input, not over total.
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), report.totals.cacheHitRatio().?, 1e-9);
    // 1 of 2 acts failed. This is the figure D1 would have reported as 0 %.
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), report.totals.errorRate().?, 1e-9);
}

test "filters constrain every figure through the same session join" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    try seed(alloc, dir);

    // Project filter: only session A carries this hash.
    {
        var report = try stats_mod.collectSql(alloc, io, .{ .project_hash = project_hash });
        defer report.deinit();
        try std.testing.expectEqual(@as(i64, 1), report.totals.sessions);
        try std.testing.expectEqual(@as(i64, 2), report.totals.acts);
    }

    // Model filter: session B exists but owns no acts, so acts must read 0 and
    // the token sums must read NULL — a filter that "works" on `session` but
    // leaks rows from the unfiltered join would report A's tokens here.
    {
        var report = try stats_mod.collectSql(alloc, io, .{ .model = "claude-x" });
        defer report.deinit();
        try std.testing.expectEqual(@as(i64, 1), report.totals.sessions);
        try std.testing.expectEqual(@as(i64, 0), report.totals.acts);
        try std.testing.expectEqual(@as(?i64, null), report.totals.in_tokens);
        // No acts means no error rate at all, not a flawless 0 %.
        try std.testing.expectEqual(@as(?f64, null), report.totals.errorRate());
    }

    // `--since` past every session excludes all four figures.
    {
        var report = try stats_mod.collectSql(alloc, io, .{ .since_ms = 1_800_000_000_000 });
        defer report.deinit();
        try std.testing.expectEqual(@as(i64, 0), report.totals.sessions);
        try std.testing.expectEqual(@as(i64, 0), report.totals.acts);
        try std.testing.expectEqual(@as(?i64, null), report.totals.total_tokens);
    }
}
