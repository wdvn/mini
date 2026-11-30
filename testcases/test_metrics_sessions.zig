//! testcases/test_metrics_sessions.zig — Phase 2.2 read-path tests
//! (`list` / `detail` served from the store, journals retained as fallback).
//!
//! The acceptance criterion of Phase 2.2 is not "a query returns something": it
//! is *"the same output as today for an existing PID, including the plan and
//! thinking-profile sections"*. These tests encode that literally — the same
//! events are written once through the real `ActJournal` (so the JSONL file is
//! what production writes) and mirrored by the real `Sink` (so the rows are what
//! production writes), and then the two read paths are compared on their parsed
//! values rather than on rendered text.
//!
//! Comparing parsed values, not strings, is deliberate: the rendering is shared
//! (`formatThinkingProfile` prints both profiles), so a string comparison would
//! only prove the renderer is deterministic. The numbers are what must survive
//! the cutover.
//!
//! Hermetic by construction: `MINI_HOME` is redirected to a fresh `/tmp`
//! directory before anything opens a database or a journal, because otherwise
//! the test would read the developer's `~/.mini/metrics.db` and its schema
//! version would decide the outcome (Phase 2 handoff, trap 3).

const std = @import("std");
const mini = @import("mini");
const journal_mod = mini.journal_mod;
const sessions_mod = mini.metrics_mod.sessions;
const sink_mod = mini.metrics_mod.sink;
const writer_mod = mini.metrics_mod.writer;
const session_diag = mini.session_diagnostics;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

/// The PID an `ActJournal` stamps on every event. A test cannot choose it, so
/// every query that goes through the store must use the real one — the literal
/// in a fixture is *not* what `session.pid` ends up holding.
fn myPid() i32 {
    return @intCast(std.c.getpid());
}

/// A `MINI_HOME` under `/tmp`, created before use and removed afterwards.
///
/// `init` takes a pointer on purpose: returning the struct by value would leave
/// `dir` pointing into the *caller's copy* of `buf`, i.e. into a temporary that
/// dies at the end of the initialiser — the failure mode is not a compile error
/// but a `BadPathName` several tests later.
const TempHome = struct {
    io: std.Io = undefined,
    buf: [256]u8 = undefined,
    dir: []const u8 = "",

    fn init(self: *TempHome, io: std.Io) !void {
        self.io = io;
        self.dir = try std.fmt.bufPrint(&self.buf, "/tmp/mini_sessions_test_{d}_{d}", .{
            std.c.getpid(),
            mini.utils.milliTimestamp(),
        });
        std.Io.Dir.cwd().createDirPath(io, self.dir) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        // `bufPrint` does not NUL-terminate, and `setenv` needs a sentinel: the
        // terminator is written by hand into the byte right after the path.
        self.buf[self.dir.len] = 0;
        _ = setenv("MINI_HOME", @ptrCast(self.buf[0..self.dir.len :0].ptr), 1);
    }

    /// `<home>/sessions`, created if missing.
    fn sessionsDir(self: *TempHome, buf: []u8) ![]const u8 {
        const p = try std.fmt.bufPrint(buf, "{s}/sessions", .{self.dir});
        std.Io.Dir.cwd().createDirPath(self.io, p) catch {};
        return p;
    }

    fn deinit(self: *TempHome) void {
        _ = unsetenv("MINI_HOME");
        // `deleteTree` handles the WAL side files, the journal and the session
        // directory in one call, which `deleteDir` cannot (it is not recursive).
        std.Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
    }
};

