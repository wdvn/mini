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

/// Adds `n` acts to session A with the given `gen_ms` / `exec_ms`, so the
/// percentile queries have a group large enough for p50/p95 to differ.
fn seedLatency(alloc: std.mem.Allocator, dir: []const u8, uid: []const u8, first_act: usize, gen: []const u32, exec_ms: []const u32) !void {
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/metrics.db", .{dir});

    var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
    defer w.deinit();

    try std.testing.expectEqual(gen.len, exec_ms.len);
    for (gen, exec_ms, 0..) |g, e, i| {
        w.actCompleted(.{
            .session_uid = uid,
            .turn_index = 0,
            .act_id = first_act + i,
            .ts_ms = 1_700_000_000_000 + @as(i64, @intCast(i)),
            .delta = .{
                .act_id = first_act + i,
                .file_snapshots = &.{},
                .attempt = 1,
                .gen_ms = g,
                .exec_ms = e,
                .started_ms = 1_700_000_000_000,
            },
        });
    }
}

test "percentiles are computed over the group, not over the table" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    try seed(alloc, dir);

    // Ten acts with known, strictly increasing durations. `seed` already wrote
    // acts 1 and 2 for session A with gen 800 / NULL and exec 40 / NULL, so the
    // nine below start at act 10 to keep the arithmetic readable.
    const gen = [_]u32{ 10, 20, 30, 40, 50, 60, 70, 80, 90 };
    const exe = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    try seedLatency(alloc, dir, uid_a, 10, &gen, &exe);

    var report = try stats_mod.collectSql(alloc, io, .{ .project_hash = project_hash });
    defer report.deinit();

    // One (model, backend) pair: session A is gpt-5 / openai-compat, and
    // session B (claude-x) owns no acts, so it must not appear at all.
    try std.testing.expectEqual(@as(usize, 1), report.latency.items.len);
    const l = report.latency.items[0];
    try std.testing.expectEqualStrings("gpt-5", l.model.?);
    try std.testing.expectEqualStrings("openai-compat", l.backend.?);
    // 10 participating rows: the nine seeded above plus act 1 (gen_ms = 800).
    try std.testing.expectEqual(@as(i64, 10), l.n);
    // Ordered 10..90,800 → p50 is the 5th (rn = (10+1)/2 = 5) = 50,
    // p95 is rn = (10*95+99)/100 = 10 → 800, max is 800. A p95 that picked the
    // 9th row (90) instead would mean the ceil arithmetic was wrong.
    try std.testing.expectEqual(@as(?i64, 50), l.p50_ms);
    try std.testing.expectEqual(@as(?i64, 800), l.p95_ms);
    try std.testing.expectEqual(@as(?i64, 800), l.max_ms);

    // Execution latency is keyed on the backend alone, so the same 10 rows
    // collapse into one backend group.
    try std.testing.expectEqual(@as(usize, 1), report.latency_exec.items.len);
    const e = report.latency_exec.items[0];
    try std.testing.expectEqualStrings("openai-compat", e.backend.?);
    try std.testing.expect(e.model == null);
    try std.testing.expectEqual(@as(i64, 10), e.n);
    try std.testing.expectEqual(@as(?i64, 5), e.p50_ms);
    try std.testing.expectEqual(@as(?i64, 40), e.max_ms);
}

test "tools table is top-N by calls and counts failures separately" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    try seed(alloc, dir);

    {
        var buf: [512]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/metrics.db", .{dir});
        var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
        defer w.deinit();

        // Three calls to `bash`, one of which failed, plus a single `read`.
        const bash = [_]struct { seq: usize, ok: bool, dur: u64 }{
            .{ .seq = 1, .ok = true, .dur = 100 },
            .{ .seq = 2, .ok = true, .dur = 300 },
            .{ .seq = 3, .ok = false, .dur = 200 },
        };
        for (bash) |b| {
            w.toolCompleted(.{
                .session_uid = uid_a,
                .turn_index = 0,
                .act_id = 1,
                .attempt = 1,
                .seq = b.seq,
                .tool_name = "bash",
                .ok = b.ok,
                .dur_ms = b.dur,
                .ts_ms = 1_700_000_000_000,
            });
        }
        w.toolCompleted(.{
            .session_uid = uid_a,
            .turn_index = 0,
            .act_id = 2,
            .attempt = 1,
            .seq = 1,
            .tool_name = "read",
            .ok = true,
            .dur_ms = 5,
            .ts_ms = 1_700_000_000_000,
        });
    }

    var report = try stats_mod.collectSql(alloc, io, .{});
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 2), report.tools.items.len);
    // Ordered by call count: bash (3) before read (1).
    const bash_stat = report.tools.items[0];
    try std.testing.expectEqualStrings("bash", bash_stat.tool_name);
    try std.testing.expectEqual(@as(i64, 3), bash_stat.calls);
    try std.testing.expectEqual(@as(i64, 1), bash_stat.failures);
    // Ordered 100,200,300 → p50 = 200 (rn = 2), max = 300.
    try std.testing.expectEqual(@as(?i64, 200), bash_stat.p50_ms);
    try std.testing.expectEqual(@as(?i64, 300), bash_stat.max_ms);
    try std.testing.expectEqualStrings("read", report.tools.items[1].tool_name);

    // The `--tool` filter narrows the table without changing its shape.
    {
        var filtered = try stats_mod.collectSql(alloc, io, .{ .tool = "read" });
        defer filtered.deinit();
        try std.testing.expectEqual(@as(usize, 1), filtered.tools.items.len);
        try std.testing.expectEqualStrings("read", filtered.tools.items[0].tool_name);
    }
}

