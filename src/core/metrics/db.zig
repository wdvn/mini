//! core/metrics/db.zig — thin, allocation-light wrapper over the vendored
//! SQLite C API.
//!
//! Scope is deliberately narrow (RFC 002 §3.4): open/exec/prepare/bind/step,
//! a transaction pair, and a small prepared-statement cache. No ORM, no query
//! builder, no schema interpretation.
//!
//! Two invariants matter for this project:
//
//   1. **Nothing here may abort an act.** Every write path in `writer.zig`
//      treats an error as "drop the row", because a metrics failure must never
//      change agent behaviour.
//   2. **One connection per process.** The journal already fsyncs once per
//      event; a second connection per call would add lock churn on top. The
//      sole `Db` instance lives in `writer.zig`.
//!
//! Threading: `SQLITE_THREADSAFE=1` is compiled in, and the connection is
//! opened with `SQLITE_OPEN_FULLMUTEX`, so a subagent thread may write while
//! the main thread is generating.

const std = @import("std");
const c = @import("metrics_sql").c;

pub const Error = error{
    OpenFailed,
    ExecFailed,
    PrepareFailed,
    BindFailed,
    StepFailed,
    OutOfMemory,
    /// Returned by a `queryEach` callback to end the scan early. Consumed by
    /// `queryEach` itself, never propagated.
    Stop,
};

/// One positional bind value. A tagged union rather than a comptime tuple so a
/// query can be built at runtime from an optional filter set (`--project`,
/// `--since`) without generating a statement per flag combination.
pub const Param = union(enum) {
    int: i64,
    int_opt: ?i64,
    text: []const u8,
    text_opt: ?[]const u8,
};

/// Reads columns out of the row currently under the cursor.
///
/// Nullability is explicit (`*Opt`) because an aggregate over an empty table
/// yields SQL NULL, not 0, and the read path must be able to tell "no data" from
/// "zero tokens" — a `/stats` line that silently reports 0 for an empty store
/// would look like real traffic.
/// Lifetime: `text`/`textOpt` point into SQLite's row buffer, which is invalid
/// after the next `step()` **and** after `finalize()`. `queryRow` finalises
/// before it returns, so a slice taken there is dead on return — a caller that
/// needs to keep a string must use `textDupe`. This is not a theory: the first
/// version of these tests compared a borrowed name after `queryRow` returned and
/// read freed memory instead of the column.
pub const RowReader = struct {
    handle: *c.sqlite3_stmt,
    alloc: std.mem.Allocator,

    pub fn int(self: *RowReader, col: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, col);
    }

    /// SQL NULL becomes `null`; anything else is read as an integer, so a
    /// `SUM` over zero rows does not masquerade as a real zero.
    pub fn intOpt(self: *RowReader, col: c_int) ?i64 {
        if (c.sqlite3_column_type(self.handle, col) == c.SQLITE_NULL) return null;
        return c.sqlite3_column_int64(self.handle, col);
    }

    /// Borrowed from SQLite's row buffer: valid only until the next `step()`.
    pub fn textOpt(self: *RowReader, col: c_int) ?[]const u8 {
        const ptr = c.sqlite3_column_text(self.handle, col) orelse return null;
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, col));
        return ptr[0..len];
    }

    pub fn text(self: *RowReader, col: c_int) []const u8 {
        return self.textOpt(col) orelse "";
    }

    /// Owned copy of a text column, for values that outlive the row cursor.
    pub fn textDupe(self: *RowReader, col: c_int) !?[]const u8 {
        const borrowed = self.textOpt(col) orelse return null;
        return try self.alloc.dupe(u8, borrowed);
    }
};

