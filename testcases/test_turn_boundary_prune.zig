//! testcases/test_turn_boundary_prune.zig — Stateless loop (intermediate trace leak).
//!
//! Issue: after a completed turn, the full intermediate trace
//! (assistant tool_use + user tool_result messages) stayed in History and was
//! re-sent to the provider on the next turn. Fix: `History.compactTurnBoundary`
//! keeps only the original question (msgs[0]) + final assistant answer, with
//! the answer sanitized to text-only blocks (no dangling tool_use).

const std = @import("std");
const mini = @import("mini");
const History = mini.history_mod.History;
const proto = mini.proto;

fn addToolRound(h: *History, alloc: std.mem.Allocator, call_id: []const u8, tool_out: []const u8) !void {
    var resp = proto.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, call_id),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"ls\"}"),
    } });
    _ = try h.addAssistantResponse(&resp);

    const results = [_]proto.ToolResult{
        .{ .tool_use_id = call_id, .content = tool_out, .is_error = false },
    };
    try h.addToolResults(&results);
}

fn addFinalAnswer(h: *History, alloc: std.mem.Allocator, text: []const u8) !void {
    var resp = proto.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .text = try alloc.dupe(u8, text) });
    _ = try h.addAssistantResponse(&resp);
}

test "turn boundary: intermediate trace pruned, question + answer kept" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Turn 1: user question -> 2 tool rounds -> final answer (5 messages).
    try h.addUser("What files are in the repo?");
    try addToolRound(&h, alloc, "call_1", "file_a\nfile_b\n");
    try addToolRound(&h, alloc, "call_2", "README.md\n");
    try addFinalAnswer(&h, alloc, "The repo contains file_a, file_b and README.md.");
    try std.testing.expectEqual(@as(usize, 6), h.len());

    // Simulate the end-of-turn stateless prune.
    h.compactTurnBoundary();

    // Only the original question and the final answer remain.
    const msgs = h.messages();
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    try std.testing.expectEqual(proto.Role.user, msgs[0].role);
    try std.testing.expectEqualStrings("What files are in the repo?", msgs[0].content[0].text);
    try std.testing.expectEqual(proto.Role.assistant, msgs[1].role);
    try std.testing.expectEqualStrings("The repo contains file_a, file_b and README.md.", msgs[1].content[0].text);

    // No tool_use / tool_result blocks anywhere in the retained history.
    for (msgs) |msg| {
        for (msg.content) |block| {
            try std.testing.expect(block != .tool_use);
            try std.testing.expect(block != .tool_result);
        }
    }
}

test "turn boundary: dangling tool_use blocks are stripped from the retained answer" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Turn ends with an assistant message mixing text + a trailing tool_use.
    try h.addUser("Run ls then explain");
    try addToolRound(&h, alloc, "call_1", "a.txt\n");
    var resp = proto.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .text = try alloc.dupe(u8, "Here is the listing.") });
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_2"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"ls -la\"}"),
    } });
    _ = try h.addAssistantResponse(&resp);

    h.compactTurnBoundary();

    const msgs = h.messages();
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    // tool_use must be gone (its tool_result was dropped -> dangling call).
    for (msgs[1].content) |block| {
        try std.testing.expect(block != .tool_use);
    }
    var saw_text = false;
    for (msgs[1].content) |block| {
        if (block == .text and std.mem.eql(u8, block.text, "Here is the listing.")) saw_text = true;
    }
    try std.testing.expect(saw_text);
}

test "turn boundary: incomplete turn (no final answer) keeps its trace" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Turn failed/stalled mid-way: no assistant message with text at the end.
    try h.addUser("Do something long");
    try addToolRound(&h, alloc, "call_1", "partial output\n");

    h.compactTurnBoundary();

    try std.testing.expectEqual(@as(usize, 3), h.len());
}
