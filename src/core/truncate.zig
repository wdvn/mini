//! truncate.zig — Smart head+tail truncation with offload recovery hint.
//!
//! When a tool result exceeds the cap (default 16 KB, configurable via
//! `MINI_MAX_TOOL_OUTPUT_BYTES`), the full output is written to
//! `acts/offload/<session>/…` on disk and only the first `head` bytes and
//! last `tail` bytes are kept in the context, joined by a marker that tells
//! the model how to recover the omitted middle:
//!
//!   <head>
//!   [... 134879 bytes omitted · full output: /home/user/.mini/acts/offload/default/bash_<act_id>.txt]
//!   <tail>
//!
//! This is the "MemGPT-lite" primitive from issue #11: O(cap) context cost
//! per tool call, O(1) recovery when the model needs the middle (one
//! `grep`/`sed` call instead of re-sending the raw dump).

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
const offload = @import("offload.zig");
const prompts_mod = @import("prompts.zig");

/// Default cap: 16 KB.
pub const DEFAULT_CAP: usize = 16 * 1024;

/// Read the cap from `MINI_MAX_TOOL_OUTPUT_BYTES` env, falling back to
/// `DEFAULT_CAP`. Values below 1024 are clamped to 1024 to avoid a useless cap.
pub fn getCap() usize {
    if (utils.getEnvSlice("MINI_MAX_TOOL_OUTPUT_BYTES")) |v| {
        const n = std.fmt.parseInt(usize, v, 10) catch return DEFAULT_CAP;
        if (n >= 1024) return n;
    }
    return DEFAULT_CAP;
}

const SNAP_WINDOW_BYTES: usize = 256;

/// Snap `idx` backward to a valid UTF-8 codepoint start (at most 3 continuation bytes).
fn utf8FloorBoundary(bytes: []const u8, idx: usize) usize {
    // PSEUDOCODE:
    // 1. Clamp endpoints (0 or >= len).
    // 2. Walk backward over at most 3 UTF-8 continuation bytes (0b10xxxxxx).
    // 3. If still on a continuation byte (invalid UTF-8 run), keep original idx.
    if (idx == 0 or idx >= bytes.len) return @min(idx, bytes.len);
    var i = idx;
    var steps: usize = 0;
    while (i > 0 and (bytes[i] & 0xC0) == 0x80 and steps < 3) : (steps += 1) {
        i -= 1;
    }
    if ((bytes[i] & 0xC0) == 0x80) return idx;
    return i;
}

/// Snap `idx` forward to a valid UTF-8 codepoint start (at most 3 continuation bytes).
fn utf8CeilBoundary(bytes: []const u8, idx: usize) usize {
    // PSEUDOCODE:
    // 1. Return len if idx is past the end.
    // 2. Walk forward over at most 3 UTF-8 continuation bytes (0b10xxxxxx).
    // 3. If still on a continuation byte (invalid UTF-8 run), keep original idx.
    if (idx >= bytes.len) return bytes.len;
    var i = idx;
    var steps: usize = 0;
    while (i < bytes.len and (bytes[i] & 0xC0) == 0x80 and steps < 3) : (steps += 1) {
        i += 1;
    }
    if (i < bytes.len and (bytes[i] & 0xC0) == 0x80) return idx;
    return i;
}

/// Snap the head end backward to the last newline within a small lookback window,
/// falling back to a UTF-8 codepoint boundary so neither lines nor codepoints split.
fn snapHeadBoundary(content: []const u8, raw_end: usize) usize {
    // PSEUDOCODE:
    // 1. Search backward up to SNAP_WINDOW_BYTES for '\n'.
    // 2. If found, include that '\n' so head ends on a full line.
    // 3. Otherwise snap backward to a valid UTF-8 codepoint start.
    const max_lookback: usize = @min(raw_end, SNAP_WINDOW_BYTES);
    const window_start = raw_end - max_lookback;
    if (std.mem.lastIndexOfScalar(u8, content[window_start..raw_end], '\n')) |rel_nl| {
        return window_start + rel_nl + 1;
    }
    return utf8FloorBoundary(content, raw_end);
}

/// Snap the tail start forward to the next newline within a small lookahead window,
/// falling back to a UTF-8 codepoint boundary so neither lines nor codepoints split.
fn snapTailBoundary(content: []const u8, raw_start: usize, min_start: usize) usize {
    // PSEUDOCODE:
    // 1. Ensure start >= min_start so tail never overlaps head.
    // 2. If byte immediately before start is '\n', already on a line boundary.
    // 3. Search forward up to SNAP_WINDOW_BYTES for '\n'; if another line follows, start there.
    // 4. Otherwise snap forward to a valid UTF-8 codepoint start (>= min_start).
    const start = @max(raw_start, min_start);
    if (start > 0 and content[start - 1] == '\n') return start;
    const max_lookahead: usize = @min(content.len - start, SNAP_WINDOW_BYTES);
    if (std.mem.indexOfScalar(u8, content[start .. start + max_lookahead], '\n')) |rel_nl| {
        if (start + rel_nl + 1 < content.len) return start + rel_nl + 1;
    }
    return @max(utf8CeilBoundary(content, start), min_start);
}