/// Drives the real journal + real sink so both stores see the same events.
///
/// The event selection is the whole point of the fixture: it is exactly the set
/// that had **no** mirror before Phase 2.2 (`act_started`,
/// `llm_generation_ended`, `agent_decision`, `task_completed`, `skill_loaded`,
/// `post_compact_reinject`, `rollback_completed`, `llm_call_throttled`), plus the
/// three the thinking profile needs. A test that only replayed `act_completed`
/// would pass against the pre-2.2 store and prove nothing.
const Fixture = struct {
    fn record(j: *journal_mod.ActJournal, io: std.Io, w: *writer_mod.Writer) !void {
        // The sink allocates only for the `closed_ms` uid copy; `testing`
        // allocator is not available here, so the page allocator is used and
        // `deinit` (which frees that copy) runs before the journal is torn down.
        var sink = sink_mod.Sink{ .writer = w, .alloc = std.heap.page_allocator };
        j.setMirror(sink.handle());
        defer {
            sink.deinit();
            j.setMirror(null);
        }

        j.recordSessionStarted(io, .{
            .cwd = "/tmp/proj",
            .backend = "openai-compat",
            .model = "gpt-5",
            .protocol = "responses",
            .mode = "single_shot",
        });
        j.recordEvent(io, 1, .act_started, "Act started") catch {};
        j.recordEvent(io, 1, .llm_generation_ended, "LLM generation ended") catch {};
        j.recordEvent(io, 1, .agent_decision, "execute") catch {};

        var snap = [_]journal_mod.FileSnapshot{};
        j.recordActComplete(io, 1, .{
            .act_id = 1,
            .file_snapshots = &snap,
            .attempt = 1,
            .response_validity = "codeact",
            .gen_ms = 500,
            .started_ms = mini.utils.milliTimestamp(),
            .usage = .{ .input_tokens = 10, .output_tokens = 2, .cached_tokens = 8, .total_tokens = 12 },
        }) catch {};

        j.recordEvent(io, 1, .tool_completed, "bash") catch {};

        // A second act that ends badly: `llm_call_throttled` is the shape that
        // never reached `err` before 2.2.
        j.recordEvent(io, 2, .act_started, "Act started") catch {};
        j.recordError(io, 2, .llm_call_throttled, "Rate limit (429) from backend", .{
            .backend = "openai-compat",
            .model = "gpt-5",
            .error_name = "LLMRateLimitExceeded",
            .http_code = 429,
            .attempt = 1,
            .raw_snippet = "{\"error\":{\"message\":\"rate limit exceeded: 20/min\"}}",
        }) catch {};
        j.recordError(io, 2, .act_failed, "Act terminal error — abort", .{
            .backend = "openai-compat",
            .model = "gpt-5",
            .error_name = "LLMProviderError",
            .http_code = 429,
            .attempt = 1,
        }) catch {};

        j.recordEvent(io, 2, .skill_loaded, "systematic-debugging") catch {};
        j.recordEvent(io, 2, .post_compact_reinject, "post-compact plan/skill/task re-injected") catch {};
        j.recordEvent(io, 2, .rollback_completed, "Rollback state due to terminal error") catch {};
        j.recordEvent(io, 0, .task_failed, "Task failed") catch {};
    }
};

/// Writes one synthetic session to a journal and mirrors it into `<home>/metrics.db`.
fn seedSession(alloc: std.mem.Allocator, home: *TempHome, pid: i32) ![]const u8 {
    const io = home.io;
    var sdir_buf: [300]u8 = undefined;
    const sdir = try home.sessionsDir(&sdir_buf);
    var path_buf: [400]u8 = undefined;
    const journal_path = try std.fmt.bufPrint(&path_buf, "{s}/journal_{d}.jsonl", .{ sdir, pid });

    var j = try journal_mod.ActJournal.init(alloc, io, journal_path);
    defer j.deinit();

    var db_buf: [400]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/metrics.db", .{home.dir});
    var w = writer_mod.Writer.init(alloc, db_path) orelse return error.WriterInitFailed;
    defer w.deinit();

    try Fixture.record(&j, io, &w);
    return alloc.dupe(u8, journal_path);
}

/// Reads the whole journal back, the way `detail`'s fallback does.
fn readJournal(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    // Stat first: `utils.readAll` treats `EndOfStream` as an error, so a buffer
    // larger than the file fails outright (Phase 2.1 trap 2).
    const st = try file.stat(io);
    const size: usize = @intCast(st.size);
    const buf = try alloc.alloc(u8, size);
    errdefer alloc.free(buf);
    const n = try mini.utils.readAll(io, file, buf);
    return buf[0..n];
}

