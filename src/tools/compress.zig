//! tools/compress.zig — `compress_done` tool: phase compression (issue #11).
//!
//! The model explicitly declares that a phase / sub-task is finished by calling
//! `compress_done` with a one-line summary. The engine then:
//!
//!   1. offloads the raw dropped messages (assistant tool_use + tool_result
//!      pairs) to the offload dir, so they remain crash-recoverable on disk;
//!   2. drops those messages from the live `History`;
//!   3. inserts a single `[Phase Summary]` user message carrying the model's
//!      one-liner.
//!
//! This is the "nén thứ đã xử lý xong" primitive: raw output that was already
//! consumed stays recoverable on disk but no longer sits in the live context,
//! keeping context cost ≈ O(phase) instead of O(raw_output_size).
//!
//! Safety:
//!   - The original user prompt (history[0]) is never dropped.
//!   - The most recent `keep_tail` messages are always kept (current working
//!     window) so the loop does not lose the just-produced result.
//!   - The tool is a no-op (returns a note) when there is nothing to compress.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const proto = @import("../core/protocol.zig");
const utils = @import("../core/utils.zig");
const offload = @import("../core/offload.zig");
const loop_mod = @import("../core/agent/loop.zig");
const compact_mod = @import("../core/history/compact.zig");
const activeAgentFn = loop_mod.activeAgent;

/// Default number of most-recent messages to always keep (current window).
const DEFAULT_KEEP_TAIL: usize = 8;

fn appendMessagesToOffload(alloc: Allocator, bw: *std.ArrayList(u8), msgs: []const proto.Message) !void {
    for (msgs) |msg| {
        try bw.appendSlice(alloc, "[role=");
        try bw.appendSlice(alloc, msg.role.toJson());
        try bw.appendSlice(alloc, "] ");
        for (msg.content) |cb| {
            switch (cb) {
                .text => |t| try bw.appendSlice(alloc, t),
                .thinking => try bw.appendSlice(alloc, "thinking(omitted)"),
                .tool_use => |tu| try bw.appendSlice(alloc, tu.input_json),
                .tool_result => |tr| try bw.appendSlice(alloc, tr.content),
                .image => try bw.appendSlice(alloc, "image(omitted)"),
            }
            try bw.append(alloc, '\n');
        }
    }
}

/// Compress a finished phase. Input JSON:
///   {"summary": "✅ assigned tags to 342 questions (db updated)", "keep_tail": 6}
pub fn compressDoneTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    const agent = activeAgentFn() orelse {
        return std.fmt.allocPrint(alloc, "Error: no active agent; compress_done is unavailable here.", .{});
    };

    const summary = (try json.findStringOwned(alloc, input_json, "summary")) orelse
        return std.fmt.allocPrint(alloc, "Error: missing 'summary' parameter for compress_done", .{});
    defer alloc.free(summary);

    var keep_tail: usize = DEFAULT_KEEP_TAIL;
    if (json.findString(input_json, "keep_tail")) |kt| {
        keep_tail = std.fmt.parseInt(usize, kt, 10) catch DEFAULT_KEEP_TAIL;
    }
    if (keep_tail < 2) keep_tail = 2;

    const history = &agent.history;
    const n = history.len();
    const keep_head: usize = 1; // preserve the active turn's user prompt
    const plan = compact_mod.planPhaseCompression(history, keep_head, keep_tail);

    // Nothing to compress: the phase window is already within head + tail.
    if (plan.dropped_count == 0) {
        return std.fmt.allocPrint(
            alloc,
            "compress_done: nothing to compress (history has {d} messages, need > {d}). Summary kept: {s}",
            .{ n, keep_head + keep_tail, summary },
        );
    }

    // Offload the dropped messages so they stay crash-recoverable on disk.
    const phase_name = std.fmt.allocPrint(alloc, "phase_{d}_{d}.txt", .{ n, utils.milliTimestamp() }) catch null;
    if (phase_name) |pn| {
        defer alloc.free(pn);
        var bw = std.ArrayList(u8).empty;
        defer bw.deinit(alloc);
        const msgs = history.messages();
        try appendMessagesToOffload(alloc, &bw, msgs[0..plan.prefix_end]);
        try appendMessagesToOffload(alloc, &bw, msgs[plan.mid_start..plan.mid_end]);
        _ = offload.writeOffload(alloc, io, pn, bw.items);
    }

    // Run the actual compaction: drop prior turns & middle, keep active prompt + summary + aligned tail.
    try compact_mod.compressPhase(history, keep_head, keep_tail, summary);

    const kept_head: usize = if (plan.keep_anchor != null) 1 else 0;
    const kept_tail: usize = n - plan.tail_start;
    return std.fmt.allocPrint(
        alloc,
        "compress_done: phase compressed — dropped {d} raw messages, kept {d} head + {d} tail. " ++
            "Full dropped history saved under offload/<session>/phase_*.txt. Summary: {s}",
        .{ plan.dropped_count, kept_head, kept_tail, summary },
    );
}

test "compress_done: no active agent returns error" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    // No agent is active in this test process.
    const res = try compressDoneTool(alloc, main.getIo(), "{\"summary\":\"x\"}");
    defer alloc.free(res);
    try std.testing.expect(std.mem.indexOf(u8, res, "no active agent") != null);
}
