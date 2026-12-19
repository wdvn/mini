//! history/compact.zig — Compaction and MemAct reactive context compression for History.

const std = @import("std");
const proto = @import("../protocol.zig");
const main = @import("../../main.zig");
const utils = @import("../utils.zig");
const prompts_mod = @import("../prompts.zig");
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
    self.active_turn_start = if (self.active_turn_start >= drop) self.active_turn_start - drop else 0;

    if (!utils.isSubagent()) main.stderrPrint("[history] Compacted: kept {d}/{d} messages\n", .{ keep, n });
}

/// Checks whether history has exceeded the compaction threshold.
pub fn needsCompaction(self: *const History) bool {
    return self.msgs.items.len > self.max_messages;
}

/// PSEUDOCODE:
/// 1. Resolve anchor = active_turn_start if within bounds else 0.
/// 2. Free messages in [0..anchor] and [anchor+1..len].
/// 3. Move msgs[anchor] to msgs[0], shrink len to 1, reset active_turn_start = 0.
fn preserveActivePromptAndDropRest(self: *History) usize {
    const n = self.msgs.items.len;
    const anchor: usize = if (self.active_turn_start < n) self.active_turn_start else 0;
    const dropped = n - 1;

    for (self.msgs.items[0..anchor]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);
    for (self.msgs.items[anchor + 1 ..]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);
    if (anchor > 0) {
        self.msgs.items[0] = self.msgs.items[anchor];
    }
    self.msgs.items.len = 1;
    self.active_turn_start = 0;
    return dropped;
}

/// Resets history: retains the active turn's prompt and inserts summary.
pub fn compactWithSummary(self: *History, summary: []const u8) !void {
    if (self.msgs.items.len <= 1) return;

    const summary_copy = try self.alloc.dupe(u8, summary);
    errdefer self.alloc.free(summary_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_copy };

    _ = preserveActivePromptAndDropRest(self);
    try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .summarized });

    if (!utils.isSubagent()) main.stderrPrint("\n[history] Memory cleaned and context summary saved.\n", .{});
}

/// Compact according to MemAct logic: PRESERVES active turn's user prompt at index 0,
/// places summary message at index 1, and DROPS the rest.
pub fn compactMemAct(self: *History, act_id: usize, summary: []const u8) !void {
    // No-op: nothing to compact (haven't progressed past original prompt)
    if (self.msgs.items.len <= 1) return;

    const summary_text = try std.fmt.allocPrint(self.alloc, prompts_mod.memact_context_summary_fmt, .{summary});
    errdefer self.alloc.free(summary_text);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_text };

    // Update compaction act mark
    self.last_compaction_act_id = act_id;

    // If msgs[1] is summary from previous compaction -> replace; otherwise -> insert new.
    const replace_old_summary = self.msgs.items[1].tier == .summarized;

    // Free all messages except the active turn's initial user prompt (moved to index 0)
    const dropped = preserveActivePromptAndDropRest(self);

    // Create summary message. Role must be .user so Claude API does not reject
    // with 400 "first message must be user" (old session legacy compaction format).
    const summary_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };
    try self.msgs.append(self.alloc, summary_msg);

    if (!utils.isSubagent()) main.stderrPrint("\n[history] Context compacted (MemAct): preserved active prompt (index 0), {s} summary at index 1, dropped {d} messages.\n", .{ if (replace_old_summary) "replaced" else "inserted", dropped });
}

fn hasToolResultBlock(msg: proto.Message) bool {
    for (msg.content) |cb| {
        if (cb == .tool_result) return true;
    }
    return false;
}

/// Execution plan for phase compression: identifies dropped prefix/middle ranges,
/// optional active-turn anchor prompt to keep at index 0, and aligned tail start.
pub const PhaseCompressionPlan = struct {
    prefix_end: usize,
    keep_anchor: ?usize,
    mid_start: usize,
    mid_end: usize,
    tail_start: usize,
    dropped_count: usize,
};

