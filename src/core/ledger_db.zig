//! ledger_db.zig — SQLite-backed observation ledger (PoC for RFC 003).
//!
//! Minimal proof-of-concept: open a per-PID ledger DB, create a schema, insert
//! acts, and query them back. Validates that libsqlite3 links cleanly under
//! Zig 0.16 before committing to a full JSONL -> SQLite migration.
//!
//! Schema (PoC subset of RFC 003): sessions -> turns -> acts -> tool_calls.

const std = @import("std");
const utils = @import("utils.zig");

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

const Allocator = std.mem.Allocator;

/// Owned act row returned by queryActsByTurn.
pub const ActRow = struct {
    act_id: i64,
    turn_id: i64,
    stop_reason: ?[]u8,
    context_tokens: ?i64,
};

/// Owned tool_call row returned by queryToolCallsByAct / searchObs.
pub const ToolCallRow = struct {
    obs_id: []u8,
    act_id: i64,
    turn_id: i64,
    tool_name: []u8,
    summary: []u8,
    is_error: bool,
    full_path: ?[]u8,
};

/// Owned turn row returned by queryTurns.
pub const TurnRow = struct {
    turn_id: i64,
    session_id: []u8,
    user_prompt: ?[]u8,
};

pub const Ledger = struct {
    db: ?*c.sqlite3 = null,
    alloc: Allocator,
    fts_available: bool = true,

    /// Open (or create) the ledger DB at ~/.mini/sessions/<sid>/ledger_<pid>.db.
    pub fn open(alloc: Allocator, io: std.Io, session_id: []const u8, pid: i32) !Ledger {
        const path = try std.fmt.allocPrint(alloc, "{s}/ledger_{d}.db", .{ session_id, pid });
        _ = io;

        var db: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open(path.ptr, &db);
        alloc.free(path); // sqlite copies the path; safe to free now
        if (rc != c.SQLITE_OK) {
            return error.SqliteOpenFailed;
        }
        return .{ .db = db, .alloc = alloc };
    }

    pub fn initSchema(self: *Ledger) !void {
        try self.exec(
            "CREATE TABLE IF NOT EXISTS sessions (session_id TEXT PRIMARY KEY, pid INTEGER, mode TEXT, started_at INTEGER NOT NULL);"
        );
        try self.exec(
            "CREATE TABLE IF NOT EXISTS turns (turn_id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, user_prompt TEXT, started_at INTEGER NOT NULL);"
        );
        try self.exec(
            "CREATE TABLE IF NOT EXISTS acts (act_id INTEGER PRIMARY KEY, turn_id INTEGER NOT NULL, stop_reason TEXT, context_tokens INTEGER, created_at INTEGER NOT NULL);"
        );
        try self.exec(
            "CREATE TABLE IF NOT EXISTS tool_calls (obs_id TEXT PRIMARY KEY, act_id INTEGER NOT NULL, turn_id INTEGER NOT NULL, session_id TEXT, tool_name TEXT NOT NULL, tool_use_id TEXT, args TEXT, summary TEXT NOT NULL, full_path TEXT, is_error INTEGER DEFAULT 0, created_at INTEGER NOT NULL);"
        );
        try self.exec("CREATE INDEX IF NOT EXISTS idx_tc_act ON tool_calls(act_id);");
        // FTS5 virtual table for full-text search over summary+args (fallback to LIKE if unavailable).
        const fts_rc = self.execAllowFail("CREATE VIRTUAL TABLE IF NOT EXISTS obs_fts USING fts5(obs_id UNINDEXED, body);");
        if (!fts_rc) {
            // FTS5 unavailable — searchObs will fall back to LIKE.
            self.fts_available = false;
        } else {
            // Keep obs_fts in sync with tool_calls.
            try self.exec(
                "CREATE TRIGGER IF NOT EXISTS tc_ai AFTER INSERT ON tool_calls BEGIN INSERT INTO obs_fts(obs_id, body) VALUES (new.obs_id, new.summary || ' ' || COALESCE(new.args,'')); END;"
            );
        }
    }

    /// exec that returns false (instead of error) when the statement fails.
    fn execAllowFail(self: *Ledger, sql: []const u8) bool {
        var errmsg: [*c]u8 = null;
        const rc = c.sqlite3_exec(self.db, sql.ptr, null, null, &errmsg);
        if (errmsg != null) c.sqlite3_free(errmsg);
        return rc == c.SQLITE_OK;
    }

    fn exec(self: *Ledger, sql: []const u8) !void {
        // PSEUDOCODE: sqlite3_exec; on non-OK, surface errmsg then fail.
        var errmsg: [*c]u8 = null;
        const rc = c.sqlite3_exec(self.db, sql.ptr, null, null, &errmsg);
        if (errmsg != null) c.sqlite3_free(errmsg);
        if (rc != c.SQLITE_OK) return error.SqliteExecFailed;
    }

    /// Insert (or replace) the sessions row (idempotent per session_id).
    pub fn upsertSession(self: *Ledger, session_id: []const u8, pid: i64, mode: []const u8) !void {
        const sql = "INSERT OR IGNORE INTO sessions (session_id, pid, mode, started_at) VALUES (?1,?2,?3,?4);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text(stmt, 1, session_id.ptr, @intCast(session_id.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_bind_int64(stmt, 2, pid);
        _ = c.sqlite3_bind_text(stmt, 3, mode.ptr, @intCast(mode.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_bind_int64(stmt, 4, utils.milliTimestamp());
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    /// Insert (or replace) a turn row (idempotent per (session_id, turn_id)).
    pub fn insertTurn(self: *Ledger, turn_id: i64, session_id: []const u8, user_prompt: ?[]const u8) !void {
        const sql = "INSERT OR REPLACE INTO turns (turn_id, session_id, user_prompt, started_at) VALUES (?1,?2,?3,?4);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, turn_id);
        _ = c.sqlite3_bind_text(stmt, 2, session_id.ptr, @intCast(session_id.len), c.SQLITE_TRANSIENT);
        if (user_prompt) |s| { _ = c.sqlite3_bind_text(stmt, 3, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 3); }
        _ = c.sqlite3_bind_int64(stmt, 4, utils.milliTimestamp());
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    /// Insert (or replace) an act row. created_at defaults to now if 0.
    pub fn insertAct(self: *Ledger, act_id: i64, turn_id: i64, stop_reason: ?[]const u8, ctx_tokens: ?i64) !void {
        const sql = "INSERT OR REPLACE INTO acts (act_id, turn_id, stop_reason, context_tokens, created_at) VALUES (?1, ?2, ?3, ?4, ?5);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_bind_int64(stmt, 1, act_id);
        _ = c.sqlite3_bind_int64(stmt, 2, turn_id);
        if (stop_reason) |s| { _ = c.sqlite3_bind_text(stmt, 3, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 3); }
        if (ctx_tokens) |t| { _ = c.sqlite3_bind_int64(stmt, 4, t); } else { _ = c.sqlite3_bind_null(stmt, 4); }
        _ = c.sqlite3_bind_int64(stmt, 5, utils.milliTimestamp());

        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    /// Query all acts for a turn, ordered by act_id.
    pub fn queryActsByTurn(self: *Ledger, turn_id: i64) ![]ActRow {
        const sql = "SELECT act_id, turn_id, stop_reason, context_tokens FROM acts WHERE turn_id = ?1 ORDER BY act_id;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, turn_id);

        var rows = std.ArrayListUnmanaged(ActRow).empty;
        errdefer rows.deinit(self.alloc);
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const act_id = c.sqlite3_column_int64(stmt, 0);
            const t_id = c.sqlite3_column_int64(stmt, 1);
            const sr = if (c.sqlite3_column_type(stmt, 2) != c.SQLITE_NULL)
                blk: {
                    const p = c.sqlite3_column_text(stmt, 2);
                    const n = c.sqlite3_column_bytes(stmt, 2);
                    break :blk try self.alloc.dupe(u8, p[0..@intCast(n)]);
                }
            else
                null;
            const ctx = if (c.sqlite3_column_type(stmt, 3) != c.SQLITE_NULL) c.sqlite3_column_int64(stmt, 3) else null;
            rows.append(self.alloc, .{ .act_id = act_id, .turn_id = t_id, .stop_reason = sr, .context_tokens = ctx }) catch break;
        }
        return rows.toOwnedSlice(self.alloc);
    }

    /// Insert a tool_call row. Triggers obs_fts sync (if FTS5 available).
    pub fn insertToolCall(self: *Ledger, tc: ToolCallInsert) !void {
        const sql = "INSERT OR REPLACE INTO tool_calls (obs_id, act_id, turn_id, session_id, tool_name, tool_use_id, args, summary, full_path, is_error, created_at) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11);";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);

        _ = c.sqlite3_bind_text(stmt, 1, tc.obs_id.ptr, @intCast(tc.obs_id.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_bind_int64(stmt, 2, tc.act_id);
        _ = c.sqlite3_bind_int64(stmt, 3, tc.turn_id);
        if (tc.session_id) |s| { _ = c.sqlite3_bind_text(stmt, 4, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 4); }
        _ = c.sqlite3_bind_text(stmt, 5, tc.tool_name.ptr, @intCast(tc.tool_name.len), c.SQLITE_TRANSIENT);
        if (tc.tool_use_id) |s| { _ = c.sqlite3_bind_text(stmt, 6, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 6); }
        if (tc.args) |s| { _ = c.sqlite3_bind_text(stmt, 7, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 7); }
        _ = c.sqlite3_bind_text(stmt, 8, tc.summary.ptr, @intCast(tc.summary.len), c.SQLITE_TRANSIENT);
        if (tc.full_path) |s| { _ = c.sqlite3_bind_text(stmt, 9, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT); } else { _ = c.sqlite3_bind_null(stmt, 9); }
        _ = c.sqlite3_bind_int64(stmt, 10, if (tc.is_error) 1 else 0);
        _ = c.sqlite3_bind_int64(stmt, 11, utils.milliTimestamp());

        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SqliteStepFailed;
    }

    /// Query all turns for a session, ordered by turn_id.
    pub fn queryTurns(self: *Ledger, session_id: []const u8) ![]TurnRow {
        const sql = "SELECT turn_id, session_id, user_prompt FROM turns WHERE session_id = ?1 ORDER BY turn_id;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_text(stmt, 1, session_id.ptr, @intCast(session_id.len), c.SQLITE_TRANSIENT);

        var rows = std.ArrayListUnmanaged(TurnRow).empty;
        errdefer rows.deinit(self.alloc);
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            const turn_id = c.sqlite3_column_int64(stmt, 0);
            const sid = try self.dupColText(stmt, 1);
            const up = if (c.sqlite3_column_type(stmt, 2) != c.SQLITE_NULL) try self.dupColText(stmt, 2) else null;
            rows.append(self.alloc, .{ .turn_id = turn_id, .session_id = sid, .user_prompt = up }) catch break;
        }
        return rows.toOwnedSlice(self.alloc);
    }

    /// Query all tool_calls for an act, ordered by obs_id (chronological).
    pub fn queryToolCallsByAct(self: *Ledger, act_id: i64) ![]ToolCallRow {
        const sql = "SELECT obs_id, act_id, turn_id, tool_name, summary, is_error, full_path FROM tool_calls WHERE act_id = ?1 ORDER BY obs_id;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        _ = c.sqlite3_bind_int64(stmt, 1, act_id);

        var rows = std.ArrayListUnmanaged(ToolCallRow).empty;
        errdefer rows.deinit(self.alloc);
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            rows.append(self.alloc, try self.readToolCallRow(stmt)) catch break;
        }
        return rows.toOwnedSlice(self.alloc);
    }

    /// Full-text search over tool_call summaries (FTS5); falls back to LIKE when
    /// FTS5 is unavailable. Returns top `limit` rows ordered by relevance/obs_id.
    pub fn searchObs(self: *Ledger, query: []const u8, limit: usize) ![]ToolCallRow {
        var rows = std.ArrayListUnmanaged(ToolCallRow).empty;
        errdefer rows.deinit(self.alloc);

        if (self.fts_available and query.len > 0) {
            const sql = "SELECT tc.obs_id, tc.act_id, tc.turn_id, tc.tool_name, tc.summary, tc.is_error, tc.full_path FROM obs_fts f JOIN tool_calls tc ON tc.obs_id = f.obs_id WHERE obs_fts MATCH ?1 ORDER BY rank LIMIT ?2;";
            var stmt: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) == c.SQLITE_OK) {
                defer _ = c.sqlite3_finalize(stmt);
                _ = c.sqlite3_bind_text(stmt, 1, query.ptr, @intCast(query.len), c.SQLITE_TRANSIENT);
                _ = c.sqlite3_bind_int64(stmt, 2, @intCast(limit));
                while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                    rows.append(self.alloc, try self.readToolCallRow(stmt)) catch break;
                }
                return rows.toOwnedSlice(self.alloc);
            }
            // prepare failed → fall through to LIKE
        }
        // LIKE fallback: match any token substring on summary/args.
        const sql = "SELECT obs_id, act_id, turn_id, tool_name, summary, is_error, full_path FROM tool_calls WHERE summary LIKE ?1 OR COALESCE(args,'') LIKE ?1 ORDER BY obs_id LIMIT ?2;";
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return error.SqlitePrepareFailed;
        defer _ = c.sqlite3_finalize(stmt);
        const like = try std.fmt.allocPrint(self.alloc, "%{s}%", .{query});
        defer self.alloc.free(like);
        _ = c.sqlite3_bind_text(stmt, 1, like.ptr, @intCast(like.len), c.SQLITE_TRANSIENT);
        _ = c.sqlite3_bind_int64(stmt, 2, @intCast(limit));
        while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
            rows.append(self.alloc, try self.readToolCallRow(stmt)) catch break;
        }
        return rows.toOwnedSlice(self.alloc);
    }

    /// Read a tool_calls row from a prepared statement (columns in canonical order).
    fn readToolCallRow(self: *Ledger, stmt: ?*c.sqlite3_stmt) !ToolCallRow {
        const obs_id = try self.dupColText(stmt, 0);
        const act_id = c.sqlite3_column_int64(stmt, 1);
        const turn_id = c.sqlite3_column_int64(stmt, 2);
        const tool_name = try self.dupColText(stmt, 3);
        const summary = try self.dupColText(stmt, 4);
        const is_error = c.sqlite3_column_int64(stmt, 5) != 0;
        const full_path = if (c.sqlite3_column_type(stmt, 6) != c.SQLITE_NULL) try self.dupColText(stmt, 6) else null;
        return .{ .obs_id = obs_id, .act_id = act_id, .turn_id = turn_id, .tool_name = tool_name, .summary = summary, .is_error = is_error, .full_path = full_path };
    }

    fn dupColText(self: *Ledger, stmt: ?*c.sqlite3_stmt, col: u32) ![]u8 {
        const p = c.sqlite3_column_text(stmt, @intCast(col));
        const n = c.sqlite3_column_bytes(stmt, @intCast(col));
        return self.alloc.dupe(u8, p[0..@intCast(n)]);
    }

    pub fn close(self: *Ledger) void {
        if (self.db) |db| {
            _ = c.sqlite3_close(db);
            self.db = null;
        }
    }
};

