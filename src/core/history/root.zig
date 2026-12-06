//! history/root.zig — Modular conversation history package root for mini-agent.
//!
//! Submodules:
//!   - `types`: History struct definition, memory management, content cloning.
//!   - `append`: Message appending, image blocks, error observations, rollback.
//!   - `compact`: Auto-compaction, summary compaction, and MemAct context compression.
//!   - `clearing`: Layer 1 proactive tool-result clearing (layered context proposal).
//!   - `compaction`: Layer 3 boundary/threshold compaction with circuit breaker.
//!   - `compat`: Claude and OpenAI protocol compatibility sanitizers.
//!   - `backup`: Serialization and file backup/restore.

const std = @import("std");
const proto = @import("../protocol.zig");
const main = @import("../../main.zig");

pub const types = @import("types.zig");
pub const backup = @import("backup.zig");
pub const append = @import("append.zig");
pub const compact = @import("compact.zig");
pub const compat = @import("compat.zig");
pub const clearing = @import("clearing.zig");
pub const microcompact = @import("microcompact.zig");
pub const compaction = @import("compaction.zig");

// Re-exports
pub const History = types.History;
pub const DEFAULT_MAX_MESSAGES = types.DEFAULT_MAX_MESSAGES;

test "compactMemAct preserves msgs[0], puts .user/.summarized summary at index 1, drops all following" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("original prompt");
    try h.addAssistantText("reply 1");
    try h.addUser("question 2");
    try h.addAssistantText("reply 2");
    try h.addUser("question 3");
    try h.addAssistantText("reply 3");

    try h.compactMemAct(7, "context summary");

    // Only original prompt + summary remain
    try std.testing.expectEqual(@as(usize, 2), h.msgs.items.len);

    // msgs[0] intact: role .user, text original prompt
    try std.testing.expect(h.msgs.items[0].role == .user);
    try std.testing.expectEqualStrings("original prompt", h.msgs.items[0].content[0].text);

    // Summary at index 1: role .user (Claude-compatible), tier .summarized, prefixed
    try std.testing.expect(h.msgs.items[1].role == .user);
    try std.testing.expect(h.msgs.items[1].tier == .summarized);
    try std.testing.expectEqualStrings("[MemAct Context Summary]\ncontext summary", h.msgs.items[1].content[0].text);

    try std.testing.expect(h.last_compaction_act_id == 7);
}

test "second compactMemAct cumulatively aggregates: replaces old summary, msgs[0] intact, no leak" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("original prompt");
    try h.addAssistantText("reply 1");
    try h.addUser("question 2");
    try h.addAssistantText("reply 2");

    // Compact 1: remaining [original prompt, summary v1]
    try h.compactMemAct(3, "summary v1");
    try std.testing.expectEqual(@as(usize, 2), h.msgs.items.len);

    // Add new turns and compact 2nd time: old summary is replaced
    try h.addUser("question 3");
    try h.addAssistantText("reply 3");
    try h.compactMemAct(9, "summary v2 merged");

    try std.testing.expectEqual(@as(usize, 2), h.msgs.items.len);

    // msgs[0] remains intact across both compactions
    try std.testing.expect(h.msgs.items[0].role == .user);
    try std.testing.expectEqualStrings("original prompt", h.msgs.items[0].content[0].text);

    // msgs[1] is NEW summary (replaces old summary which was properly freed)
    try std.testing.expect(h.msgs.items[1].role == .user);
    try std.testing.expect(h.msgs.items[1].tier == .summarized);
    try std.testing.expectEqualStrings("[MemAct Context Summary]\nsummary v2 merged", h.msgs.items[1].content[0].text);

    try std.testing.expect(h.last_compaction_act_id == 9);
}

test "compactMemAct no-op when history is too short (original prompt only or empty)" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("a");
    try h.compactMemAct(5, "sum");
    try std.testing.expectEqual(@as(usize, 1), h.msgs.items.len);
    try std.testing.expectEqualStrings("a", h.msgs.items[0].content[0].text);
    try std.testing.expect(h.last_compaction_act_id == 0); // checkpoint not updated

    // Empty history -> no-op
    var h2 = History.init(alloc);
    defer h2.deinit();
    try h2.compactMemAct(2, "sum");
    try std.testing.expectEqual(@as(usize, 0), h2.msgs.items.len);
    try std.testing.expect(h2.last_compaction_act_id == 0);
}

test "ensureClaudeCompatible changes role of first assistant message and returns correct bool" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // No fix needed: empty history
    try std.testing.expect(h.ensureClaudeCompatible() == false);

    // Old session legacy compacted: msgs[0].role == .assistant
    try h.addAssistantText("old summary assistant-first");
    try h.addUser("new question");

    try std.testing.expect(h.ensureClaudeCompatible() == true);
    try std.testing.expect(h.msgs.items[0].role == .user);
    // Content untouched
    try std.testing.expectEqualStrings("old summary assistant-first", h.msgs.items[0].content[0].text);
    try std.testing.expect(h.msgs.items[1].role == .user);

    // Second call: msgs[0] is already .user -> no fix, returns false
    try std.testing.expect(h.ensureClaudeCompatible() == false);
    try std.testing.expect(h.msgs.items[0].role == .user);
}