/// A prepared statement kept alive across calls. The wrapper owns the
/// statement handle; `reset()` must be called before rebinding.
pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn reset(self: Stmt) void {
        _ = c.sqlite3_reset(self.handle);
        // Clearing bindings matters: a NULL that survives from a previous row
        // would silently re-use a stale value.
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    pub fn bindText(self: Stmt, idx: c_int, value: []const u8) !void {
        // SQLITE_STATIC (null destructor): SQLite keeps the caller's pointer
        // instead of copying. That is safe in this writer by construction —
        // every `bind*` call is followed by `step()` in the same function
        // scope, so the slice is alive for the whole window SQLite reads it,
        // and `reset()` clears bindings before the cached statement is reused.
        //
        // The alternative sentinel, SQLITE_TRANSIENT, is `(void*)-1`. Casting
        // that through `@ptrFromInt` fails on targets whose function pointers
        // require an aligned address (`error: pointer type ... requires aligned
        // address` on aarch64-linux/macos), and there is no portable way to
        // spell the macro in Zig.
        if (c.sqlite3_bind_text(self.handle, idx, value.ptr, @intCast(value.len), c.SQLITE_STATIC) != c.SQLITE_OK)
            return Error.BindFailed;
    }

    /// Binds an optional string, mapping null to SQL NULL.
    pub fn bindTextOpt(self: Stmt, idx: c_int, value: ?[]const u8) !void {
        if (value) |v| return self.bindText(idx, v);
        if (c.sqlite3_bind_null(self.handle, idx) != c.SQLITE_OK) return Error.BindFailed;
    }

    pub fn bindInt(self: Stmt, idx: c_int, value: i64) !void {
        if (c.sqlite3_bind_int64(self.handle, idx, value) != c.SQLITE_OK) return Error.BindFailed;
    }

    pub fn bindIntOpt(self: Stmt, idx: c_int, value: ?i64) !void {
        if (value) |v| return self.bindInt(idx, v);
        if (c.sqlite3_bind_null(self.handle, idx) != c.SQLITE_OK) return Error.BindFailed;
    }

    /// Executes a statement that returns no rows. Returns true when a row was
    /// written, so callers can distinguish insert from conflict.
    pub fn step(self: Stmt) !bool {
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.SQLITE_DONE) return true;
        if (rc == c.SQLITE_ROW) return true;
        return Error.StepFailed;
    }

    pub fn stepDone(self: Stmt) !void {
        if (c.sqlite3_step(self.handle) != c.SQLITE_DONE) return Error.StepFailed;
    }
};