/// Input for insertToolCall (borrowed slices; copied into SQLite).
pub const ToolCallInsert = struct {
    obs_id: []const u8,
    act_id: i64,
    turn_id: i64,
    session_id: ?[]const u8 = null,
    tool_name: []const u8,
    tool_use_id: ?[]const u8 = null,
    args: ?[]const u8 = null,
    summary: []const u8,
    full_path: ?[]const u8 = null,
    is_error: bool = false,
};

// --- PoC test ---

fn writeLedgerDb(io: std.Io, dir: []const u8) !void {
    _ = io;
    _ = dir;
}

test "ledger_db PoC: schema + insert + query acts" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Run the DB inside the tmp dir; open() uses a relative path resolved from cwd.
    // Instead, build an absolute path under the tmp dir.
    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);

    // Create sessions/<sid> dir under tmp and chdir-free: use absolute path directly.
    // For PoC simplicity, open with a path inside the tmp dir via a tiny helper.
    var ledger = try Ledger.open(alloc, io, home_path, 1234);
    defer ledger.close();
    try ledger.initSchema();

    try ledger.insertAct(1, 1, "natural_end", 1000);
    try ledger.insertAct(2, 1, "natural_end", 2000);
    try ledger.insertAct(3, 2, "max_tokens", 3000);

    const acts = try ledger.queryActsByTurn(1);
    defer {
        for (acts) |r| alloc.free(r.stop_reason.?);
        alloc.free(acts);
    }
    try std.testing.expect(acts.len == 2);
    try std.testing.expect(acts[0].act_id == 1);
    try std.testing.expectEqualStrings("natural_end", acts[0].stop_reason.?);
    try std.testing.expect(acts[1].context_tokens.? == 2000);
}

