//! history/compact.zig — Compaction and MemAct reactive context compression for History.

const std = @import("std");
const proto = @import("../protocol.zig");
const main = @import("../../main.zig");
const utils = @import("../utils.zig");
const types = @import("types.zig");
const History = types.History;

/// Compact: retains only the recent half of messages.
/// Always keeps an even pair (user + assistant) to maintain conversation structure.
pub fn compact(self: *History) void {
    const n = self.msgs.items.len;
    if (n <= 2) return;

    // Keep latter half, rounded down to even count
    const keep = (n / 2) & ~@as(usize, 1);
    const drop = n - keep;

    // Free discarded messages
    for (self.msgs.items[0..drop]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);

    // Shift left
    std.mem.copyForwards(proto.Message, self.msgs.items[0..keep], self.msgs.items[drop..]);
    self.msgs.items.len = keep;

    if (!utils.isSubagent()) main.stderrPrint("[history] Compacted: kept {d}/{d} messages\n", .{ keep, n });
}

/// Checks whether history has exceeded the compaction threshold.
pub fn needsCompaction(self: *const History) bool {
    return self.msgs.items.len > self.max_messages;
}

/// Resets history: retains first message and inserts summary.
pub fn compactWithSummary(self: *History, summary: []const u8) !void {
    if (self.msgs.items.len <= 1) return;

    // Free messages from index 1 onwards
    for (self.msgs.items[1..]) |msg| {
        types.History.freeContentBlocks(self.alloc, msg.content);
    }

    self.msgs.items.len = 1;

    const summary_copy = try self.alloc.dupe(u8, summary);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = summary_copy };
    try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .summarized });

    if (!utils.isSubagent()) main.stderrPrint("\n[history] Memory cleaned and context summary saved.\n", .{});
}

/// Compact according to MemAct logic: PRESERVES msgs.items[0] (original user prompt),
/// places summary message at index 1, and DROPS the rest.
pub fn compactMemAct(self: *History, act_id: usize, summary: []const u8) !void {
    // No-op: nothing to compact (haven't progressed past original prompt)
    if (self.msgs.items.len <= 1) return;

    // Update compaction act mark
    self.last_compaction_act_id = act_id;

    // If msgs[1] is summary from previous compaction -> replace; otherwise -> insert new.
    const replace_old_summary = self.msgs.items[1].tier == .summarized;

    // Free all messages from index 1 onwards (do not touch msgs[0] — original prompt)
    const dropped = self.msgs.items.len - 1;
    for (self.msgs.items[1..]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);
    self.msgs.items.len = 1;

    // Create summary message. Role must be .user so Claude API does not reject
    // with 400 "first message must be user" (old session legacy compaction format).
    const summary_text = try std.fmt.allocPrint(self.alloc, "[MemAct Context Summary]\n{s}", .{summary});
    errdefer self.alloc.free(summary_text);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_text };
    const summary_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };
    try self.msgs.append(self.alloc, summary_msg);

    if (!utils.isSubagent()) main.stderrPrint("\n[history] Context compacted (MemAct): preserved original prompt (index 0), {s} summary at index 1, dropped {d} messages.\n", .{ if (replace_old_summary) "replaced" else "inserted", dropped });
}

/// Phase compression (issue #11): keep the first `keep_head` messages (system
/// prompt / original user request) and the last `keep_tail` messages (current
/// working window), replacing everything in between with a single
/// `[Phase Summary]` user message.
///
/// This is the model-driven equivalent of what `compactWithSummary` does
/// automatically: the LLM explicitly calls `compress_done` with a one-line
/// summary of a finished phase.  The raw messages are not deleted from disk
/// (they remain in the acts journal), so crash recovery still works.
///
/// `keep_head`: messages from the front to retain (original prompt, etc.).
/// `keep_tail`: messages from the end to retain (current active work).
/// `summary`:  one-line text describing what was accomplished in the dropped range.
pub fn compressPhase(self: *History, keep_head: usize, keep_tail: usize, summary: []const u8) !void {
    const n = self.msgs.items.len;
    // Nothing to compress if the range is already within head+tail
    if (n <= keep_head + keep_tail) return;

    const drop_start = keep_head;
    const drop_count = n - keep_head - keep_tail;

    // Free the dropped messages (everything between head and tail)
    for (self.msgs.items[drop_start .. drop_start + drop_count]) |msg| {
        types.History.freeContentBlocks(self.alloc, msg.content);
    }

    // Shift the tail portion down to fill the gap.
    // copyForwards(T, dest, source) copies source.len items forward.
    std.mem.copyForwards(proto.Message, self.msgs.items[drop_start .. drop_start + keep_tail], self.msgs.items[drop_start + drop_count ..]);
    self.msgs.items.len = keep_head + keep_tail;

    // Insert the summary message at position keep_head (before the tail)
    const summary_copy = try self.alloc.dupe(u8, summary);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = summary_copy };
    const sum_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };
    _ = try self.msgs.insert(self.alloc, keep_head, sum_msg);

    if (!utils.isSubagent()) main.stderrPrint("\n[history] compressPhase: kept {d} head + summary + {d} tail, dropped {d} raw messages.\n", .{ keep_head, keep_tail, drop_count });
}