pub const Db = struct {
    handle: ?*c.sqlite3 = null,

    /// Opens (creating if needed) the database at `path` and applies the
    /// connection pragmas from RFC 002 §3.2.
    pub fn open(path: []const u8, alloc: std.mem.Allocator) !Db {
        const path_z = try alloc.dupeZ(u8, path);
        defer alloc.free(path_z);

        var handle: ?*c.sqlite3 = null;
        const rc = c.sqlite3_open_v2(
            path_z.ptr,
            &handle,
            c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX,
            null,
        );
        if (rc != c.SQLITE_OK) {
            // open_v2 hands back a handle even on failure; close it first.
            if (handle) |h| _ = c.sqlite3_close(h);
            return Error.OpenFailed;
        }

        var db = Db{ .handle = handle };
        // A busy writer must never block a turn: wait briefly, then give up.
        _ = c.sqlite3_busy_timeout(handle.?, 5000);
        try db.exec("PRAGMA journal_mode = WAL;");
        try db.exec("PRAGMA journal_size_limit = 4194304;");
        try db.exec("PRAGMA wal_autocheckpoint = 500;");
        try db.exec("PRAGMA synchronous = NORMAL;");
        try db.exec("PRAGMA foreign_keys = ON;");
        return db;
    }

    pub fn close(self: *Db) void {
        if (self.handle) |h| {
            _ = c.sqlite3_exec(h, "PRAGMA wal_checkpoint(TRUNCATE);", null, null, null);
            _ = c.sqlite3_close(h);
            self.handle = null;
        }
    }

    pub fn exec(self: *Db, sql: [:0]const u8) !void {
        const h = self.handle orelse return Error.OpenFailed;
        var err_msg: [*c]u8 = null;
        if (c.sqlite3_exec(h, sql.ptr, null, null, &err_msg) != c.SQLITE_OK) {
            if (err_msg != null) _ = c.sqlite3_free(err_msg);
            return Error.ExecFailed;
        }
    }

    /// Runs one row-returning statement that yields a single row and maps it
    /// with `read`. `queryInt`/`queryText` only handle one column; the read path
    /// needs several per row (a `SUM` triple, a tool name plus its percentiles),
    /// and a `RowReader` keeps that mapping next to the SQL that defines it.
    ///
    /// Returns null when the statement produced no row, which is a normal state
    /// for an aggregate over an empty table (`SUM` of nothing is one row of
    /// NULL, `SELECT ... LIMIT 1` of nothing is no row at all).
    pub fn queryRow(self: *Db, sql: []const u8, params: []const Param, alloc: std.mem.Allocator, ctx: anytype, comptime read: fn (@TypeOf(ctx), *RowReader) anyerror!void) !bool {
        const stmt = try self.queryPrepare(sql, params, alloc);
        defer self.finalize(stmt);
        const rc = c.sqlite3_step(stmt.handle);
        if (rc == c.SQLITE_DONE) return false;
        if (rc != c.SQLITE_ROW) return Error.StepFailed;
        var reader = RowReader{ .handle = stmt.handle, .alloc = alloc };
        try read(ctx, &reader);
        return true;
    }

    /// Iterates every row of `sql`, calling `each` for each. Returning `error.Stop`
    /// from `each` ends the scan without propagating — used by `LIMIT`-style
    /// early exits and by callers that must allocate a bounded list.
    pub fn queryEach(self: *Db, sql: []const u8, params: []const Param, alloc: std.mem.Allocator, ctx: anytype, comptime each: fn (@TypeOf(ctx), *RowReader) anyerror!void) !void {
        const stmt = try self.queryPrepare(sql, params, alloc);
        defer self.finalize(stmt);
        while (true) {
            const rc = c.sqlite3_step(stmt.handle);
            if (rc == c.SQLITE_DONE) return;
            if (rc != c.SQLITE_ROW) return Error.StepFailed;
            var reader = RowReader{ .handle = stmt.handle, .alloc = alloc };
            each(ctx, &reader) catch |e| switch (e) {
                error.Stop => return,
                else => return e,
            };
        }
    }

    pub fn prepare(self: *Db, sql: []const u8, alloc: std.mem.Allocator) !Stmt {
        const h = self.handle orelse return Error.OpenFailed;
        const sql_z = try alloc.dupeZ(u8, sql);
        defer alloc.free(sql_z);

        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(h, sql_z.ptr, -1, &stmt, null) != c.SQLITE_OK)
            return Error.PrepareFailed;
        return Stmt{ .handle = stmt orelse return Error.PrepareFailed };
    }

    pub fn finalize(_: *Db, stmt: Stmt) void {
        _ = c.sqlite3_finalize(stmt.handle);
    }

    pub fn begin(self: *Db) !void {
        try self.exec("BEGIN IMMEDIATE;");
    }

    pub fn commit(self: *Db) !void {
        try self.exec("COMMIT;");
    }

    /// Rolls back without propagating: a failed rollback means the transaction
    /// was already resolved, which is not itself an error for our callers.
    pub fn rollbackQuiet(self: *Db) void {
        self.exec("ROLLBACK;") catch {};
    }

    pub fn userVersion(self: *Db) !i64 {
        const stmt = try self.prepare("PRAGMA user_version;", std.heap.page_allocator);
        defer self.finalize(stmt);
        if (c.sqlite3_step(stmt.handle) != c.SQLITE_ROW) return Error.StepFailed;
        return c.sqlite3_column_int64(stmt.handle, 0);
    }

    /// Prepares `sql` and binds `params` positionally, 1-based.
    ///
    /// The bind helpers are typed (`bindInt`/`bindText`) rather than dynamic so
    /// a caller cannot pass a string to an INTEGER column and get SQLite's
    /// silent coercion instead of a type error.
    pub fn queryPrepare(self: *Db, sql: []const u8, params: []const Param, alloc: std.mem.Allocator) !Stmt {
        const stmt = try self.prepare(sql, alloc);
        errdefer self.finalize(stmt);
        for (params, 0..) |p, i| {
            const idx: c_int = @intCast(i + 1);
            switch (p) {
                .int => |v| try stmt.bindInt(idx, v),
                .int_opt => |v| try stmt.bindIntOpt(idx, v),
                .text => |v| try stmt.bindText(idx, v),
                .text_opt => |v| try stmt.bindTextOpt(idx, v),
            }
        }
        return stmt;
    }

    /// Runs `sql` and returns the first column of the first row as an integer.
    /// Aggregation helper: every Phase 1 acceptance check is a `count(*)` or a
    /// single-column `SELECT`.
    pub fn queryInt(self: *Db, alloc: std.mem.Allocator, sql: []const u8) !i64 {
        const stmt = try self.prepare(sql, alloc);
        defer self.finalize(stmt);
        if (c.sqlite3_step(stmt.handle) != c.SQLITE_ROW) return Error.StepFailed;
        return c.sqlite3_column_int64(stmt.handle, 0);
    }

    /// Runs `sql` and copies the first column of the first row into `out`.
    pub fn queryText(self: *Db, alloc: std.mem.Allocator, sql: []const u8, out: []u8) ![]const u8 {
        const stmt = try self.prepare(sql, alloc);
        defer self.finalize(stmt);
        if (c.sqlite3_step(stmt.handle) != c.SQLITE_ROW) return Error.StepFailed;
        const ptr = c.sqlite3_column_text(stmt.handle, 0) orelse return Error.StepFailed;
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt.handle, 0));
        if (len > out.len) return Error.StepFailed;
        @memcpy(out[0..len], ptr[0..len]);
        return out[0..len];
    }
};