test "provider errors are grouped by type and code" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    try seed(alloc, dir);

    {
        var buf: [512]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/metrics.db", .{dir});
        var w = writer_mod.Writer.init(alloc, path) orelse return error.WriterInitFailed;
        defer w.deinit();

        var i: usize = 0;
        while (i < 3) : (i += 1) {
            w.errRecorded(.{
                .session_uid = uid_a,
                .turn_index = 0,
                .act_id = 1,
                .attempt = 1,
                .ts_ms = 1_700_000_000_000,
                .event_type = "llm_provider_error",
                .error_name = "rate_limit_exceeded",
                .http_code = 429,
                .server_error = null,
            });
        }
        w.errRecorded(.{
            .session_uid = uid_a,
            .turn_index = 0,
            .act_id = 2,
            .attempt = 1,
            .ts_ms = 1_700_000_000_000,
            .event_type = "llm_response_invalid",
            .error_name = null,
            .http_code = null,
            .server_error = null,
        });
    }

    var report = try stats_mod.collectSql(alloc, io, .{});
    defer report.deinit();

    try std.testing.expectEqual(@as(usize, 2), report.errors.items.len);
    const top = report.errors.items[0];
    try std.testing.expectEqualStrings("llm_provider_error", top.event_type);
    try std.testing.expectEqual(@as(i64, 3), top.count);
    try std.testing.expectEqual(@as(?i64, 429), top.http_code);
    try std.testing.expectEqualStrings("rate_limit_exceeded", top.error_name.?);
}

test "an empty store renders no percentiles rather than zeros" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    // Only a session row: no acts, no tools, no errors. Every aggregate list
    // must be empty and no figure may read as a healthy 0 ms.
    {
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
    }

    var report = try stats_mod.collectSql(alloc, io, .{});
    defer report.deinit();

    try std.testing.expectEqual(@as(i64, 1), report.totals.sessions);
    try std.testing.expectEqual(@as(i64, 0), report.totals.acts);
    try std.testing.expectEqual(@as(?f64, null), report.totals.errorRate());
    try std.testing.expectEqual(@as(usize, 0), report.latency.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.latency_exec.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.tools.items.len);
    try std.testing.expectEqual(@as(usize, 0), report.errors.items.len);
}

test "format renders dashes where the store has no data" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    try seed(alloc, dir);

    var report = try stats_mod.collectSql(alloc, io, .{});
    defer report.deinit();

    const text = try stats_mod.format(alloc, &report);
    defer alloc.free(text);

    // The header names the source and the path before any figure, so a stale
    // database is visible even when every number below it is plausible.
    try std.testing.expect(std.mem.indexOf(u8, text, "SQLite") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "metrics.db") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Totals") != null);

    // Cache hit is 800/1000 over the seeded usage row, rendered as a percentage.
    try std.testing.expect(std.mem.indexOf(u8, text, "80.0 %") != null);
    // 1 of 2 acts failed.
    try std.testing.expect(std.mem.indexOf(u8, text, "50.0 %") != null);
    // No tool rows were seeded, so the section must read as missing, not as a
    // zero-latency table.
    try std.testing.expect(std.mem.indexOf(u8, text, "Top tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "| 0 ms") == null);
}

test "format says a fresh store is empty instead of printing zeros" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    {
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
    }
    // Zero sessions is the interesting case, so point the filter at a project
    // hash nothing owns: the report then has sessions == 0.
    var report = try stats_mod.collectSql(alloc, io, .{ .project_hash = 99 });
    defer report.deinit();
    try std.testing.expectEqual(@as(i64, 0), report.totals.sessions);

    const text = try stats_mod.format(alloc, &report);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "No sessions recorded yet") != null);
    // No table at all: an empty store must not render a row of zeros.
    try std.testing.expect(std.mem.indexOf(u8, text, "| 0 |") == null);
}

