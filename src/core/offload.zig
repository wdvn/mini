//! offload.zig — Offloading of oversized / raw content to the acts directory.
//!
//! Backs two primitives that keep the live context O(phase) instead of
//! O(raw_output_size):
//!
//!   1. **Recovery-hint truncation** — when a tool result exceeds the cap,
//!      the full output is written to `resolveOffloadDir()/<session>/…` and
//!      only head+tail + a footer pointing at the file is kept in context.
//!   2. **Phase compression (`compress_done`)** — the model's one-line
//!      summary of a finished phase is persisted alongside the raw
//!      messages it replaces, so the detail is still recoverable on disk.
//!
//! Directory layout (mirrors the `acts` / `artifacts` env resolution used
//! elsewhere):
//!   $MINI_HOME/acts/offload/<session_id>/<name>
//!   ~/.mini/acts/offload/<session_id>/<name>     (default)
//!   ./acts/offload/<session_id>/<name>            (fallback)
//!
//! All writes are best-effort: a failure to offload must never break tool
//! execution — callers fall back to keeping the truncated content in context.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
const artifacts = @import("artifacts.zig");

/// Cap the on-disk offload file size so a pathological output cannot turn an
/// offload into a second disk bomb. 16 MiB is far above any useful tool
/// output we have seen (50KB quiz dumps, 38KB minified JS) yet bounded.
pub const MAX_OFFLOAD_BYTES: usize = 16 * 1024 * 1024;

/// Resolve the offload directory for the current session, creating it.
///
/// Returns an allocated path the caller must `alloc.free`.
pub fn resolveOffloadDir(alloc: Allocator, io: std.Io) ![]u8 {
    const sid = artifacts.getSessionId();

    var dir_path: []u8 = undefined;
    if (utils.getEnvSlice("MINI_HOME")) |mh| {
        if (mh.len > 0) {
            dir_path = try std.fmt.allocPrint(alloc, "{s}/acts/offload/{s}", .{ mh, sid });
        } else {
            dir_path = try defaultOffloadDir(alloc, sid);
        }
    } else {
        dir_path = try defaultOffloadDir(alloc, sid);
    }

    std.Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    return dir_path;
}

fn defaultOffloadDir(alloc: Allocator, sid: []const u8) ![]u8 {
    if (builtin.is_test) {
        return std.fmt.allocPrint(alloc, "/tmp/test_mini_offload/{s}", .{sid});
    }
    var buf: [256]u8 = undefined;
    const global_dir = utils.globalStateDir(&buf);
    return std.fmt.allocPrint(alloc, "{s}/acts/offload/{s}", .{ global_dir, sid });
}

/// Write `content` to `<offload_dir>/<name>`.
///
/// On any failure returns `null` (never errors out tool execution). The
/// returned path, when non-null, is allocated from `alloc` and must be freed.
pub fn writeOffload(
    alloc: Allocator,
    io: std.Io,
    name: []const u8,
    content: []const u8,
) ?[]u8 {
    // Refuse to write absurdly large blobs to disk.
    if (content.len > MAX_OFFLOAD_BYTES) return null;

    const dir = resolveOffloadDir(alloc, io) catch return null;
    defer alloc.free(dir);

    const file_path = std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name }) catch return null;
    // This function reports failure with `return null`, never with an error, so
    // `errdefer` would never fire and every failed offload leaked `file_path`.
    // Free it explicitly on each failure path instead.
    var keep_path = false;
    defer if (!keep_path) alloc.free(file_path);

    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(io, file_path, .{ .truncate = true }) catch return null;
    defer file.close(io);
    file.writeStreamingAll(io, content) catch return null;

    keep_path = true;
    return file_path;
}

test "offload: write and read back" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();

    const name = try std.fmt.allocPrint(alloc, "unit_{d}.txt", .{utils.milliTimestamp()});
    defer alloc.free(name);
    const content = "line-1\nline-2\nline-3\n";
    const path = writeOffload(alloc, io, name, content) orelse return;
    defer alloc.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    // The file must exist and round-trip.
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const buf = try alloc.alloc(u8, @intCast(stat.size));
    defer alloc.free(buf);
    const n = try utils.readAll(io, file, buf);
    try std.testing.expectEqualStrings(content, buf[0..n]);
}

test "offload: failed write returns null without leaking the path" {
    // Regression for issue #40: `writeOffload` reported failure with
    // `return null` while the only cleanup was an `errdefer`, so every failed
    // offload leaked the allocated path. A file name that cannot be created
    // (a directory component that does not exist) drives the failure path.
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();

    const path = writeOffload(alloc, io, "no_such_dir/nested.txt", "body");
    // The write must fail cleanly (null), not leak.
    try std.testing.expect(path == null);
}

test "offload: oversized content is rejected without allocating" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();

    // Slightly over the cap; content itself is borrowed, nothing to free.
    const oversized = try alloc.alloc(u8, MAX_OFFLOAD_BYTES + 1);
    defer alloc.free(oversized);
    @memset(oversized, 'A');

    try std.testing.expect(writeOffload(alloc, io, "oversized.txt", oversized) == null);
}