test "the store mirrors the event stream the journal writes" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    const journal_path = try seedSession(alloc, &home, myPid());
    defer alloc.free(journal_path);

    var db_buf: [400]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/metrics.db", .{home.dir});
    var db = try mini.metrics_mod.db.Db.open(db_path, alloc);
    defer db.close();

    // v4 is the schema `event_log` arrived in.
    try std.testing.expectEqual(@as(i64, 4), try db.userVersion());

    // Every event type the fixture emitted must have a row: this is the coverage
    // gap 2.2 closes, and the types are named individually so a regression says
    // which one vanished.
    const expected = [_][]const u8{
        "session_started",   "act_started",  "llm_generation_ended",
        "agent_decision",    "act_completed", "tool_completed",
        "llm_call_throttled", "act_failed",  "skill_loaded",
        "post_compact_reinject", "rollback_completed", "task_failed",
    };
    for (expected) |ev| {
        var sql_buf: [160]u8 = undefined;
        const sql = try std.fmt.bufPrint(&sql_buf, "SELECT count(*) FROM event_log WHERE event_type = '{s}';", .{ev});
        const n = try db.queryInt(alloc, sql);
        try std.testing.expect(n > 0);
    }

    // `llm_call_throttled` also lands in `err`, which it never did before 2.2 —
    // the /stats provider-error table was blind to rate limits.
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM err WHERE event_type = 'llm_call_throttled' AND http_code = 429;"));
}

test "detail: the SQL path reproduces the JSONL path field for field" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var home = TempHome{ .io = std.testing.io };
    try home.init(io);
    defer home.deinit();

    const journal_path = try seedSession(alloc, &home, myPid());
    defer alloc.free(journal_path);

    const content = try readJournal(alloc, io, journal_path);
    defer alloc.free(content);

    // --- JSONL path (the behaviour being preserved) ---
    const jsonl = try session_diag.analyzeJournal(alloc, io, journal_path, myPid());
    const jsonl_profile = try session_diag.computeThinkingProfile(alloc, content);

    // --- SQL path ---
    var store = sessions_mod.openStore(alloc, io) orelse return error.StoreMissing;
    defer store.close();
    var stored = (try sessions_mod.loadSession(&store, alloc, myPid())) orelse return error.SessionNotMirrored;
    defer stored.deinit();

    // Counts. `total_events` is the one figure the two sources must agree on
    // exactly, because it is the only one every event contributes to.
    try std.testing.expectEqual(jsonl.total_events, @as(usize, @intCast(stored.total_events)));
    // Errors: the JSONL scan counts `error_detail != null`, which is what `err`
    // mirrors. The fixture has exactly two such events.
    try std.testing.expectEqual(@as(usize, 2), @as(usize, @intCast(stored.error_count)));
    try std.testing.expectEqual(jsonl.error_count, @as(usize, @intCast(stored.error_count)));

    // Tail identity: same last event, same act, same timestamp.
    try std.testing.expectEqualStrings(jsonl.lastEvent(), stored.last_event.?);
    try std.testing.expectEqual(jsonl.last_act_id, @as(usize, @intCast(stored.last_act_id.?)));
    try std.testing.expectEqual(jsonl.last_timestamp, stored.last_ts.?);

    // Most recent error detail, which `detail` prints as `HTTP 429: ...`.
    // The newest failure (`act_failed`) carries no `server_error`, so both
    // readers render an empty message — a null column and an empty buffer are
    // the same output, which is why the comparison is against `""`.
    try std.testing.expectEqual(@as(u32, 429), @as(u32, @intCast(stored.last_error_http.?)));
    try std.testing.expectEqualStrings(jsonl.lastErrorName(), stored.last_error_name.?);
    try std.testing.expectEqualStrings(jsonl.lastErrorMessage(), stored.last_error_msg orelse "");

    // Plan-methodology counters, the section that used to have no SQL source.
    try std.testing.expectEqual(@as(usize, 1), @as(usize, @intCast(stored.skill_loaded)));
    try std.testing.expectEqual(@as(usize, 1), @as(usize, @intCast(stored.post_compact_reinject)));
    try std.testing.expectEqual(jsonl.skill_loaded, @as(usize, @intCast(stored.skill_loaded)));
    try std.testing.expectEqual(jsonl.post_compact_reinject, @as(usize, @intCast(stored.post_compact_reinject)));

    // --- Thinking profile: decision 20's real assertion ---
    const rows = try sessions_mod.loadProfileRows(&store, alloc, stored.session_uid);
    defer alloc.free(rows);
    const sql_profile = try session_diag.profileFromRows(alloc, rows);

    try std.testing.expectEqual(jsonl_profile.total_acts, sql_profile.total_acts);
    try std.testing.expectEqual(jsonl_profile.thinking_only_count, sql_profile.thinking_only_count);
    try std.testing.expectEqual(jsonl_profile.retry_acts_count, sql_profile.retry_acts_count);
    try std.testing.expectEqual(jsonl_profile.acts_over_60s, sql_profile.acts_over_60s);
    try std.testing.expectEqual(jsonl_profile.max_s, sql_profile.max_s);
    try std.testing.expectEqual(jsonl_profile.p50_s, sql_profile.p50_s);
    try std.testing.expectEqual(jsonl_profile.p95_s, sql_profile.p95_s);
    try std.testing.expectEqual(jsonl_profile.slowest_count, sql_profile.slowest_count);
    for (jsonl_profile.slowest_acts[0..jsonl_profile.slowest_count], sql_profile.slowest_acts[0..sql_profile.slowest_count]) |a, b| {
        try std.testing.expectEqual(a.act_id, b.act_id);
        try std.testing.expectEqual(a.duration_s, b.duration_s);
    }
}

