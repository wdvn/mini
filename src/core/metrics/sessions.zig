//! core/metrics/sessions.zig — per-session reads for `session_diagnostics`
//! (RFC 002 Phase 2.2).
//!
//! `stats.zig` answers cross-session questions ("p95 across everything"); this
//! module answers the two single-session questions `list` and `detail` ask:
//! "what is the state of this PID" and "what were its last N events". Both are
//! served from `event_log` (schema v4), which mirrors the journal stream, so the
//! numbers here are the same numbers the JSONL scan produces — the acceptance
//! test for Phase 2.2 is exactly that equality, not a hand-written expectation.
//!
//! Deliberately **not** here: liveness. "Is the PID alive" is a `kill(pid, 0)`
//! probe, not a database question, and a store that answered it would report
//! every historical session as dead-and-correct or live-and-wrong depending on
//! PID reuse. The caller keeps probing, and this module only supplies what the
//! journal knows.
//!
//! Ownership: every `[]const u8` in the structs below is owned by the struct and
//! freed by its `deinit` — they are duplicated out of SQLite's row buffer, which
//! dies at the next `step()`.

const std = @import("std");
const db_mod = @import("db.zig");
const schema_mod = @import("schema.zig");
const stats_mod = @import("stats.zig");

/// The three event types the thinking profile is computed from. Everything else
/// in `event_log` contributes to counts and to the rendered tail, not to the
/// profile's durations.
pub const profile_event_types = "'act_started','llm_generation_ended','act_completed'";

/// SQL predicate: this `err` row carries real provider detail.
///
/// The sink writes *every* error-shaped event into `err`, including terminal
/// `task_failed`/`task_stalled`/`task_interrupted`, and those arrive with all
/// three detail columns null (their journal line has `error_detail: null`). The
/// JSONL scan counts and reports only lines with a non-null `error_detail`, so
/// an unfiltered SQL read over `err` would both over-count errors and — worse —
/// report "most recent error" as a blank terminal event instead of the provider
/// failure three rows earlier.
///
/// Spelled out inline per query rather than shared, because the predicate has to
/// name the table alias (`err` standalone, `e` in `loadTail`'s join) and a
/// mismatch fails only at prepare time — as an opaque `Error.PrepareFailed`.
pub const err_detail_present =
    "(err.error_name IS NOT NULL OR err.http_code IS NOT NULL OR err.server_error IS NOT NULL)";

/// One input row for the thinking profile, with the string columns already
/// reduced to the booleans and the enum the aggregation actually needs.
///
/// Doing the reduction in SQL (`response_validity = 'thinking_only'`) rather than
/// in Zig keeps borrowed text out of the row struct entirely: the JSONL scanner
/// and the SQL reader then produce the *same* type, which is what makes the
/// parity test a comparison instead of two parallel implementations.
pub const ActEventRow = struct {
    /// `act_started` / `llm_generation_ended` / `act_completed`.
    kind: Kind,
    act_id: usize,
    ts_ms: i64,
    /// Set on `act_completed` when the delta says the act produced no code.
    thinking_only: bool = false,
    /// `StateDelta.attempt`, on `act_completed` only.
    attempt: ?usize = null,

    pub const Kind = enum { started, generation_ended, completed };

    /// Maps a journal event-type name, or null when the type does not feed the
    /// profile. Shared by both readers so a renamed event fails one place.
    pub fn kindOf(event_type: []const u8) ?Kind {
        if (std.mem.eql(u8, event_type, "act_started")) return .started;
        if (std.mem.eql(u8, event_type, "llm_generation_ended")) return .generation_ended;
        if (std.mem.eql(u8, event_type, "act_completed")) return .completed;
        return null;
    }
};

/// Everything `list`/`detail` render about one session, read from the store.
///
/// `last_*` mirror the last line of the journal — `event_log` is ordered by
/// `rowid`, so "last" is "highest rowid", not "highest `ts_ms`": two events can
/// share a millisecond, and the journal's order is the insertion order.
pub const StoreSession = struct {
    alloc: std.mem.Allocator,
    /// `<pid>@<started_ms>` of the *most recent* session row for this PID. A
    /// recycled PID appends to the same journal file, so the newest row is the
    /// one the file's tail belongs to.
    session_uid: []const u8,
    total_events: i64 = 0,
    error_count: i64 = 0,
    last_act_id: ?i64 = null,
    last_ts: ?i64 = null,
    last_event: ?[]const u8 = null,
    last_error_http: ?i64 = null,
    last_error_name: ?[]const u8 = null,
    last_error_msg: ?[]const u8 = null,

    // Plan-methodology counters, the SQL equivalents of `scanJournalLines`.
    plan_phase_changed: i64 = 0,
    plan_step_verified: i64 = 0,
    plan_review_outcome: i64 = 0,
    skill_loaded: i64 = 0,
    post_compact_reinject: i64 = 0,

    pub fn deinit(self: *StoreSession) void {
        const a = self.alloc;
        a.free(self.session_uid);
        if (self.last_event) |s| a.free(s);
        if (self.last_error_name) |s| a.free(s);
        if (self.last_error_msg) |s| a.free(s);
    }
};

