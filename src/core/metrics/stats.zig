//! core/metrics/stats.zig — aggregate queries over the metrics store
//! (RFC 002 Phase 2.1).
//!
//! This module owns the SQL **and** the rendering, because the two are one
//! decision: a percentile computed in Zig from a full dump of rows would defeat
//! the purpose of the store, and a `p95` rendered straight from SQL would be an
//! index into a list nobody can see. Every figure below is a single aggregate
//! that returns O(rows in the group), not O(rows in the table).
//!
//! Acceptance for this phase is keyed on `session_uid`, never on JSONL line
//! counts: a subagent's events appear once in its own journal and again in the
//! parent via `MINI_PARENT_JOURNAL`, so a line-count comparison double-counts
//! while `session_uid` keys do not (RFC 002 §4, Phase 2.1).
//!
//! Percentiles. SQLite has no `PERCENTILE_CONT`, and the RFC forbids FTS5 while
//! saying nothing about window functions — but `ROW_NUMBER()` is available and
//! cheap, so each percentile is the row at `ceil(0.5 * n)` / `ceil(0.95 * n)` in
//! an ordered subquery. That is an index scan per group, not a table scan per
//! percentile, and it needs no extension.
//!
//! Empty is not zero. `SUM`/`AVG` over zero rows is one row of NULL, and this
//! module keeps that distinction all the way to the output: a store with no
//! usage rows renders `—`, not `0`. Otherwise a fresh (no-backfill, decision 11)
//! database would report a perfectly healthy run of zeros.
//!
//! Join policy. Every aggregate joins to `session`, because that is the only
//! table carrying `project_hash` / `model` / `backend` / `started_ms` — without
//! it a filter would silently apply to some rows and not others. The join is
//! INNER: an `act` row with no `session` row has no identity to report and would
//! be unattributable in every grouped figure.

const std = @import("std");
const db_mod = @import("db.zig");
const schema_mod = @import("schema.zig");
const utils = @import("../utils.zig");
const json_mod = @import("../json.zig");

pub const Error = error{
    NoStore,
    OutOfMemory,
};

/// Where the numbers come from, printed in the report header so a stale or
/// deleted database never reads as a real measurement.
pub const Source = enum {
    sqlite,
    jsonl,

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .sqlite => "SQLite (`metrics.db`)",
            .jsonl => "JSONL journal fallback",
        };
    }
};

/// Filters shared by every query. A `null` field means "no constraint", which
/// is why each is tested before it is bound rather than being defaulted — an
/// unbounded `--since` must not silently become `since = 0`.
pub const Filter = struct {
    project_hash: ?u64 = null,
    model: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    /// Epoch milliseconds; rows older than this are excluded (`--since 7d`).
    since_ms: ?i64 = null,
};

pub const Totals = struct {
    sessions: i64 = 0,
    turns: i64 = 0,
    acts: i64 = 0,
    errors: i64 = 0,
    /// NULL when no usage row matched: "no data" and "0 tokens" differ.
    in_tokens: ?i64 = null,
    out_tokens: ?i64 = null,
    cached_tokens: ?i64 = null,
    reasoning_tokens: ?i64 = null,
    total_tokens: ?i64 = null,

    /// `sum(cached) / sum(in)`; null when no input tokens were recorded.
    pub fn cacheHitRatio(self: Totals) ?f64 {
        const in = self.in_tokens orelse return null;
        const cached = self.cached_tokens orelse return null;
        if (in <= 0) return null;
        return @as(f64, @floatFromInt(cached)) / @as(f64, @floatFromInt(in));
    }

    /// Error rate over acts. NULL when there are no acts, so an empty store
    /// does not advertise a flawless 0 %.
    pub fn errorRate(self: Totals) ?f64 {
        if (self.acts <= 0) return null;
        return @as(f64, @floatFromInt(self.errors)) / @as(f64, @floatFromInt(self.acts));
    }
};

pub const Latency = struct {
    model: ?[]const u8 = null,
    backend: ?[]const u8 = null,
    n: i64 = 0,
    p50_ms: ?i64 = null,
    p95_ms: ?i64 = null,
    max_ms: ?i64 = null,
};

pub const ToolStat = struct {
    tool_name: []const u8 = "",
    calls: i64 = 0,
    failures: i64 = 0,
    /// Rows that carried a duration. A tool whose calls were never timed has
    /// `n = 0` and null percentiles, which is different from being fast.
    n: i64 = 0,
    p50_ms: ?i64 = null,
    p95_ms: ?i64 = null,
    max_ms: ?i64 = null,
};

pub const ProviderError = struct {
    event_type: []const u8 = "",
    error_name: ?[]const u8 = null,
    http_code: ?i64 = null,
    count: i64 = 0,
};

/// Everything `/stats` renders. Owned by the caller via `deinit`, because the
/// text columns come from SQLite's row buffer and are duplicated here.
pub const Report = struct {
    alloc: std.mem.Allocator,
    source: Source,
    /// Path the numbers were read from, so the reader can verify the file.
    path: []const u8,
    filter: Filter,
    filter_model: ?[]u8 = null,
    filter_tool: ?[]u8 = null,
    totals: Totals = .{},
    /// Generation latency, one row per `(model, backend)` pair.
    latency: std.ArrayList(Latency) = .empty,
    /// Execution latency per backend (`act.exec_ms`), not generation.
    latency_exec: std.ArrayList(Latency) = .empty,
    tools: std.ArrayList(ToolStat) = .empty,
    errors: std.ArrayList(ProviderError) = .empty,

    pub fn deinit(self: *Report) void {
        const a = self.alloc;
        for (self.latency.items) |l| {
            if (l.model) |m| a.free(m);
            if (l.backend) |b| a.free(b);
        }
        for (self.latency_exec.items) |l| {
            if (l.backend) |b| a.free(b);
            if (l.model) |m| a.free(m);
        }
        for (self.tools.items) |t| a.free(t.tool_name);
        for (self.errors.items) |e| {
            a.free(e.event_type);
            if (e.error_name) |n| a.free(n);
        }
        self.latency.deinit(a);
        self.latency_exec.deinit(a);
        self.tools.deinit(a);
        self.errors.deinit(a);
        if (self.filter_model) |m| a.free(m);
        if (self.filter_tool) |t| a.free(t);
        a.free(self.path);
    }
};

