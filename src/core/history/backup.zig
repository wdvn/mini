//! history/backup.zig — Serialization and file backup/restore for History.

const std = @import("std");
const proto = @import("../protocol.zig");
const utils = @import("../utils.zig");
const types = @import("types.zig");
const History = types.History;

/// Backs up history to a JSON file atomically (write tmp -> close -> rename).
// PSEUDOCODE:
// 1. Ensure parent directory exists if path contains a directory component.
// 2. Write serialized JSON to "<path>.tmp.<pid>" (delete tmp on error).
// 3. Close the temporary file and atomically rename it to path.
pub fn backupToFile(self: *const History, io: std.Io, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| {
        cwd.createDirPath(io, dir) catch {};
    }

    const tmp_path = try std.fmt.allocPrint(self.alloc, "{s}.tmp.{d}", .{ path, std.c.getpid() });
    defer self.alloc.free(tmp_path);

    const file = try cwd.createFile(io, tmp_path, .{ .truncate = true });
    var file_closed = false;
    errdefer {
        if (!file_closed) file.close(io);
        cwd.deleteFile(io, tmp_path) catch {};
    }

    var out_buf = std.ArrayList(u8).empty;
    defer out_buf.deinit(self.alloc);
    var aw = std.Io.Writer.Allocating.fromArrayList(self.alloc, &out_buf);
    try std.json.Stringify.value(self.msgs.items, .{}, &aw.writer);
    out_buf = aw.toArrayList();

    try file.writeStreamingAll(io, out_buf.items);
    file.close(io);
    file_closed = true;

    try std.Io.Dir.rename(cwd, tmp_path, cwd, path, io);
}

/// Restores history from a JSON file.
pub fn restoreFromFile(self: *History, io: std.Io, path: []const u8) !void {
    // PSEUDOCODE:
    // 1. Read file content into buffer.
    // 2. Parse JSON into []proto.Message.
    // 3. Clear existing history and deep-clone parsed messages.
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    const buf = try self.alloc.alloc(u8, @intCast(stat.size));
    defer self.alloc.free(buf);

    const n = try utils.readAll(io, file, buf);
    const parsed = try std.json.parseFromSlice([]proto.Message, self.alloc, buf[0..n], .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    self.clear();
    for (parsed.value) |msg| {
        const content_copy = try types.History.cloneContent(self.alloc, msg.content);
        try self.msgs.append(self.alloc, .{
            .role = msg.role,
            .content = content_copy,
            .tier = msg.tier,
        });
    }
}

test "backupToFile writes atomically without leaving tmp file and roundtrips" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const real_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(real_dir);

    const session_path = try std.fmt.allocPrint(alloc, "{s}/nested/sess.json", .{real_dir});
    defer alloc.free(session_path);
    const tmp_path = try std.fmt.allocPrint(alloc, "{s}.tmp.{d}", .{ session_path, std.c.getpid() });
    defer alloc.free(tmp_path);

    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("checkpoint message");

    try backupToFile(&h, io, session_path);

    // Temp file must not remain after atomic rename.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, tmp_path, .{}));

    var restored = History.init(alloc);
    defer restored.deinit();
    try restoreFromFile(&restored, io, session_path);
    try std.testing.expectEqual(@as(usize, 1), restored.len());
    try std.testing.expectEqualStrings("checkpoint message", restored.messages()[0].content[0].text);
}