/// One rendered line of `detail`'s Recent Events tail.
pub const TailRow = struct {
    act_id: i64 = 0,
    event_type: []const u8,
    description: ?[]const u8 = null,
    http_code: ?i64 = null,
    server_error: ?[]const u8 = null,

    pub fn deinit(self: *TailRow, alloc: std.mem.Allocator) void {
        alloc.free(self.event_type);
        if (self.description) |s| alloc.free(s);
        if (self.server_error) |s| alloc.free(s);
    }
};

/// Opens the store for reading, or null when there is nothing to read.
///
/// The existence guard is not redundant with the open: `Db.open` passes
/// `SQLITE_OPEN_CREATE`, so a bare open would fabricate an empty `metrics.db` in
/// a fresh `MINI_HOME` and the caller would report "no session" instead of
/// falling back to the journal.
pub fn openStore(alloc: std.mem.Allocator, io: std.Io) ?db_mod.Db {
    if (!stats_mod.storeExists(alloc, io)) return null;
    const path = stats_mod.dbPath(alloc) catch return null;
    defer alloc.free(path);
    return schema_mod.openAndMigrate(path, alloc) catch null;
}

/// The PIDs the store knows, newest session first.
///
/// `list` used the journal *directory* as its index, which worked only while the
/// store was a shadow of it. Phase 3.1 makes the store authoritative, and Phase
/// 3.2 deletes journals after 14 days — at which point a directory listing stops
/// naming sessions that the store still holds in full. This query is that index
/// instead: one row per PID, positioned by its newest session, so a recycled PID
/// is listed once (at its latest run), exactly like the journal file it replaces.
///
/// PIDs whose only session was evicted by the session-granular retention of
/// decision 21 are still returned; `loadSession` reports them as null and the
/// caller falls back to the journal, which is the intent.
pub fn listPids(db: *db_mod.Db, alloc: std.mem.Allocator) ![]i32 {
    const Ctx = struct {
        pids: std.ArrayList(i32) = .empty,
        alloc: std.mem.Allocator,
        fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
            try ctx.pids.append(ctx.alloc, @intCast(r.int(0)));
        }
    };
    var ctx = Ctx{ .alloc = alloc };
    errdefer ctx.pids.deinit(alloc);
    try db.queryEach(
        "SELECT pid FROM session GROUP BY pid ORDER BY max(started_ms) DESC;",
        &.{},
        alloc,
        &ctx,
        Ctx.read,
    );
    return ctx.pids.toOwnedSlice(alloc);
}