test "since shorthand parses to a cutoff, and a bad spec drops the filter" {
    // Every unit is accepted, and the value lands in the past.
    const now = mini.utils.milliTimestamp();
    for ([_][]const u8{ "30s", "90m", "24h", "7d", "2w" }) |spec| {
        const cutoff = stats_mod.parseSince(spec);
        try std.testing.expect(cutoff != null);
        try std.testing.expect(cutoff.? < now);
    }
    try std.testing.expectApproxEqAbs(
        @as(f64, @floatFromInt(now - 7 * 24 * 60 * 60 * 1000)),
        @as(f64, @floatFromInt(stats_mod.parseSince("7d").?)),
        2000,
    );

    // A unitless or reversed spec is rejected, not silently widened to "all
    // history": `since = 0` is this module's encoding for "no constraint".
    for ([_][]const u8{ "", "7", "d", "-7d", "0d", "7x", "d7" }) |spec| {
        try std.testing.expect(stats_mod.parseSince(spec) == null);
    }
}

test "session_diagnostics stats operation degrades without a store" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    // No database at all: the tool must fall back to the journals, say which
    // source it used, and must not create the file it failed to find.
    const out = try mini.session_diagnostics.executeTool(alloc, io,
        "{\"operation\":\"stats\"}");
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "JSONL journal fallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "No sessions recorded yet") != null);
    try std.testing.expect(!stats_mod.storeExists(alloc, io));

    try seed(alloc, dir);

    // Seeded sessions start in 2023, so a `since 7d` bound must exclude them:
    // that is the filter actually binding, and it lands on the empty state
    // rather than on a zeroed table.
    const recent_only = try mini.session_diagnostics.executeTool(alloc, io,
        "{\"operation\":\"stats\",\"since\":\"7d\"}");
    defer alloc.free(recent_only);
    try std.testing.expect(std.mem.indexOf(u8, recent_only, "No sessions recorded yet") != null);

    // Without the bound the same store reports totals, and the model filter is
    // echoed so a narrowed report cannot read as a global one.
    const with_rows = try mini.session_diagnostics.executeTool(alloc, io,
        "{\"operation\":\"stats\",\"model\":\"gpt-5\"}");
    defer alloc.free(with_rows);
    try std.testing.expect(std.mem.indexOf(u8, with_rows, "Totals") != null);
    try std.testing.expect(std.mem.indexOf(u8, with_rows, "model=gpt-5") != null);
}

/// Writes one journal file under `<dir>/sessions/`, creating the directory.
/// The lines mirror the real event shape (`Phase 0` fields included), because
/// the fallback parser reads `delta` / `tool` / `session_info` sub-objects.
fn writeJournal(io: std.Io, dir: []const u8, name: []const u8, lines: []const []const u8) !void {
    const alloc = std.testing.allocator;
    const sessions = try std.fmt.allocPrint(alloc, "{s}/sessions", .{dir});
    defer alloc.free(sessions);
    std.Io.Dir.cwd().createDirPath(io, sessions) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };

    var out = std.ArrayList(u8).empty;
    defer out.deinit(alloc);
    for (lines) |l| {
        try out.appendSlice(alloc, l);
        try out.append(alloc, '\n');
    }

    const path = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ sessions, name });
    defer alloc.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items });
}

