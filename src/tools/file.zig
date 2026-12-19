//! tools/file.zig — File read, write, and edit tools.
//!
//! ## Tool functions
//!   - `file_read`  — reads file, supports line-based offset/limit
//!   - `file_write` — writes/creates file (creates parent directories if needed)
//!   - `file_edit`  — finds a unique string and replaces it
//!
//! ## File paths
//! All paths resolve relative to process CWD. Absolute paths are also supported.
//!
//! ## Limits
//!   - file_read: max 1MB, max 2000 lines per read
//!   - file_write: max 10MB
//!   - file_edit: old_string must appear exactly once in file

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const proto = @import("../core/protocol.zig");
const media_lib = @import("../lib/media.zig");

const MAX_READ_SIZE = 1024 * 1024; // 1MB
const MAX_WRITE_SIZE = 10 * 1024 * 1024; // 10MB
const MAX_LINES_PER_READ = 2000;

/// Configuration for native image file ingestion via `file_read` / `mini.read`.
pub const ImageReadConfig = struct {
    enabled: bool = true,
    max_bytes: usize = 10 * 1024 * 1024,
    max_per_turn: u8 = 5,
};

var g_image_cfg: ImageReadConfig = .{};

pub fn setImageConfig(cfg: ImageReadConfig) void {
    g_image_cfg = cfg;
}

pub fn getImageConfig() ImageReadConfig {
    return g_image_cfg;
}

/// Structured outcome from executing a file tool.
pub const ToolOutcome = struct {
    output: []u8,
    is_error: bool,
    images: []proto.ImageBlock = &.{},

    pub fn deinitImages(self: ToolOutcome, alloc: Allocator) void {
        if (self.images.len == 0) return;
        for (self.images) |img| {
            alloc.free(img.data);
            alloc.free(img.media_type);
        }
        alloc.free(self.images);
    }
};

// ---------------------------------------------------------------------------
// Dispatch entry points
// ---------------------------------------------------------------------------

/// Tool file_read with status: reads file content with line numbers.
pub fn readToolWithStatus(alloc: Allocator, io: std.Io, input_json: []const u8) !ToolOutcome {
    const path = (try json.findStringOwned(alloc, input_json, "path")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'path' parameter", .{}), .is_error = true };
    defer alloc.free(path);

    const offset: usize = blk: {
        const s = json.findString(input_json, "offset") orelse break :blk 0;
        break :blk std.fmt.parseInt(usize, s, 10) catch 0;
    };
    const limit: usize = blk: {
        const s = json.findString(input_json, "limit") orelse break :blk MAX_LINES_PER_READ;
        break :blk std.fmt.parseInt(usize, s, 10) catch MAX_LINES_PER_READ;
    };

    return readFileWithStatus(alloc, io, path, offset, @min(limit, MAX_LINES_PER_READ));
}

/// Tool file_read: reads file content with line numbers.
/// Input: {"path":"...", "offset":10, "limit":50}
pub fn readTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    const out = try readToolWithStatus(alloc, io, input_json);
    out.deinitImages(alloc);
    return out.output;
}