/// PSEUDOCODE:
/// 1. Resolve anchor = active_turn_start if within bounds else 0.
/// 2. Compute naive tail_start = n -| keep_tail.
/// 3. If tail_start <= anchor:
///    - If anchor > 0, compress prior turns [0..anchor] and keep [anchor..n].
///    - Else (anchor == 0 and n <= keep_head + keep_tail), nothing to compress.
/// 4. Otherwise align tail_start backward (down to anchor + 1) so tail never starts on tool_result.
///    If aligning shrinks mid range to empty, drop prior turns [0..anchor] if anchor > 0 else no-op.
pub fn planPhaseCompression(self: *const History, keep_head: usize, keep_tail: usize) PhaseCompressionPlan {
    const n = self.msgs.items.len;
    const noop = PhaseCompressionPlan{
        .prefix_end = 0,
        .keep_anchor = null,
        .mid_start = 0,
        .mid_end = 0,
        .tail_start = n,
        .dropped_count = 0,
    };
    if (n == 0) return noop;

    const anchor: usize = if (self.active_turn_start < n) self.active_turn_start else 0;
    const min_tail_when_anchored: usize = if (anchor > 0) anchor + 1 else keep_head;
    var tail_start: usize = if (n > keep_tail) n - keep_tail else 0;

    if (tail_start > min_tail_when_anchored) {
        while (tail_start > min_tail_when_anchored and hasToolResultBlock(self.msgs.items[tail_start])) {
            tail_start -= 1;
        }
        // If aligned tail still sits on a tool_result at the boundary, advance forward.
        if (hasToolResultBlock(self.msgs.items[tail_start])) {
            while (tail_start < n and hasToolResultBlock(self.msgs.items[tail_start])) {
                tail_start += 1;
            }
            if (tail_start >= n) return noop;
        }
        if (tail_start > min_tail_when_anchored) {
            const drop_mid = tail_start - min_tail_when_anchored;
            // Guard: if the only message dropped would be an already-summarized
            // message (e.g. parallel or back-to-back `compress_done` calls), do
            // nothing so we never clobber the previous summary.
            if (anchor == 0 and drop_mid == 1 and self.msgs.items[min_tail_when_anchored].tier == .summarized) {
                return noop;
            }
            return .{
                .prefix_end = anchor,
                .keep_anchor = if (anchor > 0 or keep_head > 0) anchor else null,
                .mid_start = min_tail_when_anchored,
                .mid_end = tail_start,
                .tail_start = tail_start,
                .dropped_count = anchor + drop_mid,
            };
        }
    }

    // Active turn is shorter than keep_tail: compress prior completed turns [0..anchor].
    // Guard: if the entire prefix [0..anchor] is already a single `.summarized` message,
    // treat as a no-op so duplicate/parallel `compress_done` never clobbers it.
    if (anchor > 0 and !hasToolResultBlock(self.msgs.items[anchor])) {
        if (anchor == 1 and self.msgs.items[0].tier == .summarized) return noop;
        return .{
            .prefix_end = anchor,
            .keep_anchor = null,
            .mid_start = anchor,
            .mid_end = anchor,
            .tail_start = anchor,
            .dropped_count = anchor,
        };
    }

    return noop;
}

/// Phase compression (issue #11 / #50): keep the active turn's user prompt and
/// an aligned tail of the last `keep_tail` messages, replacing dropped prior/middle
/// messages with a single `[Phase Summary]` user message.
/// Layer 3 boundary compaction (proposal §7.2).
///
/// Unlike `compressPhase`, the boundary is **given**, not re-derived: the caller
/// already ran `compaction.planCompaction`, which applies the turn/token floors
/// and the snap-to-user-turn rule. Re-planning here would let a second, different
/// boundary be chosen and break the §12 acceptance criterion that the verbatim
/// tail after the boundary is byte-identical before and after compaction.
///
/// Layout produced:
///     [summary (.user, .summarized)] [boundary..n verbatim]
///
/// The original prompt is *inside* the verbatim tail when the plan anchored on
/// it, so it survives untouched.
pub fn compactAtBoundary(self: *History, boundary: usize, summary: []const u8) !void {
    const n = self.msgs.items.len;
    if (boundary == 0 or boundary > n) return;

    const summary_copy = try self.alloc.dupe(u8, summary);
    errdefer self.alloc.free(summary_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_copy };
    const sum_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };

    // Free only what is being replaced by the summary.
    for (self.msgs.items[0..boundary]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);

    // Shift the verbatim tail left by one slot to make room for the summary.
    const tail_len = n - boundary;
    std.mem.copyForwards(proto.Message, self.msgs.items[1 .. 1 + tail_len], self.msgs.items[boundary..n]);
    self.msgs.items[0] = sum_msg;
    self.msgs.items.len = 1 + tail_len;
    self.active_turn_start = 1;
}