test "ledger_db PoC: empty turn returns empty" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);

    var ledger = try Ledger.open(alloc, io, home_path, 99);
    defer ledger.close();
    try ledger.initSchema();

    const acts = try ledger.queryActsByTurn(42);
    defer alloc.free(acts);
    try std.testing.expect(acts.len == 0);
}
test "ledger_db PoC: tool_calls + FTS5 search" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);

    var ledger = try Ledger.open(alloc, io, home_path, 7);
    defer ledger.close();
    try ledger.initSchema();

    // Seed an act + 3 tool_calls.
    try ledger.insertAct(1, 1, "natural_end", 1000);
    try ledger.insertToolCall(.{
        .obs_id = "obs_001_001_01",
        .act_id = 1, .turn_id = 1,
        .tool_name = "bash",
        .args = "{\"command\":\"zig build test\"}",
        .summary = "13/13 tests passed, exit 0",
    });
    try ledger.insertToolCall(.{
        .obs_id = "obs_001_001_02",
        .act_id = 1, .turn_id = 1,
        .tool_name = "file_read",
        .args = "{\"path\":\"src/main.zig\"}",
        .summary = "read 300 lines of source",
    });
    try ledger.insertToolCall(.{
        .obs_id = "obs_001_002_01",
        .act_id = 1, .turn_id = 1,
        .tool_name = "bash",
        .args = "{\"command\":\"git push\"}",
        .summary = "pushed to origin/main, success",
    });

    // queryToolCallsByAct: 3 rows, ordered by obs_id.
    const by_act = try ledger.queryToolCallsByAct(1);
    defer {
        for (by_act) |r| { alloc.free(r.obs_id); alloc.free(r.tool_name); alloc.free(r.summary); if (r.full_path) |p| alloc.free(p); }
        alloc.free(by_act);
    }
    try std.testing.expect(by_act.len == 3);
    try std.testing.expectEqualStrings("obs_001_001_01", by_act[0].obs_id);
    try std.testing.expectEqualStrings("bash", by_act[0].tool_name);

    // searchObs: "tests passed" should match the zig build summary.
    const hits = try ledger.searchObs("tests passed", 10);
    defer {
        for (hits) |r| { alloc.free(r.obs_id); alloc.free(r.tool_name); alloc.free(r.summary); if (r.full_path) |p| alloc.free(p); }
        alloc.free(hits);
    }
    try std.testing.expect(hits.len >= 1);
    try std.testing.expectEqualStrings("obs_001_001_01", hits[0].obs_id);

    // searchObs: "git push" matches the third tool_call.
    const hits2 = try ledger.searchObs("push", 10);
    defer {
        for (hits2) |r| { alloc.free(r.obs_id); alloc.free(r.tool_name); alloc.free(r.summary); if (r.full_path) |p| alloc.free(p); }
        alloc.free(hits2);
    }
    try std.testing.expect(hits2.len >= 1);
    try std.testing.expectEqualStrings("obs_001_002_01", hits2[0].obs_id);
}

test "ledger_db PoC: LIKE fallback when query empty" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(home_path);

    var ledger = try Ledger.open(alloc, io, home_path, 8);
    defer ledger.close();
    try ledger.initSchema();
    try ledger.insertAct(1, 1, "natural_end", 0);
    try ledger.insertToolCall(.{ .obs_id = "o1", .act_id = 1, .turn_id = 1, .tool_name = "bash", .summary = "hello world" });

    // Empty query → LIKE '%%' matches all.
    const all = try ledger.searchObs("", 10);
    defer {
        for (all) |r| { alloc.free(r.obs_id); alloc.free(r.tool_name); alloc.free(r.summary); if (r.full_path) |p| alloc.free(p); }
        alloc.free(all);
    }
    try std.testing.expect(all.len == 1);
    try std.testing.expectEqualStrings("o1", all[0].obs_id);
}