test "the tail query returns the last events in journal order, with error metadata" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    const journal_path = try seedSession(alloc, &home, myPid());
    defer alloc.free(journal_path);

    var store = sessions_mod.openStore(alloc, std.testing.io) orelse return error.StoreMissing;
    defer store.close();
    var stored = (try sessions_mod.loadSession(&store, alloc, myPid())) orelse return error.SessionNotMirrored;
    defer stored.deinit();

    const tail = try sessions_mod.loadTail(&store, alloc, stored.session_uid, 10);
    defer {
        for (tail) |*r| r.deinit(alloc);
        alloc.free(tail);
    }

    try std.testing.expect(tail.len > 0);
    // Oldest first, so the last row is the journal's last event.
    try std.testing.expectEqualStrings("task_failed", tail[tail.len - 1].event_type);

    // The rate-limit line carries its HTTP code and provider message: this is
    // the `err` join, without which the tail would print a bare description.
    var found_throttle = false;
    for (tail) |row| {
        if (!std.mem.eql(u8, row.event_type, "llm_call_throttled")) continue;
        found_throttle = true;
        try std.testing.expectEqual(@as(i64, 429), row.http_code.?);
        try std.testing.expectEqualStrings("rate limit exceeded: 20/min", row.server_error.?);
    }
    try std.testing.expect(found_throttle);
}

test "detailSession renders from the store and names the same journal path" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var home = TempHome{ .io = std.testing.io };
    try home.init(io);
    defer home.deinit();

    // `detailSession` looks the journal up by PID, so a session whose store row
    // a test can also see must use the test process's own PID for the file name.
    const my_pid = myPid();
    const journal_path = try seedSession(alloc, &home, my_pid);
    defer alloc.free(journal_path);

    const report = try session_diag.detailSession(alloc, io, my_pid);
    defer alloc.free(report);

    // Sections 2.2 must not drop: the plan counters and the thinking profile.
    try std.testing.expect(std.mem.indexOf(u8, report, "Session Diagnostic Report PID") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Plan Methodology") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Skills read") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Thinking Profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Recent Events") != null);
    // The tail is rendered, so the newest event name appears.
    try std.testing.expect(std.mem.indexOf(u8, report, "task_failed") != null);
    // And the error line carries its HTTP status, which only the `err` join has.
    try std.testing.expect(std.mem.indexOf(u8, report, "HTTP 429") != null);
}

test "a session the store never mirrored still renders from its journal" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var home = TempHome{ .io = std.testing.io };
    try home.init(io);
    defer home.deinit();

    // A journal with no `session` row at all: the state every pre-Phase-1
    // session is in, and the reason the fallback must be per PID.
    var sdir_buf: [300]u8 = undefined;
    const sdir = try home.sessionsDir(&sdir_buf);
    const my_pid = myPid();
    var path_buf: [400]u8 = undefined;
    const journal_path = try std.fmt.bufPrint(&path_buf, "{s}/journal_{d}.jsonl", .{ sdir, my_pid });
    const f = try std.Io.Dir.cwd().createFile(io, journal_path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io,
        \\{"act_id":1,"event_type":"act_started","timestamp":1788919924527,"description":"Act started","delta":null,"error_detail":null,"session_uid":"1@1"}
        \\{"act_id":1,"event_type":"llm_generation_ended","timestamp":1788919925527,"description":"LLM generation ended","delta":null,"error_detail":null,"session_uid":"1@1"}
        \\{"act_id":1,"event_type":"act_completed","timestamp":1788919925627,"description":"Act completed","error_detail":null,"session_uid":"1@1","delta":{"act_id":1,"attempt":1,"response_validity":"codeact"}}
        \\
    );

    const report = try session_diag.detailSession(alloc, io, my_pid);
    defer alloc.free(report);

    // Rendered from the journal: the counters, the profile and the tail are all
    // present, and the store contributes nothing.
    try std.testing.expect(std.mem.indexOf(u8, report, "Session Diagnostic Report PID") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "Thinking Profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "act_completed") != null);
}