/// Apply a Layer 3 `compaction.Plan` verbatim without re-deriving boundaries.
/// - When `plan.keep_anchor == null`: `[summary][tail_start..n]`.
/// - When `plan.keep_anchor == anchor`: `[msgs[anchor]][summary][tail_start..n]`.
pub fn compactAtPlan(self: *History, plan: compaction_mod.Plan, summary: []const u8) !void {
    if (plan.dropped == 0) return;
    const n = self.msgs.items.len;
    const anchor = plan.keep_anchor orelse {
        try compactAtBoundary(self, plan.tail_start, summary);
        return;
    };
    if (anchor >= n or plan.tail_start > n or plan.dropped_prefix_end > anchor or plan.dropped_mid_end > plan.tail_start) {
        return;
    }

    const summary_copy = try self.alloc.dupe(u8, summary);
    errdefer self.alloc.free(summary_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_copy };
    const sum_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };

    const anchor_msg = self.msgs.items[anchor];
    for (self.msgs.items[0..plan.dropped_prefix_end]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);
    for (self.msgs.items[plan.dropped_mid_start..plan.dropped_mid_end]) |msg| types.History.freeContentBlocks(self.alloc, msg.content);

    const tail_len = n - plan.tail_start;
    std.mem.copyForwards(proto.Message, self.msgs.items[2 .. 2 + tail_len], self.msgs.items[plan.tail_start..n]);
    self.msgs.items[0] = anchor_msg;
    self.msgs.items[1] = sum_msg;
    self.msgs.items.len = 2 + tail_len;
    self.active_turn_start = 0;
}

pub fn compressPhase(self: *History, keep_head: usize, keep_tail: usize, summary: []const u8) !void {
    const n = self.msgs.items.len;
    const plan = planPhaseCompression(self, keep_head, keep_tail);
    if (plan.dropped_count == 0) return;

    const summary_copy = try self.alloc.dupe(u8, summary);
    errdefer self.alloc.free(summary_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = summary_copy };
    const sum_msg = proto.Message{ .role = .user, .content = blocks, .tier = .summarized };

    const tail_len = n - plan.tail_start;

    if (plan.keep_anchor) |anchor| {
        const anchor_msg = self.msgs.items[anchor];
        for (self.msgs.items[0..plan.prefix_end]) |msg| {
            types.History.freeContentBlocks(self.alloc, msg.content);
        }
        for (self.msgs.items[plan.mid_start..plan.mid_end]) |msg| {
            types.History.freeContentBlocks(self.alloc, msg.content);
        }
        std.mem.copyForwards(proto.Message, self.msgs.items[2 .. 2 + tail_len], self.msgs.items[plan.tail_start..n]);
        self.msgs.items[0] = anchor_msg;
        self.msgs.items[1] = sum_msg;
        self.msgs.items.len = 2 + tail_len;
        self.active_turn_start = 0;
    } else {
        for (self.msgs.items[0..plan.prefix_end]) |msg| {
            types.History.freeContentBlocks(self.alloc, msg.content);
        }
        std.mem.copyForwards(proto.Message, self.msgs.items[1 .. 1 + tail_len], self.msgs.items[plan.tail_start..n]);
        self.msgs.items[0] = sum_msg;
        self.msgs.items.len = 1 + tail_len;
        self.active_turn_start = 1;
    }

    const kept_head: usize = if (plan.keep_anchor != null) 1 else 0;
    if (!utils.isSubagent()) main.stderrPrint("\n[history] compressPhase: kept {d} head + summary + {d} tail, dropped {d} raw messages.\n", .{ kept_head, tail_len, plan.dropped_count });
}

// ---------------------------------------------------------------------------
// Layer 3 boundary compaction tests (proposal §12 acceptance criteria)
// ---------------------------------------------------------------------------

const clearing_mod = @import("clearing.zig");
const compaction_mod = @import("compaction.zig");

fn p2Est(ctx: *anyopaque, text: []const u8) u64 {
    _ = ctx;
    return @intCast(text.len / 4);
}

fn p2BuildTurns(h: *History, alloc: std.mem.Allocator, turns: usize, body_len: usize) !void {
    var t: usize = 0;
    while (t < turns) : (t += 1) {
        const u_text = try std.fmt.allocPrint(alloc, "user turn number {d}", .{t});
        const ub = try alloc.alloc(proto.ContentBlock, 1);
        ub[0] = .{ .text = u_text };
        try h.msgs.append(alloc, .{ .role = .user, .content = ub });

        const padded = try alloc.alloc(u8, body_len);
        @memset(padded, 'x');
        const prefix = try std.fmt.allocPrint(alloc, "assistant turn {d} ", .{t});
        @memcpy(padded[0..prefix.len], prefix);
        alloc.free(prefix);
        const ab = try alloc.alloc(proto.ContentBlock, 1);
        ab[0] = .{ .text = padded };
        try h.msgs.append(alloc, .{ .role = .assistant, .content = ab });
    }
}