/// Tool file_write with status: writes content to file (creates or overwrites).
pub fn writeToolWithStatus(alloc: Allocator, io: std.Io, input_json: []const u8) !ToolOutcome {
    const path = (try json.findStringOwned(alloc, input_json, "path")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'path' parameter", .{}), .is_error = true };
    defer alloc.free(path);
    const content = (try json.findStringOwned(alloc, input_json, "content")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'content' parameter", .{}), .is_error = true };
    defer alloc.free(content);

    return writeFileWithStatus(alloc, io, path, content);
}

/// Tool file_write: writes content to file (creates or overwrites).
/// Input: {"path":"...", "content":"..."}
pub fn writeTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    return (try writeToolWithStatus(alloc, io, input_json)).output;
}

/// Tool file_edit with status: finds unique old_string and replaces it with new_string.
pub fn editToolWithStatus(alloc: Allocator, io: std.Io, input_json: []const u8) !ToolOutcome {
    const path = (try json.findStringOwned(alloc, input_json, "path")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'path' parameter", .{}), .is_error = true };
    defer alloc.free(path);
    const old_str = (try json.findStringOwned(alloc, input_json, "old_string")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'old_string' parameter", .{}), .is_error = true };
    defer alloc.free(old_str);
    const new_str = (try json.findStringOwned(alloc, input_json, "new_string")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'new_string' parameter", .{}), .is_error = true };
    defer alloc.free(new_str);

    return try editFileWithStatus(alloc, io, path, old_str, new_str);
}

/// Tool file_edit: finds unique old_string and replaces it with new_string.
/// Input: {"path":"...", "old_string":"...", "new_string":"..."}
pub fn editTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    return (try editToolWithStatus(alloc, io, input_json)).output;
}

// ---------------------------------------------------------------------------
// Core functions
// ---------------------------------------------------------------------------

/// Read file with line numbers and status. offset=0 starts at line 1.
/// Local image files (PNG/JPEG/GIF/WebP sniffed by magic bytes) are returned natively
/// as multimodal `images` on `ToolOutcome` with a compact summary text.
pub fn readFileWithStatus(alloc: Allocator, io: std.Io, path: []const u8, offset: usize, limit: usize) !ToolOutcome {
    // PSEUDOCODE:
    // 1. Open and stat file.
    // 2. Peek up to 16 bytes and sniff image magic bytes.
    // 3. If image: respect g_image_cfg.enabled, ingest via media_lib.readImageFile,
    //    return summary + 1-element owned ImageBlock slice.
    // 4. Otherwise: enforce MAX_READ_SIZE, read remaining bytes after peek, format lines.
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, path, .{}) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error opening file '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };
    defer file.close(io);

    const stat = file.stat(io) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error stating file '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };

    var magic_buf: [16]u8 = undefined;
    const peek_cap: usize = @min(magic_buf.len, @as(usize, @intCast(stat.size)));
    const n_peek = if (peek_cap > 0) utils.readAll(io, file, magic_buf[0..peek_cap]) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error reading '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    } else 0;

    if (media_lib.sniffMimeFromMagic(magic_buf[0..n_peek]) != null) {
        if (!g_image_cfg.enabled) {
            return .{ .output = try alloc.dupe(u8, "Error: image reading is disabled (MINI_IMAGE_INPUT_ENABLED=0)"), .is_error = true };
        }
        const img_res = media_lib.readImageFile(alloc, io, path, .{ .max_bytes = g_image_cfg.max_bytes }) catch |e| {
            return .{ .output = try std.fmt.allocPrint(alloc, "Error reading image '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
        };
        errdefer img_res.deinit(alloc);

        const mime_copy = try alloc.dupe(u8, img_res.media_type);
        errdefer alloc.free(mime_copy);

        const imgs = try alloc.alloc(proto.ImageBlock, 1);
        errdefer alloc.free(imgs);
        imgs[0] = .{ .data = img_res.data, .media_type = mime_copy };

        const summary = if (img_res.width > 0 and img_res.height > 0)
            try std.fmt.allocPrint(alloc, "Image file: {s} ({s}, {d}x{d}, {d} bytes)", .{ path, img_res.media_type, img_res.width, img_res.height, img_res.bytes })
        else
            try std.fmt.allocPrint(alloc, "Image file: {s} ({s}, {d} bytes)", .{ path, img_res.media_type, img_res.bytes });

        return .{ .output = summary, .is_error = false, .images = imgs };
    }

    if (stat.size > MAX_READ_SIZE) {
        return .{ .output = try std.fmt.allocPrint(alloc, "File too large ({d} bytes). Use offset/limit.", .{stat.size}), .is_error = true };
    }

    const raw = alloc.alloc(u8, @intCast(stat.size)) catch return error.OutOfMemory;
    defer alloc.free(raw);
    if (n_peek > 0) @memcpy(raw[0..n_peek], magic_buf[0..n_peek]);
    const n_rest = if (n_peek < raw.len) utils.readAll(io, file, raw[n_peek..]) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error reading '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    } else 0;
    const n = n_peek + n_rest;

    var result = utils.BufWriter.init(alloc);
    errdefer result.deinit();
    const w = &result;

    var line_num: usize = 1;
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, raw[0..n], '\n');
    while (lines.next()) |line| : (line_num += 1) {
        if (line_num <= offset) continue;
        if (count >= limit) break;
        try w.print("{d}: {s}\n", .{ line_num, line });
        count += 1;
    }

    if (count == 0) try w.writeAll("(file empty or offset exceeds line count)");
    return .{ .output = try result.toOwnedSlice(), .is_error = false };
}

/// Read file with line numbers. offset=0 starts at line 1.
/// Returns string formatted as "1: content\n2: content\n..."
pub fn readFile(alloc: Allocator, io: std.Io, path: []const u8, offset: usize, limit: usize) ![]u8 {
    const out = try readFileWithStatus(alloc, io, path, offset, limit);
    out.deinitImages(alloc);
    return out.output;
}

/// Write content to file with status. Creates parent directories if not present.
pub fn writeFileWithStatus(alloc: Allocator, io: std.Io, path: []const u8, content: []const u8) !ToolOutcome {
    if (content.len > MAX_WRITE_SIZE) {
        return .{ .output = try std.fmt.allocPrint(alloc, "Content too large ({d} bytes).", .{content.len}), .is_error = true };
    }

    // Create parent directories if needed
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }

    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(io, path, .{ .truncate = true }) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error creating file '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };
    defer file.close(io);

    file.writeStreamingAll(io, content) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error writing '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };

    return .{ .output = try std.fmt.allocPrint(alloc, "Wrote {d} bytes to '{s}'.", .{ content.len, path }), .is_error = false };
}

/// Write content to file. Creates parent directories if not present.
pub fn writeFile(alloc: Allocator, io: std.Io, path: []const u8, content: []const u8) ![]u8 {
    return (try writeFileWithStatus(alloc, io, path, content)).output;
}

fn spliceReplacement(alloc: Allocator, content: []const u8, first: usize, old_len: usize, new_str: []const u8) ![]u8 {
    // PSEUDOCODE: Allocate and splice prefix + new_str + suffix.
    const new_size = content.len - old_len + new_str.len;
    const result_buf = try alloc.alloc(u8, new_size);
    @memcpy(result_buf[0..first], content[0..first]);
    @memcpy(result_buf[first .. first + new_str.len], new_str);
    @memcpy(result_buf[first + new_str.len ..], content[first + old_len ..]);
    return result_buf;
}

fn overwriteFileContent(io: std.Io, path: []const u8, bytes: []const u8) !void {
    // PSEUDOCODE: Create/truncate file and stream all bytes.
    const cwd = std.Io.Dir.cwd();
    const file_w = try cwd.createFile(io, path, .{ .truncate = true });
    defer file_w.close(io);
    try file_w.writeStreamingAll(io, bytes);
}

/// Find unique old_string in file and replace it with new_string, returning ToolOutcome.
/// PSEUDOCODE:
/// 1. Open file and read content under MAX_READ_SIZE limit (is_error=true on IO/size errors).
/// 2. Locate unique match for old_str; return is_error=true if missing or duplicate.
/// 3. Splice new_str and overwrite file; return is_error=false on success.
pub fn editFileWithStatus(alloc: Allocator, io: std.Io, path: []const u8, old_str: []const u8, new_str: []const u8) !ToolOutcome {
    const cwd = std.Io.Dir.cwd();
    const file_r = cwd.openFile(io, path, .{}) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error opening '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };
    defer file_r.close(io);

    const stat = file_r.stat(io) catch return .{ .output = try std.fmt.allocPrint(alloc, "Error stating file", .{}), .is_error = true };
    if (stat.size > MAX_READ_SIZE) return .{ .output = try std.fmt.allocPrint(alloc, "File too large.", .{}), .is_error = true };

    const buf = alloc.alloc(u8, @intCast(stat.size)) catch return error.OutOfMemory;
    defer alloc.free(buf);
    const n = utils.readAll(io, file_r, buf) catch return .{ .output = try std.fmt.allocPrint(alloc, "Error reading file.", .{}), .is_error = true };
    const content = buf[0..n];

    const first = std.mem.indexOf(u8, content, old_str) orelse {
        return .{
            .output = try std.fmt.allocPrint(alloc, "Could not find old_string in '{s}'.\nold_string: {s}", .{ path, old_str[0..@min(old_str.len, 100)] }),
            .is_error = true,
        };
    };
    if (std.mem.indexOf(u8, content[first + 1 ..], old_str) != null) {
        return .{
            .output = try std.fmt.allocPrint(alloc, "old_string is not unique in '{s}'. Please provide a more specific string.", .{path}),
            .is_error = true,
        };
    }

    const result_buf = try spliceReplacement(alloc, content, first, old_str.len, new_str);
    defer alloc.free(result_buf);

    overwriteFileContent(io, path, result_buf) catch |e| {
        return .{ .output = try std.fmt.allocPrint(alloc, "Error writing '{s}': {s}", .{ path, @errorName(e) }), .is_error = true };
    };

    return .{
        .output = try std.fmt.allocPrint(alloc, "Modified '{s}': replaced {d} characters with {d} characters.", .{
            path, old_str.len, new_str.len,
        }),
        .is_error = false,
    };
}

/// Find unique old_string in file and replace it with new_string.
/// Returns an error if old_string occurs multiple times.
pub fn editFile(alloc: Allocator, io: std.Io, path: []const u8, old_str: []const u8, new_str: []const u8) ![]u8 {
    return (try editFileWithStatus(alloc, io, path, old_str, new_str)).output;
}

test "file tool: editToolWithStatus reports error when old_string missing" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const real_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(real_dir);

    const file_path = try std.fmt.allocPrint(alloc, "{s}/sample.txt", .{real_dir});
    defer alloc.free(file_path);

    const w_out = try writeFileWithStatus(alloc, io, file_path, "hello world\n");
    defer alloc.free(w_out.output);
    try std.testing.expect(!w_out.is_error);

    const miss_out = try editFileWithStatus(alloc, io, file_path, "missing_needle", "replacement");
    defer alloc.free(miss_out.output);
    try std.testing.expect(miss_out.is_error);

    const ok_out = try editFileWithStatus(alloc, io, file_path, "hello", "hi");
    defer alloc.free(ok_out.output);
    try std.testing.expect(!ok_out.is_error);
}

test "file tool: readFileWithStatus returns native image block for PNG and respects disabled config" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const prev_cfg = getImageConfig();
    defer setImageConfig(prev_cfg);
    setImageConfig(.{ .enabled = true, .max_bytes = 1024 * 1024, .max_per_turn = 5 });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const real_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(real_dir);
    const png_path = try std.fmt.allocPrint(alloc, "{s}/pixel.png", .{real_dir});
    defer alloc.free(png_path);

    // Minimal 1x1 PNG header + bytes (valid magic + IHDR dimensions).
    const png_bytes = [_]u8{
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 'I',  'H',  'D',  'R',
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89,
    };
    const f = try std.Io.Dir.cwd().createFile(io, png_path, .{ .truncate = true });
    try f.writeStreamingAll(io, &png_bytes);
    f.close(io);

    const out = try readFileWithStatus(alloc, io, png_path, 0, 100);
    defer {
        alloc.free(out.output);
        out.deinitImages(alloc);
    }
    try std.testing.expect(!out.is_error);
    try std.testing.expectEqual(@as(usize, 1), out.images.len);
    try std.testing.expectEqualStrings("image/png", out.images[0].media_type);
    try std.testing.expect(std.mem.startsWith(u8, out.output, "Image file: "));
    try std.testing.expect(std.mem.indexOf(u8, out.output, "image/png, 1x1") != null);

    setImageConfig(.{ .enabled = false, .max_bytes = 1024 * 1024, .max_per_turn = 5 });
    const dis_out = try readFileWithStatus(alloc, io, png_path, 0, 100);
    defer {
        alloc.free(dis_out.output);
        dis_out.deinitImages(alloc);
    }
    try std.testing.expect(dis_out.is_error);
    try std.testing.expectEqual(@as(usize, 0), dis_out.images.len);
}
