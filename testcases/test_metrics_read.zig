// Read-path API tests (Phase 2.1). These live in `testcases/` rather than
// inline because the vendored sqlite amalgamation is only reachable through
// build.zig's `metrics_sql` module; a bare `zig test src/...` cannot resolve
// `sqlite3.h`, so these tests would be unrunnable in isolation where they sit.

const std = @import("std");
const db_mod = @import("mini").metrics_mod.db;
const Param = db_mod.Param;
const RowReader = db_mod.RowReader;

fn tmpPath(buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "/tmp/mini_metrics_read_{d}_{d}.db", .{
        std.c.getpid(),
        @import("mini").utils.milliTimestamp(),
    });
}

test "queryRow and queryEach read multiple columns and distinguish NULL from zero" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [256]u8 = undefined;
    const path = try tmpPath(&buf);
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var db = try db_mod.Db.open(path, alloc);
    defer db.close();

    try db.exec("CREATE TABLE t (name TEXT, n INTEGER, n_maybe INTEGER);");
    var ins = try db.prepare("INSERT INTO t VALUES (?, ?, ?);", alloc);
    defer db.finalize(ins);
    try ins.bindText(1, "a");
    try ins.bindInt(2, 10);
    try ins.bindIntOpt(3, null);
    try ins.stepDone();
    ins.reset();
    try ins.bindText(1, "b");
    try ins.bindInt(2, 0);
    try ins.bindIntOpt(3, 7);
    try ins.stepDone();

    // Multi-column single row, with a real 0 preserved and a NULL preserved.
    const One = struct {
        name: ?[]const u8 = null,
        n: i64 = -1,
        n_maybe: ?i64 = -1,
        fn read(self: *@This(), r: *RowReader) anyerror!void {
            // `queryRow` finalises the statement before returning, so a
            // borrowed slice would be freed memory; the read path must dupe.
            self.name = try r.textDupe(0);
            self.n = r.int(1);
            self.n_maybe = r.intOpt(2);
        }
    };
    var one = One{};
    const found = try db.queryRow(
        "SELECT name, n, n_maybe FROM t WHERE name = ?;",
        &.{Param{ .text = "b" }},
        alloc,
        &one,
        One.read,
    );
    try std.testing.expect(found);
    defer if (one.name) |nm| alloc.free(nm);
    try std.testing.expectEqualStrings("b", one.name.?);
    try std.testing.expectEqual(@as(i64, 0), one.n);
    try std.testing.expectEqual(@as(?i64, 7), one.n_maybe);

    // No row is `false`, not an error: an empty aggregate path relies on it.
    var none = One{};
    const found_none = try db.queryRow(
        "SELECT name, n, n_maybe FROM t WHERE name = ?;",
        &.{Param{ .text = "missing" }},
        alloc,
        &none,
        One.read,
    );
    try std.testing.expect(!found_none);

    // SUM over no rows is one NULL row, which must not read as 0.
    const Sum = struct {
        total: ?i64 = -1,
        fn read(self: *@This(), r: *RowReader) anyerror!void {
            self.total = r.intOpt(0);
        }
    };
    var empty_sum = Sum{};
    _ = try db.queryRow("SELECT SUM(n) FROM t WHERE name = ?;", &.{Param{ .text = "none" }}, alloc, &empty_sum, Sum.read);
    try std.testing.expectEqual(@as(?i64, null), empty_sum.total);

    // Iteration in SQL's order, with early exit.
    const Acc = struct {
        names: [4]?[]const u8 = [_]?[]const u8{ null, null, null, null },
        count: usize = 0,
        stop_after: usize = 2,
        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            for (self.names[0..self.count]) |n| if (n) |s| a.free(s);
        }
        fn each(self: *@This(), r: *RowReader) anyerror!void {
            // Even inside `queryEach` the borrowed slice dies at the next
            // `step()`, so keeping it requires a dupe.
            self.names[self.count] = (try r.textDupe(0)) orelse "";
            self.count += 1;
            if (self.count >= self.stop_after) return error.Stop;
        }
    };
    var acc = Acc{};
    defer acc.deinit(alloc);
    try db.queryEach("SELECT name FROM t ORDER BY name;", &.{}, alloc, &acc, Acc.each);
    try std.testing.expectEqual(@as(usize, 2), acc.count);
    try std.testing.expectEqualStrings("a", acc.names[0].?);
    try std.testing.expectEqualStrings("b", acc.names[1].?);
}