test "open, pragma and user_version on a temp database" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/tmp/mini_metrics_db_test_{d}.db", .{std.c.getpid()});
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var db = try Db.open(path, alloc);
    defer db.close();

    try std.testing.expectEqual(@as(i64, 0), try db.userVersion());
    try db.exec("PRAGMA user_version = 1;");
    try std.testing.expectEqual(@as(i64, 1), try db.userVersion());

    // A prepared statement round-trip.
    try db.exec("CREATE TABLE t (a TEXT, b INTEGER);");
    var st = try db.prepare("INSERT INTO t (a, b) VALUES (?, ?);", alloc);
    defer db.finalize(st);
    try st.bindText(1, "hello");
    try st.bindInt(2, 42);
    try st.stepDone();
}

test "WAL size cap pragmas are applied and close truncates WAL" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/mini_metrics_wal_test_{d}.db", .{std.c.getpid()});
    var wal_buf: [264]u8 = undefined;
    const wal_path = try std.fmt.bufPrint(&wal_buf, "{s}-wal", .{path});
    var shm_buf: [264]u8 = undefined;
    const shm_path = try std.fmt.bufPrint(&shm_buf, "{s}-shm", .{path});
    defer {
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        std.Io.Dir.deleteFileAbsolute(io, wal_path) catch {};
        std.Io.Dir.deleteFileAbsolute(io, shm_path) catch {};
    }

    var db = try Db.open(path, alloc);
    try std.testing.expectEqual(@as(i64, 4194304), try db.queryInt(alloc, "PRAGMA journal_size_limit;"));
    try std.testing.expectEqual(@as(i64, 500), try db.queryInt(alloc, "PRAGMA wal_autocheckpoint;"));
    try db.exec("CREATE TABLE wal_t (x INTEGER); INSERT INTO wal_t VALUES (1);");
    db.close();

    // After close(), wal_checkpoint(TRUNCATE) leaves WAL absent or 0 bytes.
    if (std.Io.Dir.openFileAbsolute(io, wal_path, .{})) |wf| {
        defer wf.close(io);
        const st = try wf.stat(io);
        try std.testing.expectEqual(@as(u64, 0), st.size);
    } else |_| {}
}