test "ensureOpenAICompatible safely converts orphan tool_result to text" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Add 1 orphan tool_result (without preceding assistant tool_use)
    const blocks = try alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .tool_result = .{
        .tool_use_id = try alloc.dupe(u8, "call_orphan_123"),
        .content = try alloc.dupe(u8, "output of orphan tool"),
        .is_error = false,
    } };
    try h.msgs.append(alloc, .{ .role = .user, .content = blocks });

    try std.testing.expect(h.ensureOpenAICompatible() == true);
    try std.testing.expect(h.msgs.items[0].content[0] == .text);
    try std.testing.expect(std.mem.indexOf(u8, h.msgs.items[0].content[0].text, "output of orphan tool") != null);

    // Run 2: already text, no modification
    try std.testing.expect(h.ensureOpenAICompatible() == false);
}

test "ensureOpenAICompatible safely converts orphan tool_use to text" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Add 1 orphan tool_use (without succeeding user tool_result)
    const blocks = try alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_orphan_456"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"cmd\":\"ls\"}"),
    } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = blocks });

    try std.testing.expect(h.ensureOpenAICompatible() == true);
    try std.testing.expect(h.msgs.items[0].content[0] == .text);
    const converted = h.msgs.items[0].content[0].text;
    try std.testing.expect(std.mem.indexOf(u8, converted, "[Tool Call:") == null);
    try std.testing.expect(std.mem.indexOf(u8, converted, "bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, converted, "{\"cmd\":\"ls\"}") != null);

    // Run 2: already text, no modification
    try std.testing.expect(h.ensureOpenAICompatible() == false);
}

test "addAssistantResponse drops thinking blocks when drop_thinking is true" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try std.testing.expect(h.drop_thinking == true);

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    const think_slice = try alloc.dupe(u8, "internal reasoning trace");
    try resp.content.append(alloc, .{ .thinking = .{ .thinking = think_slice, .signature = "" } });

    const text_slice = try alloc.dupe(u8, "Public response text");
    try resp.content.append(alloc, .{ .text = text_slice });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);
    try std.testing.expectEqual(@as(usize, 1), h.msgs.items.len);

    const msg = h.msgs.items[0];
    try std.testing.expect(msg.role == .assistant);
    // Only 1 content block should remain (text only, thinking was dropped)
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    try std.testing.expect(msg.content[0] == .text);
    try std.testing.expectEqualStrings("Public response text", msg.content[0].text);
}

test "addAssistantResponse strips inline thinking tags from text when drop_thinking is true" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    const text_slice = try alloc.dupe(u8, "<think>embedded thought</think>Here is the clean text");
    try resp.content.append(alloc, .{ .text = text_slice });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);
    try std.testing.expectEqual(@as(usize, 1), h.msgs.items.len);

    const msg = h.msgs.items[0];
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    try std.testing.expect(msg.content[0] == .text);
    try std.testing.expectEqualStrings("Here is the clean text", msg.content[0].text);
}

test "addAssistantResponse preserves thinking blocks when drop_thinking is false" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    h.drop_thinking = false;

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    const think_slice = try alloc.dupe(u8, "preserved reasoning");
    try resp.content.append(alloc, .{ .thinking = .{ .thinking = think_slice, .signature = "" } });

    const text_slice = try alloc.dupe(u8, "Public answer");
    try resp.content.append(alloc, .{ .text = text_slice });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);
    try std.testing.expectEqual(@as(usize, 1), h.msgs.items.len);

    const msg = h.msgs.items[0];
    // Both thinking and text are preserved
    try std.testing.expectEqual(@as(usize, 2), msg.content.len);
    try std.testing.expect(msg.content[0] == .thinking);
    try std.testing.expectEqualStrings("preserved reasoning", msg.content[0].thinking.thinking);
    try std.testing.expect(msg.content[1] == .text);
    try std.testing.expectEqualStrings("Public answer", msg.content[1].text);
}

test "addAssistantResponse retains tool_use and drops thinking" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    var resp = proto.Response.init(alloc);
    defer resp.deinit();

    const think_slice = try alloc.dupe(u8, "thinking before tool");
    try resp.content.append(alloc, .{ .thinking = .{ .thinking = think_slice, .signature = "" } });

    const id_slice = try alloc.dupe(u8, "call_123");
    const name_slice = try alloc.dupe(u8, "bash");
    const json_slice = try alloc.dupe(u8, "{\"cmd\":\"pwd\"}");
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = id_slice,
        .name = name_slice,
        .input_json = json_slice,
    } });

    const added = try h.addAssistantResponse(&resp);
    try std.testing.expect(added);
    try std.testing.expectEqual(@as(usize, 1), h.msgs.items.len);

    const msg = h.msgs.items[0];
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    try std.testing.expect(msg.content[0] == .tool_use);
    try std.testing.expectEqualStrings("bash", msg.content[0].tool_use.name);
}