/// Truncate `content` to head+tail if it exceeds the cap, offloading the full
/// content to disk first.
///
/// Returns the (possibly truncated) content to keep in context. The caller
/// owns the returned slice (allocated with `alloc`) and must free it.
///
/// `tool_name` and `act_id` are used to build a human-readable offload file
/// name (`<tool_name>_<act_id>.txt`) so the recovery hint is actionable.
pub fn smartTruncate(
    alloc: Allocator,
    io: std.Io,
    content: []const u8,
    tool_name: []const u8,
    act_id: usize,
) ![]u8 {
    const cap = getCap();
    if (content.len <= cap) return alloc.dupe(u8, content);

    // Write full content to offload dir.
    const name = std.fmt.allocPrint(alloc, "{s}_{d}.txt", .{ tool_name, act_id }) catch null;
    const offload_path = if (name) |n| blk: {
        defer alloc.free(n);
        const p = offload.writeOffload(alloc, io, n, content);
        break :blk p;
    } else null;
    // `writeOffload` hands back an owned path; the marker below is the only
    // consumer, so it must be released before this function returns.
    defer if (offload_path) |p| alloc.free(p);

    const raw_head_len = (cap * 2) / 3;
    const raw_tail_len = cap - raw_head_len;
    const raw_tail_start = content.len - raw_tail_len;
    const head_len = snapHeadBoundary(content, raw_head_len);
    const tail_start = snapTailBoundary(content, raw_tail_start, head_len);
    const omitted = tail_start - head_len;
    const head = content[0..head_len];
    const tail = content[tail_start..];

    // Build: <head>\n<marker>\n<tail> (only inserting newlines when missing).
    var bw = utils.BufWriter.init(alloc);
    defer bw.deinit();
    try bw.writeAll(head);
    if (head.len > 0 and head[head.len - 1] != '\n') try bw.writeAll("\n");

    const marker: []const u8 = if (offload_path) |p| blk: {
        const s = try std.fmt.allocPrint(alloc,
            prompts_mod.truncate_offload_marker_fmt,
            .{ omitted, p });
        break :blk s;
    } else blk: {
        const s = try std.fmt.allocPrint(alloc,
            prompts_mod.truncate_unavailable_marker_fmt,
            .{ omitted });
        break :blk s;
    };
    defer alloc.free(marker);
    try bw.writeAll(marker);

    if (tail.len > 0 and tail[0] != '\n') try bw.writeAll("\n");
    try bw.writeAll(tail);

    return bw.toOwnedSlice();
}

test "truncate: short content passes through unchanged" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();
    const content = "short output";
    const result = try smartTruncate(alloc, io, content, "bash", 1);
    defer alloc.free(result);
    try std.testing.expectEqualStrings(content, result);
}

test "truncate: long content is cut and has offload hint" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();
    var long_content = std.ArrayList(u8).empty;
    defer long_content.deinit(alloc);
    for (0..32768) |_| {
        try long_content.append(alloc, 'A');
    }
    const result = try smartTruncate(alloc, io, long_content.items, "bash", 99);
    defer alloc.free(result);
    defer if (@import("history/clearing.zig").extractOffloadPath(result)) |p| {
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    };
    // Result must be shorter than input
    try std.testing.expect(result.len < long_content.items.len);
    // Must contain the offload hint
    try std.testing.expect(std.mem.indexOf(u8, result, "bytes omitted") != null);
}

test "truncate: multiline output snaps to line boundaries and isolates marker" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const clearing = @import("history/clearing.zig");
    const io = main.getIo();

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var line_buf: [64]u8 = undefined;
    for (1..601) |n| {
        const line = try std.fmt.bufPrint(&line_buf, "line {d}: abcdefghijklmnopqrstuvwxyz\n", .{n});
        try buf.appendSlice(alloc, line);
    }

    const result = try smartTruncate(alloc, io, buf.items, "bash", 101);
    defer alloc.free(result);
    defer if (clearing.extractOffloadPath(result)) |p| {
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    };

    try std.testing.expect(std.mem.indexOf(u8, result, "\n[... ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "]\n") != null);

    const marker_start = std.mem.indexOf(u8, result, "[... ").?;
    const marker_end = std.mem.indexOf(u8, result[marker_start..], "]\n").? + marker_start;
    try std.testing.expect(std.mem.endsWith(u8, result[0..marker_start], "abcdefghijklmnopqrstuvwxyz\n"));
    try std.testing.expect(std.mem.startsWith(u8, result[marker_end + 2 ..], "line "));

    const path = clearing.extractOffloadPath(result) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, path, ".txt"));
}

test "truncate: single-line UTF-8 content preserves char boundaries and wraps marker" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    const io = main.getIo();

    const chunk = "tiếng Việt đồng bộ ";
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    while (buf.items.len <= 20 * 1024) {
        try buf.appendSlice(alloc, chunk);
    }

    const result = try smartTruncate(alloc, io, buf.items, "bash", 102);
    defer alloc.free(result);
    defer if (@import("history/clearing.zig").extractOffloadPath(result)) |p| {
        std.Io.Dir.cwd().deleteFile(io, p) catch {};
    };

    try std.testing.expect(result.len < buf.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(result));
    try std.testing.expect(std.mem.indexOf(u8, result, "\n[... ") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "]\n") != null);
}