test "journal fallback aggregates by session_uid, not by line count" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    // The same act appears in the child's own journal and in the parent's copy
    // (`MINI_PARENT_JOURNAL`). Counting lines would report 2 acts; keying on
    // `(session_uid, turn, act, attempt)` must report 1 — this is the RFC 002
    // Phase 2.1 acceptance condition.
    const child = [_][]const u8{
        \\{"event_type":"session_started","session_uid":"100@1700000000000","pid":100,"project_hash":-1,"timestamp":1700000000000,"session_info":{"cwd":"/tmp/p","backend":"adaptive","model":"gpt-5","protocol":"responses","mode":"single_shot"}}
        ,
        \\{"event_type":"turn_started","session_uid":"100@1700000000000","pid":100,"timestamp":1700000000100,"turn_index":0,"prompt_bytes":2}
        ,
        \\{"event_type":"act_completed","session_uid":"100@1700000000000","pid":100,"timestamp":1700000000500,"turn_index":0,"act_id":1,"delta":{"act_id":1,"attempt":1,"gen_ms":100,"exec_ms":10,"usage":{"input_tokens":50,"output_tokens":5,"cached_tokens":40,"reasoning_tokens":0,"total_tokens":55}}}
        ,
        \\{"event_type":"tool_completed","session_uid":"100@1700000000000","pid":100,"timestamp":1700000000400,"turn_index":0,"act_id":1,"tool":{"seq":0,"name":"bash","ok":true,"dur_ms":7}}
    };
    try writeJournal(io, dir, "journal_100.jsonl", &child);

    // Parent's file: a different session, plus the copied child act.
    const parent = [_][]const u8{
        \\{"event_type":"session_started","session_uid":"200@1700000000000","pid":200,"project_hash":-1,"timestamp":1700000000000,"session_info":{"cwd":"/tmp/p","backend":"adaptive","model":"gpt-5","protocol":"responses","mode":"repl"}}
        ,
        \\{"event_type":"turn_started","session_uid":"200@1700000000000","pid":200,"timestamp":1700000000100,"turn_index":0,"prompt_bytes":2}
        ,
        \\{"event_type":"act_completed","session_uid":"100@1700000000000","pid":100,"timestamp":1700000000500,"turn_index":0,"act_id":1,"delta":{"act_id":1,"attempt":1,"gen_ms":100,"exec_ms":10,"usage":{"input_tokens":50,"output_tokens":5,"cached_tokens":40,"reasoning_tokens":0,"total_tokens":55}}}
        ,
        \\{"event_type":"act_failed","session_uid":"200@1700000000000","pid":200,"timestamp":1700000000600,"turn_index":0,"act_id":2,"delta":null}
    };
    try writeJournal(io, dir, "journal_200.jsonl", &parent);

    // No store: the fallback is the only source.
    try std.testing.expect(!stats_mod.storeExists(alloc, io));
    var report = try stats_mod.collectJsonl(alloc, io, .{});
    defer report.deinit();

    try std.testing.expectEqual(stats_mod.Source.jsonl, report.source);
    try std.testing.expectEqual(@as(i64, 2), report.totals.sessions);
    try std.testing.expectEqual(@as(i64, 2), report.totals.turns);
    // Child act 1 counted once (not twice), parent act 2 once: 2 acts, 1 error.
    try std.testing.expectEqual(@as(i64, 2), report.totals.acts);
    try std.testing.expectEqual(@as(i64, 1), report.totals.errors);
    // The duplicated usage row must also be counted once.
    try std.testing.expectEqual(@as(?i64, 50), report.totals.in_tokens);
    try std.testing.expectEqual(@as(?i64, 55), report.totals.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), report.totals.cacheHitRatio().?, 1e-9);

    // One tool row, deduplicated across the two files.
    try std.testing.expectEqual(@as(usize, 1), report.tools.items.len);
    try std.testing.expectEqual(@as(i64, 1), report.tools.items[0].calls);
    try std.testing.expectEqual(@as(?i64, 7), report.tools.items[0].p50_ms);

    // Generation latency grouped by model, not by session.
    try std.testing.expectEqual(@as(usize, 1), report.latency.items.len);
    try std.testing.expectEqualStrings("gpt-5", report.latency.items[0].model.?);
    try std.testing.expectEqual(@as(i64, 1), report.latency.items[0].n);
    try std.testing.expectEqual(@as(?i64, 100), report.latency.items[0].p50_ms);
}

test "journal fallback honours the same filters as the store" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var dir_buf: [256]u8 = undefined;
    const dir = try useTempMiniHome(io, &dir_buf);
    defer removeTempMiniHome(io, dir);

    const lines = [_][]const u8{
        \\{"event_type":"session_started","session_uid":"100@1700000000000","pid":100,"project_hash":-1,"timestamp":1700000000000,"session_info":{"cwd":"/p","backend":"adaptive","model":"gpt-5","protocol":"responses","mode":"repl"}}
        ,
        \\{"event_type":"act_completed","session_uid":"100@1700000000000","pid":100,"timestamp":1700000000500,"turn_index":0,"act_id":1,"delta":{"act_id":1,"attempt":1,"gen_ms":100,"exec_ms":10}}
    };
    try writeJournal(io, dir, "journal_100.jsonl", &lines);

    // A model that never ran keeps every figure empty rather than borrowing the
    // rows of the model that did.
    var wrong = try stats_mod.collectJsonl(alloc, io, .{ .model = "claude-x" });
    defer wrong.deinit();
    try std.testing.expectEqual(@as(i64, 0), wrong.totals.sessions);
    try std.testing.expectEqual(@as(i64, 0), wrong.totals.acts);
    try std.testing.expectEqual(@as(?i64, null), wrong.totals.in_tokens);
    try std.testing.expectEqual(@as(usize, 0), wrong.latency.items.len);

    var right = try stats_mod.collectJsonl(alloc, io, .{ .model = "gpt-5" });
    defer right.deinit();
    try std.testing.expectEqual(@as(i64, 1), right.totals.sessions);
    try std.testing.expectEqual(@as(i64, 1), right.totals.acts);

    // `since` excludes the 2023 rows.
    var recent = try stats_mod.collectJsonl(alloc, io, .{ .since_ms = mini.utils.milliTimestamp() - 86_400_000 });
    defer recent.deinit();
    try std.testing.expectEqual(@as(i64, 0), recent.totals.sessions);
}
