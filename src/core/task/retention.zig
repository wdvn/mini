//! core/task/retention.zig — Retention / GC for durable tasks (RFC-030 §4.6).
//!
//! Terminal tasks (completed/failed/stalled/interrupted beyond `retention_days`)
//! have their per-task directories removed; the TaskRecord line is kept for
//! analytics (same discipline as journal pruning).

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const utils = @import("../utils.zig");
const TaskRecord = types.TaskRecord;
const TaskStore = @import("store.zig").TaskStore;

const seconds_per_day: i64 = 24 * 3600 * 1000; // in ms

/// Removes task directories older than `retention_days` for terminal tasks.
///
/// The metadata file is read ONCE and indexed by `task_id`: calling
/// `TaskStore.readLatest` per directory re-reads and re-parses the whole
/// append-only `tasks.jsonl` every time, so the scan cost grew as
/// O(directories x lines). With a long-lived project (hundreds of task dirs,
/// thousands of appended status lines) that cost was paid on every process
/// start and blocked the first act of the turn for minutes.
pub fn applyRetention(alloc: Allocator, io: std.Io, base_dir: []const u8, retention_days: i64) !void {
    // PSEUDOCODE:
    // 1. Parse tasks.jsonl exactly once into task_id → latest TaskRecord
    // 2. Iterate the base dir, skipping dirs without a record
    // 3. If terminal status and updated_at older than cutoff → deleteTree(dir)
    const cwd = std.Io.Dir.cwd();
    var store = try TaskStore.init(alloc, io, base_dir);
    defer store.deinit();

    var records = try store.loadLatest(alloc, io);
    defer records.deinit();

    const cutoff = utils.milliTimestamp() - retention_days * seconds_per_day;
    var dir = cwd.openDir(io, base_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        const rec = records.get(entry.name) orelse continue;
        switch (rec.status) {
            .running => continue, // never GC an active task
            else => {},
        }
        if (rec.updated_at < cutoff) {
            const sub = try std.fs.path.join(alloc, &.{ base_dir, entry.name });
            defer alloc.free(sub);
            cwd.deleteTree(io, sub) catch {};
        }
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn writeRecord(store: *TaskStore, io: std.Io, rec: *const TaskRecord) !void {
    try store.append(io, rec);
}

test "applyRetention GCs only terminal tasks older than the cutoff" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_task_retention_test_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    const day_ms: i64 = 24 * 3600 * 1000;
    const now = utils.milliTimestamp();
    const old = now - 30 * day_ms;
    const fresh = now - 1 * day_ms;

    // Layout: one dir per task id, plus a dir with no record at all.
    const cases = [_]struct { id: []const u8, status: types.TaskStatus, updated_at: i64, keep: bool }{
        .{ .id = "aaaa0000000000000000000000000001", .status = .completed, .updated_at = old, .keep = false },
        .{ .id = "aaaa0000000000000000000000000002", .status = .failed, .updated_at = old, .keep = false },
        .{ .id = "aaaa0000000000000000000000000003", .status = .completed, .updated_at = fresh, .keep = true },
        .{ .id = "aaaa0000000000000000000000000004", .status = .running, .updated_at = old, .keep = true },
    };
    for (cases) |c| {
        const sub = try std.fs.path.join(alloc, &.{ dir, c.id });
        defer alloc.free(sub);
        try std.Io.Dir.cwd().createDirPath(io, sub);
        const hist = try std.fs.path.join(alloc, &.{ sub, "history.jsonl" });
        defer alloc.free(hist);
        const f = try std.Io.Dir.cwd().createFile(io, hist, .{});
        f.close(io);
        var rec = TaskRecord.default(c.id);
        rec.status = c.status;
        rec.updated_at = c.updated_at;
        rec.created_at = c.updated_at;
        try writeRecord(&store, io, &rec);
    }
    // Duplicate status line for task 1: last line must win (still terminal/old).
    {
        var rec = TaskRecord.default("aaaa0000000000000000000000000001");
        rec.status = .completed;
        rec.updated_at = old;
        rec.created_at = old;
        try writeRecord(&store, io, &rec);
    }
    const orphan = try std.fs.path.join(alloc, &.{ dir, "aaaa0000000000000000000000000005" });
    defer alloc.free(orphan);
    try std.Io.Dir.cwd().createDirPath(io, orphan);

    try applyRetention(alloc, io, dir, 14);

    for (cases) |c| {
        const sub = try std.fs.path.join(alloc, &.{ dir, c.id });
        defer alloc.free(sub);
        const exists = if (std.Io.Dir.cwd().openDir(io, sub, .{})) |d| blk: {
            d.close(io);
            break :blk true;
        } else |_| false;
        try std.testing.expectEqual(c.keep, exists);
    }
    // Directories without a record are left untouched.
    const orphan_exists = if (std.Io.Dir.cwd().openDir(io, orphan, .{})) |d| blk: {
        d.close(io);
        break :blk true;
    } else |_| false;
    try std.testing.expect(orphan_exists);
}

test "loadLatest keeps the last record per task id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var buf: [160]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_task_store_latest_test_{d}", .{std.c.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};

    var store = try TaskStore.init(alloc, io, dir);
    defer store.deinit();

    var running = TaskRecord.default("bbbb0000000000000000000000000001");
    running.status = .running;
    try writeRecord(&store, io, &running);

    var done = TaskRecord.default("bbbb0000000000000000000000000001");
    done.status = .completed;
    done.updated_at = running.updated_at + 1000;
    try writeRecord(&store, io, &done);

    var records = try store.loadLatest(alloc, io);
    defer records.deinit();

    try std.testing.expectEqual(@as(usize, 1), records.count());
    try std.testing.expectEqual(types.TaskStatus.completed, records.get("bbbb0000000000000000000000000001").?.status);
    try std.testing.expect(records.get("missing") == null);
}
