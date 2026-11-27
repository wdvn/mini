//! truncate.zig — Smart head+tail truncation with offload recovery hint.
//!
//! When a tool result exceeds the cap (default 16 KB, configurable via
//! `MINI_MAX_TOOL_OUTPUT_BYTES`), the full output is written to
//! `acts/offload/<session>/…` on disk and only the first `head` bytes and
//! last `tail` bytes are kept in the context, joined by a marker that tells
//! the model how to recover the omitted middle:
//!
//!   <head>
//!   [...] 134,879 bytes omitted · full output: /home/user/.mini/acts/offload/default/bash_<act_id>.txt
//!   · hint: grep 'ERROR' /home/user/.mini/acts/offload/default/bash_<act_id>.txt
//!   <tail>
//!
//! This is the "MemGPT-lite" primitive from issue #11: O(cap) context cost
//! per tool call, O(1) recovery when the model needs the middle (one
//! `grep`/`sed` call instead of re-sending the raw dump).

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
const offload = @import("offload.zig");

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

    const head_len = (cap * 2) / 3;
    const tail_len = cap - head_len;
    const omitted = content.len - head_len - tail_len;

    // Build: <head> + marker + <tail>
    var bw = utils.BufWriter.init(alloc);
    defer bw.deinit();
    try bw.writeAll(content[0..head_len]);

    const marker: []const u8 = if (offload_path) |p| blk: {
        const s = try std.fmt.allocPrint(alloc,
            "[... {d} bytes omitted · full output: {s}]\n[· hint: grep ERROR|WARN|fail {s} to recover the middle ...]",
            .{ omitted, p, p });
        break :blk s;
    } else blk: {
        const s = try std.fmt.allocPrint(alloc,
            "[... {d} bytes omitted (offload unavailable) ...]",
            .{ omitted });
        break :blk s;
    };
    defer alloc.free(marker);
    try bw.writeAll(marker);

    const tail_start = content.len - tail_len;
    try bw.writeAll(content[tail_start..]);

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
    // Result must be shorter than input
    try std.testing.expect(result.len < long_content.items.len);
    // Must contain the offload hint
    try std.testing.expect(std.mem.indexOf(u8, result, "bytes omitted") != null);
}
