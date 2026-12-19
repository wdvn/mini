//! tools/compress.zig — `compress_done` tool: routes phase compression to Layer 3.
//!
//! The model supplies a concise phase completion note. All cut-point planning,
//! offloading, structured summarization, validation, breaker accounting, and
//! metrics are owned by `AgentLoop.compactLayer3(.phase)` (issue #117).

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const loop_mod = @import("../core/agent/loop.zig");
const activeAgentFn = loop_mod.activeAgent;

/// Compress a finished phase via unified Layer 3 compaction. Input JSON:
///   {"summary": "✅ assigned tags to 342 questions (db updated)"}
pub fn compressDoneTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    _ = io;
    const agent = activeAgentFn() orelse {
        return std.fmt.allocPrint(alloc, "Error: no active agent; compress_done is unavailable here.", .{});
    };

    const summary = (try json.findStringOwned(alloc, input_json, "summary")) orelse
        return std.fmt.allocPrint(alloc, "Error: missing 'summary' parameter for compress_done", .{});
    defer alloc.free(summary);

    var outcome = agent.compactLayer3(agent.current_act_id, .{
        .reason = .phase,
        .instruction = summary,
    });
    defer outcome.deinit(agent.alloc);

    return switch (outcome) {
        .compacted => |c| std.fmt.allocPrint(
            alloc,
            "compress_done: Layer 3 compacted — dropped {d} raw messages, kept {d} messages, tokens {d} -> {d} (summary {d} tok). Offload: {s}",
            .{ c.dropped_msgs, c.kept_msgs, c.tokens_before, c.tokens_after, c.summary_tokens, c.offload_path orelse "none" },
        ),
        .noop => |reason| std.fmt.allocPrint(
            alloc,
            "compress_done: nothing to compress ({s}). Summary note: {s}",
            .{ @tagName(reason), summary },
        ),
        .failed => |reason| std.fmt.allocPrint(
            alloc,
            "compress_done: Layer 3 compaction failed ({s}); history left untouched.",
            .{@tagName(reason)},
        ),
    };
}

test "compress_done: no active agent returns error" {
    const alloc = std.testing.allocator;
    const main = @import("../main.zig");
    // No agent is active in this test process.
    const res = try compressDoneTool(alloc, main.getIo(), "{\"summary\":\"x\"}");
    defer alloc.free(res);
    try std.testing.expect(std.mem.indexOf(u8, res, "no active agent") != null);
}