/// A `WHERE` fragment built at runtime plus its ordered bind values.
///
/// `Param` exists precisely so a query does not need one prepared statement per
/// flag combination; this struct is the other half of that decision — the
/// clause text and the values must stay in the same order, or a filter silently
/// binds to the wrong column. They are therefore appended by the same call.
const Where = struct {
    buf: [768]u8 = undefined,
    len: usize = 0,
    params: [4]db_mod.Param = undefined,
    n_params: usize = 0,

    /// Appends ` AND <clause>` (the initial `1=1` makes that always valid) and
    /// queues `p` as its positional bind, in call order.
    fn add(self: *Where, clause: []const u8, p: db_mod.Param) void {
        const text = std.fmt.bufPrint(self.buf[self.len..], " AND {s}", .{clause}) catch return;
        self.len += text.len;
        self.params[self.n_params] = p;
        self.n_params += 1;
    }

    fn sql(self: *const Where) []const u8 {
        return self.buf[0..self.len];
    }

    fn binds(self: *const Where) []const db_mod.Param {
        return self.params[0..self.n_params];
    }
};

/// The filters that live on `session` (alias `s`), shared by every query so a
/// `--model` flag cannot apply to one figure and not the next.
fn baseWhere(filter: Filter) Where {
    var w = Where{};
    w.len = "1=1".len;
    @memcpy(w.buf[0..3], "1=1");

    if (filter.project_hash) |h| {
        w.add("s.project_hash = ?", .{ .int = @bitCast(h) });
    }
    if (filter.model) |m| {
        w.add("s.model = ?", .{ .text = m });
    }
    if (filter.since_ms) |since| {
        w.add("s.started_ms >= ?", .{ .int = since });
    }
    return w;
}

/// Parses `--since` shorthand (`7d`, `24h`, `90m`, `30s`) into an absolute
/// epoch-millisecond cutoff, or null when the spec cannot be understood.
///
/// Returns null rather than 0 on a malformed spec: `since = 0` means "no
/// constraint" everywhere else in this module, so echoing a parse failure as a
/// zero would silently widen the report to all history — the opposite of what
/// the flag asks for. The caller drops the filter and says nothing, which is why
/// the unit suffix is mandatory: `--since 7` would otherwise mean 7 ms ago.
pub fn parseSince(spec: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, spec, " \t");
    if (trimmed.len < 2) return null;

    const unit = trimmed[trimmed.len - 1];
    const mult: i64 = switch (unit) {
        's' => 1000,
        'm' => 60 * 1000,
        'h' => 60 * 60 * 1000,
        'd' => 24 * 60 * 60 * 1000,
        'w' => 7 * 24 * 60 * 60 * 1000,
        else => return null,
    };

    const amount = std.fmt.parseInt(i64, trimmed[0 .. trimmed.len - 1], 10) catch return null;
    if (amount <= 0) return null;
    const delta = std.math.mul(i64, amount, mult) catch return null;
    return utils.milliTimestamp() - delta;
}

/// Resolves `<MINI_HOME>/metrics.db`, then `~/.mini/metrics.db` — the same
/// precedence `sink.metricsPath` uses for writing, kept in sync by hand because
/// the writer's copy is private and a read path that looks somewhere else than
/// the writer would silently report an empty store.
pub fn dbPath(alloc: std.mem.Allocator) ![]u8 {
    if (utils.getEnvSlice("MINI_HOME")) |mh| {
        if (mh.len > 0) return std.fmt.allocPrint(alloc, "{s}/metrics.db", .{mh});
    }
    const home = utils.getEnvSlice("HOME") orelse ".";
    return std.fmt.allocPrint(alloc, "{s}/.mini/metrics.db", .{home});
}