fn appendTestToolPair(h: *History, call_id: []const u8, tool_name: []const u8, result_text: []const u8) !void {
    const tu_blocks = try h.alloc.alloc(proto.ContentBlock, 1);
    tu_blocks[0] = .{ .tool_use = .{
        .id = try h.alloc.dupe(u8, call_id),
        .name = try h.alloc.dupe(u8, tool_name),
        .input_json = try h.alloc.dupe(u8, "{}"),
    } };
    try h.msgs.append(h.alloc, .{ .role = .assistant, .content = tu_blocks, .tier = .recent });

    const tr_blocks = try h.alloc.alloc(proto.ContentBlock, 1);
    tr_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try h.alloc.dupe(u8, call_id),
        .content = try h.alloc.dupe(u8, result_text),
        .is_error = false,
    } };
    try h.msgs.append(h.alloc, .{ .role = .user, .content = tr_blocks, .tier = .recent });
}

test "compressPhase aligns keep_tail so it never leaves an orphaned tool_result" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("active task");
    try appendTestToolPair(&h, "call_1", "bash", "output 1");
    try appendTestToolPair(&h, "call_2", "bash", "output 2");
    try appendTestToolPair(&h, "call_3", "bash", "output 3");

    // n = 7, keep_tail = 3 -> naive cut at index 4 lands on tool_result(call_2);
    // aligned cut must back up to index 3 (assistant tool_use call_2).
    try h.compressPhase(1, 3, "phase summary");

    // Clean history must have zero orphaned tool_use/tool_result blocks
    try std.testing.expect(h.ensureOpenAICompatible() == false);
    try std.testing.expectEqual(@as(usize, 6), h.msgs.items.len);
    try std.testing.expectEqualStrings("active task", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("phase summary", h.msgs.items[1].content[0].text);
    try std.testing.expect(h.msgs.items[2].role == .assistant);
    try std.testing.expect(h.msgs.items[2].content[0] == .tool_use);
    try std.testing.expectEqualStrings("call_2", h.msgs.items[2].content[0].tool_use.id);
}

test "compressPhase preserves active_turn_start prompt and drops stale msgs[0] in multi-turn session" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Turn 1 (old, already completed)
    try h.addUser("old task");
    try h.addAssistantText("old reply");

    // Turn 2 (active)
    h.markActiveTurnStart();
    try h.addUser("active task");
    try appendTestToolPair(&h, "call_1", "bash", "output 1");
    try appendTestToolPair(&h, "call_2", "bash", "output 2");

    try h.compressPhase(1, 2, "mid-turn summary");

    try std.testing.expectEqualStrings("active task", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("mid-turn summary", h.msgs.items[1].content[0].text);
    try std.testing.expectEqual(@as(usize, 0), h.active_turn_start);
    try std.testing.expect(h.ensureOpenAICompatible() == false);
}

test "compressPhase compresses prior turns when active_turn_start is within keep_tail" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Turn 1 & 2 (old)
    try h.addUser("old task 1");
    try h.addAssistantText("old reply 1");
    try h.addUser("old task 2");
    try h.addAssistantText("old reply 2");

    // Turn 3 (active, shorter than keep_tail)
    h.markActiveTurnStart();
    try h.addUser("active task");
    try h.addAssistantText("working");

    try h.compressPhase(1, 4, "prior turns summary");

    try std.testing.expectEqual(@as(usize, 3), h.msgs.items.len);
    try std.testing.expectEqualStrings("prior turns summary", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("active task", h.msgs.items[1].content[0].text);
    try std.testing.expectEqualStrings("working", h.msgs.items[2].content[0].text);
    try std.testing.expectEqual(@as(usize, 1), h.active_turn_start);
}

test "compactMemAct preserves active_turn_start prompt instead of stale msgs[0]" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("old task");
    try h.addAssistantText("old reply");

    h.markActiveTurnStart();
    try h.addUser("active task");
    try h.addAssistantText("step 1");
    try h.addUser("follow up");

    try h.compactMemAct(11, "memact summary");

    try std.testing.expectEqual(@as(usize, 2), h.msgs.items.len);
    try std.testing.expectEqualStrings("active task", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("[MemAct Context Summary]\nmemact summary", h.msgs.items[1].content[0].text);
    try std.testing.expectEqual(@as(usize, 0), h.active_turn_start);
}

test "compactWithSummary preserves active_turn_start prompt instead of stale msgs[0]" {
    main.g_io = std.testing.io;
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("old task");
    try h.addAssistantText("old reply");

    h.markActiveTurnStart();
    try h.addUser("active task");
    try h.addAssistantText("step 1");

    try h.compactWithSummary("legacy summary");

    try std.testing.expectEqual(@as(usize, 2), h.msgs.items.len);
    try std.testing.expectEqualStrings("active task", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("legacy summary", h.msgs.items[1].content[0].text);
    try std.testing.expectEqual(@as(usize, 0), h.active_turn_start);
}

test {
    _ = types;
    _ = backup;
    _ = append;
    _ = compact;
    _ = compat;
}