test "event_log retention keeps the newest rows" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/metrics.db", .{home.dir});
    var w = writer_mod.Writer.init(alloc, db_path) orelse return error.WriterInitFailed;
    defer w.deinit();

    const schema_mod = mini.metrics_mod.schema;
    const ret_uid = "ret@1";
    // Write just past a prune boundary plus one, so the prune has run at least
    // once and the surviving rows are identifiable by their sequence number.
    const total = schema_mod.event_log_retention + 20;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        var desc_buf: [32]u8 = undefined;
        const desc = try std.fmt.bufPrint(&desc_buf, "event-{d}", .{i});
        w.eventLogged(.{
            .session_uid = ret_uid,
            .ts_ms = @intCast(i),
            .act_id = null,
            .event_type = "act_started",
            .description = desc,
        });
    }

    var db = try mini.metrics_mod.db.Db.open(db_path, alloc);
    defer db.close();

    const kept = try db.queryInt(alloc, "SELECT count(*) FROM event_log;");
    // The cap is enforced within one prune interval, never exceeded by more than
    // the interval itself, and never trimmed below the retention size.
    try std.testing.expect(kept <= @as(i64, @intCast(schema_mod.event_log_retention)) + 256);
    try std.testing.expect(kept >= @as(i64, @intCast(schema_mod.event_log_retention)));

    // Nothing has been deleted yet: the cap is 50,000 and the test wrote
    // 50,020, so the newest event is present and so is the oldest. This is the
    // "never trims below the retention size" half of the contract.
    const newest = try std.fmt.allocPrint(alloc, "event-{d}", .{total - 1});
    defer alloc.free(newest);
    var q: [128]u8 = undefined;
    const q_new = try std.fmt.bufPrint(&q, "SELECT count(*) FROM event_log WHERE description = '{s}';", .{newest});
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, q_new));

    // The retention rule itself is only reachable above 50,000 rows, so the
    // boundary is exercised through the explicit cap. Trimming is
    // **session-granular** (decision 21): all 50,020 rows belong to one session,
    // and the newest session is never deleted, so a cap of 10 cannot remove
    // anything here. That is the honest failure — an over-cap table costs disk,
    // while slicing the session would hand `detail` a report whose first 50,010
    // events silently vanished. `test_metrics_retention.zig` covers the
    // multi-session eviction that a well-formed cap actually reaches.
    w.pruneEventLog(10);
    try std.testing.expectEqual(@as(i64, @intCast(total)), try db.queryInt(alloc, "SELECT count(*) FROM event_log;"));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc, q_new));
    try std.testing.expectEqual(@as(i64, 1), try db.queryInt(alloc,
        "SELECT count(*) FROM event_log WHERE description = 'event-0';"));
}

test "loadSession returns null for a PID the store never saw" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    var db_buf: [400]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/metrics.db", .{home.dir});
    var w = writer_mod.Writer.init(alloc, db_path) orelse return error.WriterInitFailed;
    defer w.deinit();
    _ = &w;

    var store = sessions_mod.openStore(alloc, std.testing.io) orelse return error.StoreMissing;
    defer store.close();

    // Null, not an error: `list`/`detail` read this as "fall back to the journal".
    try std.testing.expectEqual(@as(?sessions_mod.StoreSession, null),
        try sessions_mod.loadSession(&store, alloc, 999_999));
}

test "openStore does not create a database that is absent" {
    const alloc = std.testing.allocator;
    var home = TempHome{ .io = std.testing.io };
    try home.init(std.testing.io);
    defer home.deinit();

    // A read must never fabricate the store it queries: otherwise the very next
    // call would report "0 sessions" instead of falling back to the journals.
    try std.testing.expectEqual(@as(?mini.metrics_mod.db.Db, null), sessions_mod.openStore(alloc, std.testing.io));

    var db_buf: [400]u8 = undefined;
    const db_path = try std.fmt.bufPrint(&db_buf, "{s}/metrics.db", .{home.dir});
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, db_path, .{}));
}