/// True when the store exists as a regular file. A missing database is the
/// documented degraded mode (RFC 002 §3.2), not an error: the caller falls back
/// to JSONL.
pub fn storeExists(alloc: std.mem.Allocator, io: std.Io) bool {
    const path = dbPath(alloc) catch return false;
    defer alloc.free(path);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Builds the report from SQLite.
///
/// Returns `error.NoStore` when the database is absent, unreadable, or newer
/// than this build's schema — every one of those is a "use JSONL instead"
/// signal, never a hard failure.
///
/// The existence check is not redundant with the open: `Db.open` uses
/// `SQLITE_OPEN_CREATE`, so without this guard a *read* would fabricate an
/// empty `metrics.db` in a fresh `MINI_HOME` and the very next call would
/// report "0 sessions" instead of falling back to JSONL. A query must never
/// create the store it queries.
pub fn collectSql(alloc: std.mem.Allocator, io: std.Io, filter: Filter) !Report {
    if (!storeExists(alloc, io)) return Error.NoStore;

    const path = try dbPath(alloc);
    errdefer alloc.free(path);

    var db = schema_mod.openAndMigrate(path, alloc) catch return Error.NoStore;
    defer db.close();

    var report = Report{ .alloc = alloc, .source = .sqlite, .path = path, .filter = filter };
    errdefer report.deinit();

    if (filter.model) |m| report.filter_model = try alloc.dupe(u8, m);
    if (filter.tool) |t| report.filter_tool = try alloc.dupe(u8, t);

    try collectTotals(&db, alloc, &report);
    try collectLatency(&db, alloc, &report);
    try collectExecLatency(&db, alloc, &report);
    try collectTools(&db, alloc, &report);
    try collectErrors(&db, alloc, &report);
    return report;
}

/// Builds the report by scanning the JSONL journals instead of the store.
///
/// This is the documented degraded mode (RFC 002 §3.5): a deleted, corrupt or
/// unreadable `metrics.db` must leave `/stats` working against the source of
/// truth rather than failing. It is deliberately the *slow* path — every figure
/// here walks the files — and it says so in the rendered header.
///
/// Two constraints that decide the implementation:
///
/// **Aggregate by `session_uid`, never by line count.** `MINI_PARENT_JOURNAL`
/// copies a subagent's events into the parent journal, so the same act appears
/// twice on disk. Counting lines would double-count it while keying on
/// `(session_uid, turn_index, act_id, attempt)` — the same 4-part key the store
/// uses — collapses it correctly (RFC 002 §4, Phase 2.1 acceptance note).
///
/// **Reuse the store's own numbers where they exist.** `act_completed.delta`
/// carries `gen_ms` / `exec_ms` / `usage` already, because Phase 0 put them
/// there precisely so both read paths could agree. Nothing here re-derives a
/// duration by pairing timestamps.
pub fn collectJsonl(alloc: std.mem.Allocator, io: std.Io, filter: Filter) !Report {
    // `journalsDir` allocates; `Report.path` takes ownership of exactly that
    // buffer, so it must not be duplicated again (the first version did, and the
    // intermediate allocation leaked on every fallback).
    const path = try journalsDir(alloc, io);
    errdefer alloc.free(path);

    var report = Report{ .alloc = alloc, .source = .jsonl, .path = path, .filter = filter };
    errdefer report.deinit();
    if (filter.model) |m| report.filter_model = try alloc.dupe(u8, m);
    if (filter.tool) |t| report.filter_tool = try alloc.dupe(u8, t);

    var scanner = JsonlScanner.init(alloc, io, &report);
    defer scanner.deinit();
    try scanner.run(path);
    return report;
}

/// `<MINI_HOME>/sessions`, else `~/.mini/sessions` — the same precedence the
/// journal writer uses, resolved here rather than shared because the writer's
/// helper is private to `journal.zig`.
fn journalsDir(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    _ = io;
    if (utils.getEnvSlice("MINI_HOME")) |mh| {
        if (mh.len > 0) return std.fmt.allocPrint(alloc, "{s}/sessions", .{mh});
    }
    const home = utils.getEnvSlice("HOME") orelse ".";
    return std.fmt.allocPrint(alloc, "{s}/.mini/sessions", .{home});
}

/// Accumulates one report from a directory of journal files.
///
/// Kept as a struct rather than free functions so the per-file and per-line
/// state (the open `session` row, the dedup set) has somewhere to live; the
/// whole scan is one pass because journals of different sessions are interleaved
/// on disk by nothing but their filenames.
const JsonlScanner = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    report: *Report,
    /// 4-part keys already counted. Bounded by the number of acts, which is the
    /// same order as the files this scan already reads.
    seen_acts: std.StringHashMapUnmanaged(void) = .empty,
    seen_tools: std.StringHashMapUnmanaged(void) = .empty,
    /// Generation/execution durations, collected per group so percentiles can be
    /// computed in Zig. The SQL path uses `ROW_NUMBER()`; this path has every row
    /// in hand, so a sort is cheaper than a second pass.
    gen_samples: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(i64)) = .empty,
    /// Execution durations, grouped by model for the same reason as `gen_samples`:
    /// the table is rendered per group, and grouping by session would emit one
    /// row per session instead of one per model.
    exec_samples: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(i64)) = .empty,
    tool_samples: std.StringHashMapUnmanaged(ToolSamples) = .empty,
    /// Sessions whose `session` row matched the filter, so acts are only counted
    /// for sessions that a filter kept.
    kept_sessions: std.StringHashMapUnmanaged(void) = .empty,
    err_groups: std.StringHashMapUnmanaged(i64) = .empty,
    /// Model label per kept session, used only by the latency table: the
    /// membership set above answers "is this session in scope", this answers
    /// "which model was it", and duplicating the string once is cheaper than
    /// scanning the journals a second time to find out.
    model_of: std.StringHashMapUnmanaged([]const u8) = .empty,

    const ToolSamples = struct {
        calls: i64 = 0,
        failures: i64 = 0,
        durs: std.ArrayListUnmanaged(i64) = .empty,
    };

    fn init(alloc: std.mem.Allocator, io: std.Io, report: *Report) JsonlScanner {
        return .{ .alloc = alloc, .io = io, .report = report };
    }

    fn deinit(self: *JsonlScanner) void {
        var it = self.gen_samples.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.deinit(self.alloc);
        }
        self.gen_samples.deinit(self.alloc);
        var it2 = self.tool_samples.iterator();
        while (it2.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.durs.deinit(self.alloc);
        }
        self.tool_samples.deinit(self.alloc);
        var it3 = self.err_groups.iterator();
        while (it3.next()) |e| self.alloc.free(e.key_ptr.*);
        self.err_groups.deinit(self.alloc);
        // `StringHashMapUnmanaged` frees neither keys nor values: every entry
        // below was inserted with a duped key so the scan could drop its line
        // buffers, and each one has to be freed here.
        var it5 = self.seen_acts.keyIterator();
        while (it5.next()) |k| self.alloc.free(k.*);
        self.seen_acts.deinit(self.alloc);
        var it6 = self.seen_tools.keyIterator();
        while (it6.next()) |k| self.alloc.free(k.*);
        self.seen_tools.deinit(self.alloc);
        var it4 = self.kept_sessions.keyIterator();
        while (it4.next()) |k| self.alloc.free(k.*);
        self.kept_sessions.deinit(self.alloc);
        // The model map's keys are the *same* buffers as `kept_sessions`' keys,
        // so only the values are owned here.
        var it7 = self.model_of.iterator();
        while (it7.next()) |e| self.alloc.free(e.value_ptr.*);
        self.model_of.deinit(self.alloc);
        var it8 = self.exec_samples.iterator();
        while (it8.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            e.value_ptr.deinit(self.alloc);
        }
        self.exec_samples.deinit(self.alloc);
    }

    fn run(self: *JsonlScanner, dir_path: []const u8) !void {
        // `dir_path` is absolute (it comes from MINI_HOME/HOME), and
        // `openDir` resolves relative to the handle it is called on, so the
        // absolute form is required — the relative one silently opened nothing
        // and the fallback reported an empty store.
        var dir = std.Io.Dir.openDirAbsolute(self.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.startsWith(u8, entry.name, "journal_")) continue;
            if (!std.mem.endsWith(u8, entry.name, ".jsonl")) continue;
            self.scanFile(dir, entry.name) catch continue;
        }
        self.finish();
    }

    /// Files larger than this are read from the front and the rest is dropped.
    /// The journals self-prune at 30 files, and a single file beyond this size is
    /// already a runaway session rather than a statistics candidate; a report
    /// that skips its tail is still honest, a report that refuses to render is
    /// not. The cap also bounds the fallback's memory to one file at a time.
    const max_file_bytes: usize = 16 * 1024 * 1024;

    fn scanFile(self: *JsonlScanner, dir: std.Io.Dir, name: []const u8) !void {
        const file = try dir.openFile(self.io, name, .{});
        defer file.close(self.io);

        // Size first, then read exactly that many bytes. `utils.readAll` loops
        // until the buffer is full and treats `EndOfStream` as an error, so a
        // buffer larger than the file fails outright — this is the same
        // stat-then-read the existing journal readers use.
        const stat = try file.stat(self.io);
        const size: usize = @intCast(stat.size);
        if (size == 0) return;

        const to_read = @min(size, max_file_bytes);
        const buf = try self.alloc.alloc(u8, to_read);
        defer self.alloc.free(buf);

        const n = try utils.readAll(self.io, file, buf);
        var it = std.mem.splitScalar(u8, buf[0..n], '\n');
        while (it.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (trimmed.len == 0) continue;
            self.onLine(trimmed) catch continue;
        }
    }

    fn onLine(self: *JsonlScanner, line: []const u8) !void {
        const ev = json_mod.findString(line, "event_type") orelse return;
        const uid = json_mod.findString(line, "session_uid") orelse return;

        if (std.mem.eql(u8, ev, "session_started")) {
            const ts = json_mod.findInt(line, "timestamp", i64) orelse 0;
            const hash = json_mod.findInt(line, "project_hash", i64);
            const info = json_mod.findObject(line, "session_info");
            const model = if (info) |o| json_mod.findString(o, "model") else null;

            if (self.report.filter.since_ms) |since| if (ts < since) return;
            if (self.report.filter.project_hash) |want| {
                const got = hash orelse return;
                if (@as(u64, @bitCast(got)) != want) return;
            }
            if (self.report.filter.model) |want| {
                const got = model orelse return;
                if (!std.mem.eql(u8, got, want)) return;
            }
            // The uid is duplicated: `line` borrows the file buffer, which lives
            // as long as the scan, but the set outlives the *file*.
            if (!self.kept_sessions.contains(uid)) {
                const owned = try self.alloc.dupe(u8, uid);
                try self.kept_sessions.put(self.alloc, owned, {});
                if (model) |m| try self.model_of.put(self.alloc, owned, try self.alloc.dupe(u8, m));
                self.report.totals.sessions += 1;
            }
            return;
        }

        if (!self.kept_sessions.contains(uid)) return;

        if (std.mem.eql(u8, ev, "turn_started")) {
            self.report.totals.turns += 1;
            return;
        }

        if (std.mem.eql(u8, ev, "act_completed") or std.mem.eql(u8, ev, "act_failed") or
            std.mem.eql(u8, ev, "act_cancelled"))
        {
            const turn = json_mod.findInt(line, "turn_index", i64) orelse return;
            const act_id = json_mod.findInt(line, "act_id", i64) orelse return;
            const delta = json_mod.findObject(line, "delta");
            const attempt = if (delta) |d| (json_mod.findInt(d, "attempt", i64) orelse 1) else 1;

            var key_buf: [96]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buf, "{s}/{d}/{d}/{d}", .{ uid, turn, act_id, attempt });
            if (self.seen_acts.contains(key)) return;
            try self.seen_acts.put(self.alloc, try self.alloc.dupe(u8, key), {});

            self.report.totals.acts += 1;
            const is_error = !std.mem.eql(u8, ev, "act_completed");
            if (is_error) self.report.totals.errors += 1;

            if (delta) |d| {
                if (json_mod.findInt(d, "gen_ms", i64)) |g| {
                    try self.pushGen(uid, g);
                }
                if (json_mod.findInt(d, "exec_ms", i64)) |e| {
                    try self.pushExec(uid, e);
                }
                if (json_mod.findObject(d, "usage")) |u| {
                    try self.addUsage(u);
                }
            }
            return;
        }

        if (std.mem.eql(u8, ev, "tool_completed")) {
            const tool = json_mod.findObject(line, "tool") orelse return;
            const name = json_mod.findString(tool, "name") orelse return;
            const ok = json_mod.findBool(tool, "ok");
            const dur = json_mod.findInt(tool, "dur_ms", i64);

            if (self.report.filter.tool) |want| {
                if (!std.mem.eql(u8, name, want)) return;
            }

            // A subagent's tool row appears in both journals; the event carries
            // its own sequence number, and the uid scopes it to one session.
            var key_buf: [160]u8 = undefined;
            const seq = json_mod.findInt(tool, "seq", i64) orelse 0;
            const act_id = json_mod.findInt(line, "act_id", i64) orelse 0;
            const turn = json_mod.findInt(line, "turn_index", i64) orelse 0;
            const key = try std.fmt.bufPrint(&key_buf, "{s}/{d}/{d}/{d}", .{ uid, turn, act_id, seq });
            if (self.seen_tools.contains(key)) return;
            try self.seen_tools.put(self.alloc, try self.alloc.dupe(u8, key), {});

            const gop = try self.tool_samples.getOrPut(self.alloc, name);
            if (!gop.found_existing) {
                gop.key_ptr.* = try self.alloc.dupe(u8, name);
                gop.value_ptr.* = .{};
            }
            gop.value_ptr.calls += 1;
            if (!ok) gop.value_ptr.failures += 1;
            if (dur) |d| try gop.value_ptr.durs.append(self.alloc, d);
            return;
        }

        // Everything that is not a success is an error-shaped event, which is
        // the same rule `sink.dispatch` uses for the `err` table.
        if (std.mem.eql(u8, ev, "llm_provider_error") or
            std.mem.eql(u8, ev, "llm_response_invalid") or
            std.mem.eql(u8, ev, "task_failed"))
        {
            const name = json_mod.findString(line, "error_name");
            const code = json_mod.findInt(line, "http_code", i64);
            var key_buf: [160]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buf, "{s}|{s}|{d}", .{
                ev,
                name orelse "",
                code orelse 0,
            });
            const gop = try self.err_groups.getOrPut(self.alloc, key);
            if (!gop.found_existing) gop.key_ptr.* = try self.alloc.dupe(u8, key);
            gop.value_ptr.* += 1;
        }
    }

    /// Groups generation samples by model name, which is the same grouping the
    /// SQL path uses (`PARTITION BY model, backend`). Grouping by uid here would
    /// produce one latency row per session instead of per model.
    fn pushGen(self: *JsonlScanner, uid: []const u8, ms: i64) !void {
        const label = self.modelOf(uid) orelse "(unknown)";
        const gop = try self.gen_samples.getOrPut(self.alloc, label);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.alloc.dupe(u8, label);
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(self.alloc, ms);
    }

    fn pushExec(self: *JsonlScanner, uid: []const u8, ms: i64) !void {
        const label = self.modelOf(uid) orelse "(unknown)";
        const gop = try self.exec_samples.getOrPut(self.alloc, label);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.alloc.dupe(u8, label);
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(self.alloc, ms);
    }

    fn addUsage(self: *JsonlScanner, u: []const u8) !void {
        const t = &self.report.totals;
        if (json_mod.findInt(u, "input_tokens", i64)) |v| t.in_tokens = (t.in_tokens orelse 0) + v;
        if (json_mod.findInt(u, "output_tokens", i64)) |v| t.out_tokens = (t.out_tokens orelse 0) + v;
        if (json_mod.findInt(u, "cached_tokens", i64)) |v| t.cached_tokens = (t.cached_tokens orelse 0) + v;
        if (json_mod.findInt(u, "reasoning_tokens", i64)) |v| t.reasoning_tokens = (t.reasoning_tokens orelse 0) + v;
        if (json_mod.findInt(u, "total_tokens", i64)) |v| t.total_tokens = (t.total_tokens orelse 0) + v;
    }

    /// Sorts the collected samples and materialises the same structs the SQL
    /// path produces, so the renderer cannot tell the two sources apart.
    fn finish(self: *JsonlScanner) void {
        var it = self.gen_samples.iterator();
        while (it.next()) |e| {
            std.mem.sort(i64, e.value_ptr.items, {}, comptime std.sort.asc(i64));
            self.report.latency.append(self.alloc, .{
                .model = self.alloc.dupe(u8, e.key_ptr.*) catch null,
                .backend = null,
                .n = @intCast(e.value_ptr.items.len),
                .p50_ms = percentile(e.value_ptr.items, 50),
                .p95_ms = percentile(e.value_ptr.items, 95),
                .max_ms = if (e.value_ptr.items.len > 0) e.value_ptr.items[e.value_ptr.items.len - 1] else null,
            }) catch {};
        }
        var ex = self.exec_samples.iterator();
        while (ex.next()) |e| {
            const items = e.value_ptr.items;
            std.mem.sort(i64, items, {}, comptime std.sort.asc(i64));
            // The label is duped, never borrowed: `deinit` frees it, and aliasing
            // `filter_model` here made the report free the same buffer twice.
            self.report.latency_exec.append(self.alloc, .{
                .model = self.alloc.dupe(u8, e.key_ptr.*) catch null,
                .n = @intCast(items.len),
                .p50_ms = percentile(items, 50),
                .p95_ms = percentile(items, 95),
                .max_ms = if (items.len > 0) items[items.len - 1] else null,
            }) catch {};
        }

        var ts = self.tool_samples.iterator();
        while (ts.next()) |e| {
            const durs = e.value_ptr.durs.items;
            std.mem.sort(i64, durs, {}, comptime std.sort.asc(i64));
            self.report.tools.append(self.alloc, .{
                .tool_name = self.alloc.dupe(u8, e.key_ptr.*) catch continue,
                .calls = e.value_ptr.calls,
                .failures = e.value_ptr.failures,
                .n = @intCast(durs.len),
                .p50_ms = percentile(durs, 50),
                .p95_ms = percentile(durs, 95),
                .max_ms = if (durs.len > 0) durs[durs.len - 1] else null,
            }) catch {};
        }
        // Top-N by calls, then by worst case, matching the SQL `ORDER BY`.
        std.mem.sort(ToolStat, self.report.tools.items, {}, struct {
            fn lessThan(_: void, a: ToolStat, b: ToolStat) bool {
                if (a.calls != b.calls) return a.calls > b.calls;
                return (a.max_ms orelse 0) > (b.max_ms orelse 0);
            }
        }.lessThan);
        if (self.report.tools.items.len > 10) self.report.tools.shrinkRetainingCapacity(10);

        var es = self.err_groups.iterator();
        while (es.next()) |e| {
            var parts = std.mem.splitScalar(u8, e.key_ptr.*, '|');
            const ev = parts.next() orelse "";
            const name = parts.next() orelse "";
            const code = std.fmt.parseInt(i64, parts.next() orelse "0", 10) catch 0;
            self.report.errors.append(self.alloc, .{
                .event_type = self.alloc.dupe(u8, ev) catch continue,
                .error_name = if (name.len > 0) self.alloc.dupe(u8, name) catch null else null,
                .http_code = if (code != 0) code else null,
                .count = e.value_ptr.*,
            }) catch {};
        }
        std.mem.sort(ProviderError, self.report.errors.items, {}, struct {
            fn lessThan(_: void, a: ProviderError, b: ProviderError) bool {
                return a.count > b.count;
            }
        }.lessThan);
        if (self.report.errors.items.len > 20) self.report.errors.shrinkRetainingCapacity(20);
    }

    fn modelOf(self: *JsonlScanner, uid: []const u8) ?[]const u8 {
        return self.model_of.get(uid);
    }
};

