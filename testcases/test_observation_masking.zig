//! test_observation_masking.zig — Issue #4: proactive observation aging.
//!
//! Validates that old (aged-out) tool_result bodies longer than the threshold
//! are replaced with a concise summary marker, while the retained tail and
//! short outputs are left untouched.

const std = @import("std");
const mini = @import("mini");
const History = mini.history_mod.History;
const proto = mini.proto;

fn makeLongOutput() ![]u8 {
    const alloc = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);
    var i: usize = 0;
    while (i < 60) : (i += 1) {
        try buf.appendSlice(alloc, "line of tool output\n");
    }
    return buf.toOwnedSlice(alloc);
}

test "issue4: aged tool_result above threshold is masked" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Act 1: a long tool output (60 lines) + a short one.
    const long_out = try makeLongOutput();
    defer alloc.free(long_out);
    const results1 = [_]proto.ToolResult{
        .{ .tool_use_id = "call_long", .content = long_out, .is_error = false },
        .{ .tool_use_id = "call_short", .content = "ok\n", .is_error = false },
    };
    try h.addToolResults(&results1);

    // Act 2 (retained tail): a fresh tool result.
    const results2 = [_]proto.ToolResult{
        .{ .tool_use_id = "call_recent", .content = "recent output\n", .is_error = false },
    };
    try h.addToolResults(&results2);

    // History: [user(tool_results act1), user(tool_results act2)] → len 2.
    try std.testing.expect(h.len() == 2);

    // Mask with retention_turns=1 (keep only the last message raw), threshold 30 lines.
    try h.maskOlderObservations(1, 30);

    // The aged message (index 0) should have its long output masked, short kept.
    const aged = h.messages()[0];
    var saw_mask = false;
    var saw_short = false;
    for (aged.content) |block| {
        if (block != .tool_result) continue;
        if (std.mem.eql(u8, block.tool_result.tool_use_id, "call_long")) {
            try std.testing.expect(std.mem.indexOf(u8, block.tool_result.content, "[Output truncated:") != null);
            try std.testing.expect(block.tool_result.content.len < long_out.len);
            saw_mask = true;
        }
        if (std.mem.eql(u8, block.tool_result.tool_use_id, "call_short")) {
            try std.testing.expectEqualStrings("ok\n", block.tool_result.content);
            saw_short = true;
        }
    }
    try std.testing.expect(saw_mask);
    try std.testing.expect(saw_short);

    // The retained tail (index 1) must be untouched.
    const recent = h.messages()[1];
    for (recent.content) |block| {
        if (block != .tool_result) continue;
        try std.testing.expectEqualStrings("recent output\n", block.tool_result.content);
    }
}

test "issue4: no-op when history shorter than retention window" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    const results = [_]proto.ToolResult{
        .{ .tool_use_id = "c1", .content = "short\n", .is_error = false },
    };
    try h.addToolResults(&results);

    // retention_turns=5 > len=1 → no-op, no crash.
    try h.maskOlderObservations(5, 30);
    try std.testing.expect(h.len() == 1);
    for (h.messages()[0].content) |block| {
        if (block != .tool_result) continue;
        try std.testing.expectEqualStrings("short\n", block.tool_result.content);
    }
}

test "issue4: short output below threshold is not masked even when aged" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    const long_out = try makeLongOutput();
    defer alloc.free(long_out);
    const results1 = [_]proto.ToolResult{
        .{ .tool_use_id = "c_long", .content = long_out, .is_error = false },
        .{ .tool_use_id = "c_tiny", .content = "tiny\n", .is_error = false },
    };
    try h.addToolResults(&results1);
    const results2 = [_]proto.ToolResult{
        .{ .tool_use_id = "c_recent", .content = "recent\n", .is_error = false },
    };
    try h.addToolResults(&results2);

    try h.maskOlderObservations(1, 30);

    for (h.messages()[0].content) |block| {
        if (block != .tool_result) continue;
        if (std.mem.eql(u8, block.tool_result.tool_use_id, "c_tiny")) {
            // 1 line <= 30 threshold → untouched.
            try std.testing.expectEqualStrings("tiny\n", block.tool_result.content);
        }
    }
}