test "§12: the verbatim tail is byte-identical before and after boundary compaction" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try p2BuildTurns(&h, alloc, 8, 200);

    const cfg = compaction_mod.Config{ .keep_recent_min_turns = 3, .keep_recent_tokens = 0, .summary_max_tokens = 8_000 };
    const plan = compaction_mod.planCompaction(&h, cfg, p2Est, undefined);
    try std.testing.expect(plan.dropped > 0);

    // Snapshot every surviving message's text, msg by msg.
    const tail_snapshot = h.msgs.items[plan.tail_start..];
    const tail_msgs = try alloc.dupe(proto.Message, tail_snapshot);
    defer alloc.free(tail_msgs);
    const texts = try alloc.alloc([]const u8, tail_msgs.len);
    defer alloc.free(texts);
    for (tail_msgs, 0..) |msg, i| {
        try std.testing.expect(msg.content.len == 1);
        try std.testing.expect(msg.content[0] == .text);
        texts[i] = msg.content[0].text;
    }

    try compactAtBoundary(&h, plan.tail_start, "SUMMARY REPLACING THE HEAD");

    // Layout: [summary][verbatim tail...]
    try std.testing.expectEqual(@as(usize, 1) + tail_msgs.len, h.msgs.items.len);
    for (texts, 0..) |want, i| {
        const msg = h.msgs.items[1 + i];
        try std.testing.expectEqual(tail_msgs[i].role, msg.role);
        try std.testing.expect(msg.content.len == 1);
        try std.testing.expect(msg.content[0] == .text);
        try std.testing.expectEqualStrings(want, msg.content[0].text);
    }
}

test "§12: boundary compaction replaces the head with one summarized user message" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try p2BuildTurns(&h, alloc, 6, 100);

    try compactAtBoundary(&h, 4, "the summary");

    try std.testing.expect(h.msgs.items[0].role == .user);
    try std.testing.expect(h.msgs.items[0].tier != null);
    try std.testing.expect(h.msgs.items[0].tier.? == .summarized);
    try std.testing.expectEqualStrings("the summary", h.msgs.items[0].content[0].text);
}

test "boundary compaction is a no-op at boundary 0" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try p2BuildTurns(&h, alloc, 3, 50);

    const len_before = h.msgs.items.len;
    try compactAtBoundary(&h, 0, "nope");
    try std.testing.expectEqual(len_before, h.msgs.items.len);
}

test "compressPhase back-to-back call is a no-op and preserves the first summary (anchored prior turns)" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Prior completed turns (0..3)
    try h.addUser("prior turn 1");
    try h.addAssistantText("prior reply 1");
    try h.addUser("prior turn 2");
    try h.addAssistantText("prior reply 2");

    // Active turn (shorter than keep_tail = 4)
    h.markActiveTurnStart();
    try h.addUser("active goal");
    try h.addAssistantText("calling compress_done twice in parallel");

    // 1st compress_done compresses prior turns [0..4] into msgs[0] (.summarized), active_turn_start = 1.
    try compressPhase(&h, 1, 4, "first summary: prior findings");
    try std.testing.expectEqual(@as(usize, 3), h.msgs.items.len);
    try std.testing.expectEqualStrings("first summary: prior findings", h.msgs.items[0].content[0].text);
    try std.testing.expectEqual(@as(usize, 1), h.active_turn_start);

    // 2nd parallel/back-to-back compress_done must be a no-op, not overwrite msgs[0].
    const plan2 = planPhaseCompression(&h, 1, 4);
    try std.testing.expectEqual(@as(usize, 0), plan2.dropped_count);
    try compressPhase(&h, 1, 4, "second summary that would clobber");
    try std.testing.expectEqual(@as(usize, 3), h.msgs.items.len);
    try std.testing.expectEqualStrings("first summary: prior findings", h.msgs.items[0].content[0].text);
    try std.testing.expectEqualStrings("active goal", h.msgs.items[1].content[0].text);
}

test "compressPhase back-to-back call is a no-op and preserves the first summary (anchor 0 middle)" {
    const alloc = std.testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Single turn at anchor = 0 with 8 messages
    try h.addUser("active goal");
    try h.addAssistantText("m1");
    try h.addUser("m2");
    try h.addAssistantText("m3");
    try h.addUser("m4");
    try h.addAssistantText("m5");
    try h.addUser("m6");
    try h.addAssistantText("m7");

    // 1st compress_done (keep_head = 1, keep_tail = 4) drops m1..m3 -> [active goal, sum1, m4, m5, m6, m7].
    try compressPhase(&h, 1, 4, "first phase summary");
    try std.testing.expectEqual(@as(usize, 6), h.msgs.items.len);
    try std.testing.expectEqualStrings("first phase summary", h.msgs.items[1].content[0].text);

    // 2nd parallel/back-to-back compress_done would only drop sum1 -> must be a no-op.
    const plan2 = planPhaseCompression(&h, 1, 4);
    try std.testing.expectEqual(@as(usize, 0), plan2.dropped_count);
    try compressPhase(&h, 1, 4, "second summary that would clobber");
    try std.testing.expectEqual(@as(usize, 6), h.msgs.items.len);
    try std.testing.expectEqualStrings("first phase summary", h.msgs.items[1].content[0].text);
}