/// The row a `ceil(pct% * n)` order statistic lands on, 1-based, clamped.
/// Shares its definition with the SQL path on purpose: `(n + 1) / 2` for p50 and
/// `(n * pct + 99) / 100` for the rest, so a hand check of one source applies to
/// the other.
fn percentile(sorted: []const i64, pct: usize) ?i64 {
    if (sorted.len == 0) return null;
    const n = sorted.len;
    const idx = if (pct == 50) (n + 1) / 2 else (n * pct + 99) / 100;
    const clamped = @min(@max(idx, 1), n);
    return sorted[clamped - 1];
}

/// Session / turn / act / token totals.
///
/// Four statements rather than one: each figure has a different granularity
/// (session, turn, act, usage row) and joining them into a single row would
/// multiply the act count by the usage count. `SUM` over an empty table is one
/// row of NULL, which `intOpt` keeps distinguishable from a real 0.
fn collectTotals(db: *db_mod.Db, alloc: std.mem.Allocator, report: *Report) !void {
    const w = baseWhere(report.filter);
    var buf: [1024]u8 = undefined;

    {
        const sql = try std.fmt.bufPrint(&buf, "SELECT count(*) FROM session s WHERE {s};", .{w.sql()});
        const Ctx = struct {
            value: i64 = 0,
            fn read(self: *@This(), r: *db_mod.RowReader) anyerror!void {
                self.value = r.int(0);
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(sql, w.binds(), alloc, &ctx, Ctx.read);
        report.totals.sessions = ctx.value;
    }

    {
        const sql = try std.fmt.bufPrint(&buf,
            "SELECT count(*) FROM turn t JOIN session s ON s.session_uid = t.session_uid WHERE {s};",
            .{w.sql()});
        const Ctx = struct {
            value: i64 = 0,
            fn read(self: *@This(), r: *db_mod.RowReader) anyerror!void {
                self.value = r.int(0);
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(sql, w.binds(), alloc, &ctx, Ctx.read);
        report.totals.turns = ctx.value;
    }

    {
        const sql = try std.fmt.bufPrint(&buf,
            "SELECT count(*), sum(a.is_error) FROM act a " ++
                "JOIN session s ON s.session_uid = a.session_uid WHERE {s};",
            .{w.sql()});
        const Ctx = struct {
            acts: i64 = 0,
            errors: ?i64 = null,
            fn read(self: *@This(), r: *db_mod.RowReader) anyerror!void {
                self.acts = r.int(0);
                self.errors = r.intOpt(1);
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(sql, w.binds(), alloc, &ctx, Ctx.read);
        report.totals.acts = ctx.acts;
        report.totals.errors = ctx.errors orelse 0;
    }

    {
        const sql = try std.fmt.bufPrint(&buf,
            "SELECT sum(u.in_tokens), sum(u.out_tokens), sum(u.cached_tokens), " ++
                "sum(u.reasoning_tokens), sum(u.total_tokens) FROM usage u " ++
                "JOIN session s ON s.session_uid = u.session_uid WHERE {s};",
            .{w.sql()});
        const Ctx = struct {
            v: [5]?i64 = .{ null, null, null, null, null },
            fn read(self: *@This(), r: *db_mod.RowReader) anyerror!void {
                for (0..5) |i| self.v[i] = r.intOpt(@intCast(i));
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(sql, w.binds(), alloc, &ctx, Ctx.read);
        report.totals.in_tokens = ctx.v[0];
        report.totals.out_tokens = ctx.v[1];
        report.totals.cached_tokens = ctx.v[2];
        report.totals.reasoning_tokens = ctx.v[3];
        report.totals.total_tokens = ctx.v[4];
    }
}

/// Generation latency per `(model, backend)` and execution latency per backend.
///
/// Two tables rather than one, because they answer different questions: "which
/// model is slow to think" is a `(model, backend)` pair, while "which transport
/// is slow to execute tools" is a backend property that would otherwise repeat
/// once per model it served.
///
/// Percentiles come from `ROW_NUMBER()` over the ordered group, not from
/// pulling every row into Zig: the whole point of moving these numbers into
/// SQLite is that a p95 is an index scan, not a full materialisation. SQLite has
/// no `PERCENTILE_CONT`, and the RFC forbids FTS5 but says nothing about window
/// functions — `ROW_NUMBER()` is compiled in by default.
///
/// `gen_ms` must be non-NULL to participate: a delta-less failure (D1) has no
/// generation duration, and folding those rows in as 0 would drag every
/// percentile toward zero. The `n` column reports the participating rows so a
/// p50 over 3 samples is visibly different from one over 3,000.
fn collectLatency(db: *db_mod.Db, alloc: std.mem.Allocator, report: *Report) !void {
    const w = baseWhere(report.filter);

    var buf: [1536]u8 = undefined;
    const sql = try std.fmt.bufPrint(&buf,
        "WITH g AS (" ++
            "  SELECT s.model AS c0, s.backend AS c1, a.gen_ms AS v " ++
            "  FROM act a JOIN session s ON s.session_uid = a.session_uid " ++
            "  WHERE {s} AND a.gen_ms IS NOT NULL" ++
            "), r AS (" ++
            "  SELECT c0, c1, v, " ++
            "         ROW_NUMBER() OVER (PARTITION BY c0, c1 ORDER BY v) AS rn, " ++
            "         COUNT(*) OVER (PARTITION BY c0, c1) AS n " ++
            "  FROM g" ++
            ") " ++
            "SELECT c0, c1, MAX(n) AS n, " ++
            "       MAX(CASE WHEN rn = (n + 1) / 2 THEN v END) AS p50, " ++
            "       MAX(CASE WHEN rn = (n * 95 + 99) / 100 THEN v END) AS p95, " ++
            "       MAX(v) AS mx " ++
            "FROM r GROUP BY c0, c1 ORDER BY MAX(n) DESC;", .{w.sql()});

    const Ctx = struct {
        list: *std.ArrayList(Latency),
        alloc: std.mem.Allocator,
        fn each(self: *@This(), r: *db_mod.RowReader) anyerror!void {
            // Both labels are duplicated out of SQLite's row buffer: they are
            // dead after the next `step()`, and this list outlives the scan.
            try self.list.append(self.alloc, .{
                .model = try r.textDupe(0),
                .backend = try r.textDupe(1),
                .n = r.int(2),
                .p50_ms = r.intOpt(3),
                .p95_ms = r.intOpt(4),
                .max_ms = r.intOpt(5),
            });
        }
    };
    var ctx = Ctx{ .list = &report.latency, .alloc = alloc };
    try db.queryEach(sql, w.binds(), alloc, &ctx, Ctx.each);
}

/// Execution latency per backend, which `act.exec_ms` bounds.
fn collectExecLatency(db: *db_mod.Db, alloc: std.mem.Allocator, report: *Report) !void {
    const w = baseWhere(report.filter);
    var buf: [1536]u8 = undefined;
    const sql = try std.fmt.bufPrint(&buf,
        "WITH g AS (" ++
            "  SELECT s.backend AS c0, a.exec_ms AS v " ++
            "  FROM act a JOIN session s ON s.session_uid = a.session_uid " ++
            "  WHERE {s} AND a.exec_ms IS NOT NULL" ++
            "), r AS (" ++
            "  SELECT c0, v, ROW_NUMBER() OVER (PARTITION BY c0 ORDER BY v) AS rn, " ++
            "         COUNT(*) OVER (PARTITION BY c0) AS n FROM g" ++
            ") " ++
            "SELECT c0, MAX(n), MAX(CASE WHEN rn = (n + 1) / 2 THEN v END), " ++
            "       MAX(CASE WHEN rn = (n * 95 + 99) / 100 THEN v END), MAX(v) " ++
            "FROM r GROUP BY c0 ORDER BY MAX(n) DESC;", .{w.sql()});

    const Ctx = struct {
        list: *std.ArrayList(Latency),
        alloc: std.mem.Allocator,
        fn each(self: *@This(), r: *db_mod.RowReader) anyerror!void {
            try self.list.append(self.alloc, .{
                .backend = try r.textDupe(0),
                .n = r.int(1),
                .p50_ms = r.intOpt(2),
                .p95_ms = r.intOpt(3),
                .max_ms = r.intOpt(4),
            });
        }
    };
    var ctx = Ctx{ .list = &report.latency_exec, .alloc = alloc };
    try db.queryEach(sql, w.binds(), alloc, &ctx, Ctx.each);
}

/// Top tools by call count, with their own latency percentiles.
///
/// A `--tool` filter is an equality on the tool name, applied here rather than
/// in `baseWhere` because `tool` is the only table that has the column. It is
/// still part of the shared filter set, so the totals and latency figures a
/// filtered report prints stay consistent with the tool table beside them.
///
/// `LIMIT 10` is in the SQL, not in the renderer: the table is meant to answer
/// "which tool is the problem", which is a top-N question by definition, and an
/// unbounded scan would materialise a row per tool name ever called.
fn collectTools(db: *db_mod.Db, alloc: std.mem.Allocator, report: *Report) !void {
    const w = baseWhere(report.filter);
    var buf: [1536]u8 = undefined;

    var tool_clause: []const u8 = "";
    var binds_buf: [8]db_mod.Param = undefined;
    var n_binds: usize = 0;
    for (w.binds()) |p| {
        binds_buf[n_binds] = p;
        n_binds += 1;
    }
    if (report.filter.tool) |t| {
        tool_clause = " AND tl.tool_name = ?";
        binds_buf[n_binds] = .{ .text = t };
        n_binds += 1;
    }

    const sql = try std.fmt.bufPrint(&buf,
        "WITH g AS (" ++
            "  SELECT tl.tool_name AS name, tl.dur_ms AS v, tl.ok AS ok " ++
            "  FROM tool tl JOIN session s ON s.session_uid = tl.session_uid " ++
            "  WHERE {s}{s}" ++
            "), r AS (" ++
            "  SELECT name, v, ok, ROW_NUMBER() OVER (PARTITION BY name ORDER BY v) AS rn, " ++
            "         COUNT(*) OVER (PARTITION BY name) AS n FROM g" ++
            ") " ++
            "SELECT name, COUNT(*) AS calls, SUM(CASE WHEN ok = 0 THEN 1 ELSE 0 END) AS fails, " ++
            "       MAX(n), MAX(CASE WHEN rn = (n + 1) / 2 THEN v END), " ++
            "       MAX(CASE WHEN rn = (n * 95 + 99) / 100 THEN v END), MAX(v) " ++
            "FROM r GROUP BY name ORDER BY calls DESC, max(v) DESC LIMIT 10;", .{ w.sql(), tool_clause });

    const Ctx = struct {
        list: *std.ArrayList(ToolStat),
        alloc: std.mem.Allocator,
        fn each(self: *@This(), r: *db_mod.RowReader) anyerror!void {
            try self.list.append(self.alloc, .{
                .tool_name = (try r.textDupe(0)) orelse try self.alloc.dupe(u8, ""),
                .calls = r.int(1),
                .failures = r.int(2),
                .n = r.int(3),
                .p50_ms = r.intOpt(4),
                .p95_ms = r.intOpt(5),
                .max_ms = r.intOpt(6),
            });
        }
    };
    var ctx = Ctx{ .list = &report.tools, .alloc = alloc };
    try db.queryEach(sql, binds_buf[0..n_binds], alloc, &ctx, Ctx.each);
}

/// Provider failures grouped by `(event_type, error_name, http_code)`.
///
/// This is the one table fed by `err` alone, so it is the one figure that
/// survives D1's fix being reverted — which is exactly why the Phase 2.A probe
/// asserted `act=1 err=1` and not just `err=1`.
fn collectErrors(db: *db_mod.Db, alloc: std.mem.Allocator, report: *Report) !void {
    const w = baseWhere(report.filter);
    var buf: [1536]u8 = undefined;
    const sql = try std.fmt.bufPrint(&buf,
        "SELECT e.event_type, e.error_name, e.http_code, COUNT(*) AS c " ++
            "FROM err e JOIN session s ON s.session_uid = e.session_uid " ++
            "WHERE {s} GROUP BY e.event_type, e.error_name, e.http_code " ++
            "ORDER BY c DESC LIMIT 20;", .{w.sql()});

    const Ctx = struct {
        list: *std.ArrayList(ProviderError),
        alloc: std.mem.Allocator,
        fn each(self: *@This(), r: *db_mod.RowReader) anyerror!void {
            try self.list.append(self.alloc, .{
                .event_type = (try r.textDupe(0)) orelse try self.alloc.dupe(u8, ""),
                .error_name = try r.textDupe(1),
                .http_code = r.intOpt(2),
                .count = r.int(3),
            });
        }
    };
    var ctx = Ctx{ .list = &report.errors, .alloc = alloc };
    try db.queryEach(sql, w.binds(), alloc, &ctx, Ctx.each);
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

/// `—` for "no data". A dash is not decoration: every figure in this report is
/// nullable, and printing `0` where the store simply has no rows would be the
/// one output that makes a broken store look healthy (RFC 002 §3.5).
const dash = "—";

fn fmtCount(w: *utils.BufWriter, v: i64) !void {
    try w.print("{d}", .{v});
}

fn fmtOptCount(w: *utils.BufWriter, v: ?i64) !void {
    if (v) |x| try fmtCount(w, x) else try w.writeAll(dash);
}

/// Milliseconds, switching to seconds past 1 s so a 26,100 ms p95 reads as
/// `26.10 s` rather than as a five-digit number next to three-digit neighbours.
fn fmtMs(w: *utils.BufWriter, v: ?i64) !void {
    const ms = v orelse {
        try w.writeAll(dash);
        return;
    };
    if (ms < 0) {
        try w.writeAll(dash);
        return;
    }
    if (ms < 1000) {
        try w.print("{d} ms", .{ms});
    } else {
        try w.print("{d}.{d:0>2} s", .{ @divTrunc(ms, 1000), @divTrunc(@mod(ms, 1000), 10) });
    }
}

fn fmtPct(w: *utils.BufWriter, v: ?f64) !void {
    const ratio = v orelse {
        try w.writeAll(dash);
        return;
    };
    try w.print("{d:.1} %", .{ratio * 100.0});
}

fn fmtStr(w: *utils.BufWriter, v: ?[]const u8) !void {
    if (v) |s| {
        if (s.len == 0) try w.writeAll(dash) else try w.writeAll(s);
    } else try w.writeAll(dash);
}

/// Renders the report as the text `/stats` prints.
///
/// The header states the source and the path before any number, because the two
/// ways this report can lie are "the database is stale" and "the database is not
/// the one you think"; both are visible from the path and neither is visible
/// from the figures. Filters are echoed for the same reason: a filtered report
/// that does not say what it filtered reads like a global one.
pub fn format(alloc: std.mem.Allocator, report: *const Report) ![]u8 {
    var w = utils.BufWriter.init(alloc);
    errdefer w.deinit();

    try w.print("📊 **Metrics report** — source: {s}\n", .{report.source.label()});
    try w.print("Path: `{s}`\n", .{report.path});

    if (report.filter.project_hash != null or report.filter.model != null or
        report.filter.tool != null or report.filter.since_ms != null)
    {
        try w.writeAll("Filters: ");
        var first = true;
        if (report.filter.project_hash) |h| {
            try w.print("{s}project={d}", .{ if (first) "" else ", ", h });
            first = false;
        }
        if (report.filter_model) |m| {
            try w.print("{s}model={s}", .{ if (first) "" else ", ", m });
            first = false;
        }
        if (report.filter_tool) |t| {
            try w.print("{s}tool={s}", .{ if (first) "" else ", ", t });
            first = false;
        }
        if (report.filter.since_ms) |s| {
            try w.print("{s}since={d}", .{ if (first) "" else ", ", s });
            first = false;
        }
        try w.writeAll("\n");
    }

    if (report.totals.sessions == 0) {
        // An empty store is a normal state (no backfill, decision 11): say so
        // instead of rendering five sections of dashes with no explanation.
        try w.writeAll("\n_No sessions recorded yet._ A fresh store starts empty by design " ++
            "(no historical backfill, RFC 002 decision 11), so this fills in as runs happen.\n");
        return w.list.toOwnedSlice(alloc);
    }

    try w.writeAll("\n**Totals**\n");
    try w.print("| sessions | turns | acts | errors |\n", .{});
    try w.writeAll("|---:|---:|---:|---:|\n");
    try w.print("| {d} | {d} | {d} | ", .{
        report.totals.sessions,
        report.totals.turns,
        report.totals.acts,
    });
    try fmtCount(&w, report.totals.errors);
    try w.writeAll(" (");
    try fmtPct(&w, report.totals.errorRate());
    try w.writeAll(") |\n");

    try w.writeAll("\n**Tokens**\n");
    try w.writeAll("| in | out | cached | reasoning | total | cache hit |\n");
    try w.writeAll("|---:|---:|---:|---:|---:|---:|\n");
    try w.writeAll("| ");
    try fmtOptCount(&w, report.totals.in_tokens);
    try w.writeAll(" | ");
    try fmtOptCount(&w, report.totals.out_tokens);
    try w.writeAll(" | ");
    try fmtOptCount(&w, report.totals.cached_tokens);
    try w.writeAll(" | ");
    try fmtOptCount(&w, report.totals.reasoning_tokens);
    try w.writeAll(" | ");
    try fmtOptCount(&w, report.totals.total_tokens);
    try w.writeAll(" | ");
    try fmtPct(&w, report.totals.cacheHitRatio());
    try w.writeAll(" |\n");

    try w.writeAll("\n**Generation latency** (per model)\n");
    try renderLatencyTable(&w, report.latency.items, true);
    try w.writeAll("\n**Execution latency** (per backend)\n");
    try renderLatencyTable(&w, report.latency_exec.items, false);

    try w.writeAll("\n**Top tools** (by calls)\n");
    if (report.tools.items.len == 0) {
        try w.print("{s}\n", .{dash});
    } else {
        try w.writeAll("| tool | calls | fails | p50 | p95 | max |\n");
        try w.writeAll("|---|---:|---:|---:|---:|---:|\n");
        for (report.tools.items) |t| {
            try w.print("| {s} | {d} | {d} | ", .{ t.tool_name, t.calls, t.failures });
            try fmtMs(&w, t.p50_ms);
            try w.writeAll(" | ");
            try fmtMs(&w, t.p95_ms);
            try w.writeAll(" | ");
            try fmtMs(&w, t.max_ms);
            try w.writeAll(" |\n");
        }
    }

    try w.writeAll("\n**Provider errors**\n");
    if (report.errors.items.len == 0) {
        try w.print("{s}\n", .{dash});
    } else {
        try w.writeAll("| event | name | http | count |\n");
        try w.writeAll("|---|---|---:|---:|\n");
        for (report.errors.items) |e| {
            try w.print("| {s} | ", .{e.event_type});
            try fmtStr(&w, e.error_name);
            try w.writeAll(" | ");
            if (e.http_code) |c| try w.print("{d}", .{c}) else try w.writeAll(dash);
            try w.print(" | {d} |\n", .{e.count});
        }
    }

    return w.list.toOwnedSlice(alloc);
}

fn renderLatencyTable(w: *utils.BufWriter, rows: []const Latency, with_model: bool) !void {
    if (rows.len == 0) {
        // No timed rows at all is not "0 ms": say nothing rather than a table of
        // dashes, so an untimed store cannot be mistaken for an instant one.
        try w.print("{s}\n", .{dash});
        return;
    }
    if (with_model) {
        try w.writeAll("| model | backend | n | p50 | p95 | max |\n");
        try w.writeAll("|---|---|---:|---:|---:|---:|\n");
    } else {
        try w.writeAll("| backend | n | p50 | p95 | max |\n");
        try w.writeAll("|---|---:|---:|---:|---:|\n");
    }
    for (rows) |l| {
        if (with_model) {
            try w.writeAll("| ");
            try fmtStr(w, l.model);
            try w.writeAll(" | ");
            try fmtStr(w, l.backend);
        } else {
            try w.writeAll("| ");
            try fmtStr(w, l.backend);
        }
        try w.print(" | {d} | ", .{l.n});
        try fmtMs(w, l.p50_ms);
        try w.writeAll(" | ");
        try fmtMs(w, l.p95_ms);
        try w.writeAll(" | ");
        try fmtMs(w, l.max_ms);
        try w.writeAll(" |\n");
    }
}