/// Loads the newest session row for `pid`, or null when this PID was never
/// mirrored. Null is the signal to fall back to the JSONL scan.
///
/// PSEUDOCODE:
///   1. Pick the session row with the greatest `started_ms` for the PID.
///   2. Fill counts from `event_log` / `err` scoped to that `session_uid`.
///   3. Take the last event by `rowid`, plus the newest error detail.
pub fn loadSession(db: *db_mod.Db, alloc: std.mem.Allocator, pid: i32) !?StoreSession {
    const UidCtx = struct {
        uid: ?[]const u8 = null,
        alloc: std.mem.Allocator,
        fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
            ctx.uid = try r.textDupe(0);
        }
    };
    var uid_ctx = UidCtx{ .alloc = alloc };
    // No row means this PID was never mirrored, which is the caller's signal to
    // fall back to the JSONL scan rather than an error.
    const found = try db.queryRow(
        "SELECT session_uid FROM session WHERE pid = ? ORDER BY started_ms DESC LIMIT 1;",
        &.{.{ .int = pid }},
        alloc,
        &uid_ctx,
        UidCtx.read,
    );
    if (!found) return null;
    const uid = uid_ctx.uid orelse return null;

    var self = StoreSession{
        .alloc = alloc,
        .session_uid = uid,
    };
    errdefer self.deinit();

    {
        const Ctx = struct {
            v: [1]?i64 = .{null},
            fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
                ctx.v[0] = r.intOpt(0);
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(
            "SELECT count(*) FROM event_log WHERE session_uid = ?;",
            &.{.{ .text = self.session_uid }},
            alloc,
            &ctx,
            Ctx.read,
        );
        self.total_events = ctx.v[0] orelse 0;
    }

    // A session row whose stream is empty means the events were evicted, not
    // that the session did nothing: `logEvent` mirrors *every* event, so any
    // mirrored session has at least `session_started` in here. Reporting that as
    // a zeroed summary would render "0 events, no last event, no profile" for a
    // session that has a full journal on disk — a wrong answer shaped exactly
    // like a fact. Null instead, which is the caller's signal to read the
    // journal (Phase 3 decision 21: retention is session-granular, so absent is
    // always all-or-nothing).
    if (self.total_events == 0) {
        self.deinit();
        return null;
    }

    {
        // The JSONL scan counts a line as an error when `error_detail` is
        // non-null. `err` is the faithful equivalent for the *provider* shapes,
        // but the sink also records terminal `task_*` events there with a null
        // `error_detail` (`task_failed` carries no provider detail), and those
        // must not be counted: the journal does not count them either, because
        // their `error_detail` is null. Filtering on a non-null `event_type` is
        // not enough — the discriminator is the detail itself, which `err`
        // keeps as `error_name` / `http_code` / `server_error`.
        //
        // Concretely: a session that ends with `task_failed` has its *last*
        // `err` row be the null-detail terminal event, so an unfiltered "newest
        // err" lookup reported `http = null` for a session whose real provider
        // error was a 429 three rows earlier.
        const Ctx = struct {
            v: i64 = 0,
            fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
                ctx.v = r.intOpt(0) orelse 0;
            }
        };
        var ctx = Ctx{};
        _ = try db.queryRow(
            "SELECT count(*) FROM err WHERE session_uid = ? AND " ++ err_detail_present ++ ";",
            &.{.{ .text = self.session_uid }},
            alloc,
            &ctx,
            Ctx.read,
        );
        self.error_count = ctx.v;
    }

    {
        const Ctx = struct {
            act_id: ?i64 = null,
            ts_ms: ?i64 = null,
            event_type: ?[]const u8 = null,
            alloc: std.mem.Allocator,
            fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
                ctx.act_id = r.intOpt(0);
                ctx.ts_ms = r.intOpt(1);
                ctx.event_type = try r.textDupe(2);
            }
        };
        var ctx = Ctx{ .alloc = alloc };
        const has_last = try db.queryRow(
            "SELECT act_id, ts_ms, event_type FROM event_log WHERE session_uid = ? " ++
                "ORDER BY rowid DESC LIMIT 1;",
            &.{.{ .text = self.session_uid }},
            alloc,
            &ctx,
            Ctx.read,
        );
        if (has_last) {
            self.last_act_id = ctx.act_id;
            self.last_ts = ctx.ts_ms;
            self.last_event = ctx.event_type;
        }
    }

    {
        // Mirrors `extractRecentErrorDetails`: the *most recent* error line's
        // HTTP code, name and message, whichever event type it was.
        const Ctx = struct {
            http: ?i64 = null,
            name: ?[]const u8 = null,
            msg: ?[]const u8 = null,
            alloc: std.mem.Allocator,
            fn read(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
                ctx.http = r.intOpt(0);
                ctx.name = try r.textDupe(1);
                ctx.msg = try r.textDupe(2);
            }
        };
        var ctx = Ctx{ .alloc = alloc };
        const has_err = try db.queryRow(
            "SELECT http_code, error_name, server_error FROM err WHERE session_uid = ? AND " ++
                err_detail_present ++ " ORDER BY rowid DESC LIMIT 1;",
            &.{.{ .text = self.session_uid }},
            alloc,
            &ctx,
            Ctx.read,
        );
        if (has_err) {
            self.last_error_http = ctx.http;
            self.last_error_name = ctx.name;
            self.last_error_msg = ctx.msg;
        }
    }

    {
        const Ctx = struct {
            s: *StoreSession,
            fn each(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
                const ev = r.text(0);
                const n = r.int(1);
                if (std.mem.eql(u8, ev, "plan_phase_changed")) ctx.s.plan_phase_changed = n;
                if (std.mem.eql(u8, ev, "plan_step_verified")) ctx.s.plan_step_verified = n;
                if (std.mem.eql(u8, ev, "plan_review_outcome")) ctx.s.plan_review_outcome = n;
                if (std.mem.eql(u8, ev, "skill_loaded")) ctx.s.skill_loaded = n;
                if (std.mem.eql(u8, ev, "post_compact_reinject")) ctx.s.post_compact_reinject = n;
            }
        };
        var ctx = Ctx{ .s = &self };
        try db.queryEach(
            "SELECT event_type, count(*) FROM event_log WHERE session_uid = ? " ++
                "AND event_type IN ('plan_phase_changed','plan_step_verified','plan_review_outcome'," ++
                "'skill_loaded','post_compact_reinject') GROUP BY event_type;",
            &.{.{ .text = self.session_uid }},
            alloc,
            &ctx,
            Ctx.each,
        );
    }

    return self;
}

/// The last `limit` events of one session, oldest first.
///
/// PSEUDOCODE:
///   1. Narrow to the newest `limit` rows by `rowid` *first* (CTE), so the join
///      below runs over N rows instead of over the whole table. `rowid` is the
///      insertion order, i.e. the journal's order, which is what makes two
///      events sharing a millisecond render in the order they happened.
///   2. Left-join `err` on the event's own identity, so a rendered line can
///      carry `HTTP 429: <message>` without one query per line. The join is
///      `(ts_ms, event_type)` because that is what `err` records; a collision
///      costs a duplicated HTTP code on a debug line, not a wrong number.
///   3. Reverse in place; the renderer prints a tail, top to bottom.
pub fn loadTail(db: *db_mod.Db, alloc: std.mem.Allocator, session_uid: []const u8, limit: usize) ![]TailRow {
    var rows: std.ArrayListUnmanaged(TailRow) = .empty;
    errdefer {
        for (rows.items) |*r| r.deinit(alloc);
        rows.deinit(alloc);
    }

    const Ctx = struct {
        rows: *std.ArrayListUnmanaged(TailRow),
        alloc: std.mem.Allocator,
        fn each(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
            const ev = (try r.textDupe(1)) orelse return;
            errdefer ctx.alloc.free(ev);
            try ctx.rows.append(ctx.alloc, .{
                .act_id = r.intOpt(0) orelse 0,
                .event_type = ev,
                .description = try r.textDupe(2),
                .http_code = r.intOpt(3),
                .server_error = try r.textDupe(4),
            });
        }
    };
    var ctx = Ctx{ .rows = &rows, .alloc = alloc };

    var sql_buf: [1024]u8 = undefined;
    const sql = try std.fmt.bufPrint(&sql_buf,
        "WITH tail AS (" ++
            "  SELECT rowid AS rid, act_id, event_type, description, ts_ms " ++
            "  FROM event_log WHERE session_uid = ? ORDER BY rowid DESC LIMIT {d}" ++
            ") " ++
            "SELECT t.act_id, t.event_type, t.description, MAX(e.http_code), MAX(e.server_error) " ++
            "FROM tail t LEFT JOIN err e " ++
            "  ON e.session_uid = ? AND e.ts_ms = t.ts_ms AND e.event_type = t.event_type " ++
            "  AND (e.error_name IS NOT NULL OR e.http_code IS NOT NULL OR e.server_error IS NOT NULL) " ++
            "GROUP BY t.rid ORDER BY t.rid DESC;", .{limit});
    try db.queryEach(sql, &.{ .{ .text = session_uid }, .{ .text = session_uid } }, alloc, &ctx, Ctx.each);

    std.mem.reverse(TailRow, rows.items);
    return rows.toOwnedSlice(alloc);
}

/// Profile inputs for one session, in insertion order.
///
/// The filter on event type is in the SQL rather than in the caller so a session
/// with 10,000 `agent_decision` rows still costs one index range scan.
pub fn loadProfileRows(db: *db_mod.Db, alloc: std.mem.Allocator, session_uid: []const u8) ![]ActEventRow {
    var rows: std.ArrayListUnmanaged(ActEventRow) = .empty;
    errdefer rows.deinit(alloc);

    const Ctx = struct {
        rows: *std.ArrayListUnmanaged(ActEventRow),
        alloc: std.mem.Allocator,
        fn each(ctx: *@This(), r: *db_mod.RowReader) anyerror!void {
            const kind = ActEventRow.kindOf(r.text(2)) orelse return;
            const act_id = r.intOpt(0) orelse return;
            if (act_id < 0) return;
            try ctx.rows.append(ctx.alloc, .{
                .kind = kind,
                .act_id = @intCast(act_id),
                .ts_ms = r.intOpt(1) orelse 0,
                // `response_validity` and `recovery_class` are compared in SQL:
                // the profile only ever asks two boolean questions about them.
                .thinking_only = (r.intOpt(3) orelse 0) != 0 or (r.intOpt(4) orelse 0) != 0,
                .attempt = if (r.intOpt(5)) |a| @intCast(a) else null,
            });
        }
    };
    var ctx = Ctx{ .rows = &rows, .alloc = alloc };
    var sql_buf: [768]u8 = undefined;
    const sql = try std.fmt.bufPrint(&sql_buf,
        "SELECT act_id, ts_ms, event_type, " ++
            "       CASE WHEN response_validity = 'thinking_only' THEN 1 ELSE 0 END, " ++
            "       CASE WHEN recovery_class = 'thinking_loop' THEN 1 ELSE 0 END, " ++
            "       attempt " ++
            "FROM event_log WHERE session_uid = ? AND event_type IN ({s}) ORDER BY rowid;",
        .{profile_event_types});
    try db.queryEach(sql, &.{.{ .text = session_uid }}, alloc, &ctx, Ctx.each);
    return rows.toOwnedSlice(alloc);
}
