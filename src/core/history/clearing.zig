//! history/clearing.zig — Layer 1 proactive tool-result clearing.
//!
//! Replaces the *content* of old `tool_result` blocks with a short placeholder
//! once the live working set crosses a token trigger. The `tool_use` record on
//! the assistant side is never touched, so the model still knows which tool ran
//! with which arguments and can re-run it instead of losing the fact that it ran.
//!
//! Design rules (layered context proposal §5):
//!   - Trigger on measured `usage.input_tokens`, never on turn count.
//!   - Never clear: user messages, assistant reasoning, `tool_use` records, the
//!     last `keep_tool_uses` tool results, and allowlisted tools
//!     (`memory_write`, `plan_update`, `compact`).
//!   - `clear_at_least`: if one pass would free less than the floor, do nothing.
//!     Clearing rewrites the request prefix and therefore busts the prompt cache;
//!     a clear that frees nothing is pure loss.

const std = @import("std");
const proto = @import("../protocol.zig");
const types = @import("types.zig");
const History = types.History;

/// Prefix used to recognise an already-cleared result (idempotency marker).
pub const cleared_marker = "[Old tool result cleared";

pub const default_exclude_tools = "memory_write,plan_update,compact";

pub const Config = struct {
    enabled: bool = false,
    /// Absolute input-token ceiling that arms clearing. 0 disables it.
    trigger_tokens: u64 = 0,
    /// Fraction of `effective_window` that arms clearing. 0 disables it.
    threshold_ratio: f32 = 0.55,
    /// Window used to interpret `threshold_ratio`.
    effective_window: u64 = 128_000,
    /// Number of most-recent tool results that always survive.
    keep_tool_uses: usize = 3,
    /// Minimum tokens a single pass must free, else the pass is a no-op.
    clear_at_least: u64 = 5_000,
    /// Comma-separated tool names whose results are never cleared.
    exclude_tools: []const u8 = default_exclude_tools,
};

/// The threshold actually in force. Ratio and absolute are both honoured; the
/// smaller wins so a small window clears earlier than the absolute number says.
pub fn effectiveThreshold(cfg: Config) u64 {
    const ratio_arm: u64 = if (cfg.threshold_ratio > 0 and cfg.effective_window > 0)
        @intFromFloat(@as(f64, cfg.threshold_ratio) * @as(f64, @floatFromInt(cfg.effective_window)))
    else
        0;
    const abs_arm: u64 = cfg.trigger_tokens;

    if (ratio_arm == 0) return abs_arm;
    if (abs_arm == 0) return ratio_arm;
    return @min(abs_arm, ratio_arm);
}

/// Token estimator callback, kept as a function pointer so this module never
/// depends on the MemAct tokenizer (and stays trivially unit-testable).
pub const Estimator = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, text: []const u8) u64,

    pub fn estimate(self: Estimator, text: []const u8) u64 {
        return self.f(self.ctx, text);
    }
};

fn isCleared(content: []const u8) bool {
    return std.mem.startsWith(u8, content, cleared_marker);
}

/// Extract an offloaded file path embedded by `truncate.smartTruncate`
/// (`full output: <path>]`), if present, so clearing preserves a disk pointer
/// to the full output instead of destroying the only reference to it.
pub fn extractOffloadPath(content: []const u8) ?[]const u8 {
    const marker = "full output: ";
    const pos = std.mem.indexOf(u8, content, marker) orelse return null;
    const after = content[pos + marker.len ..];
    const end = std.mem.indexOfAny(u8, after, "]\r\n") orelse after.len;
    const path = std.mem.trim(u8, after[0..end], " \t");
    if (path.len == 0) return null;
    return path;
}

pub fn isExcluded(list: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        if (item.len == 0) continue;
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

/// PSEUDOCODE:
/// 1. When `keep_tool_uses > 0`, protect every unconsumed `tool_result` appearing
///    after the last `.assistant` message so a parallel tool batch is never cleared
///    before the model has seen it once.
/// 2. Walk history backwards across `.assistant` messages, counting protected IDs
///    toward `keep_tool_uses`, protecting additional newest `tool_use` IDs up to
///    `keep_tool_uses`, and protecting allowlisted tools (`exclude_tools`).
/// 3. Dry run: sum the estimated tokens of every clearable tool_result. If the
///    total is below `clear_at_least`, return 0 without touching anything.
/// 4. Apply pass: rebuild each affected message's block array, moving the
///    tool_use_id slice across unchanged (providers need the pairing intact)
///    and replacing only the owned `content` string with the placeholder (preserving
///    any `full output: <path>` offload pointer).
/// 5. Return the tokens freed.
pub fn clearOldToolResults(self: *History, cfg: Config, input_tokens: u64, est: Estimator) u64 {
    if (!cfg.enabled) return 0;
    if (input_tokens < effectiveThreshold(cfg)) return 0;
    if (self.msgs.items.len < 4) return 0;

    var protected = std.StringHashMap(void).init(self.alloc);
    defer protected.deinit();

    // Protect any unconsumed trailing tool_result batch (tool_results appended after
    // the latest assistant message that the model has not read yet).
    if (cfg.keep_tool_uses > 0) {
        var tail_idx = self.msgs.items.len;
        while (tail_idx > 0) {
            tail_idx -= 1;
            const msg = self.msgs.items[tail_idx];
            if (msg.role == .assistant) break;
            for (msg.content) |block| {
                if (block == .tool_result) {
                    protected.put(block.tool_result.tool_use_id, {}) catch {};
                }
            }
        }
    }

    var kept: usize = 0;
    var i = self.msgs.items.len;
    while (i > 0) {
        i -= 1;
        const msg = self.msgs.items[i];
        if (msg.role != .assistant) continue;
        var b = msg.content.len;
        while (b > 0) {
            b -= 1;
            const block = msg.content[b];
            if (block != .tool_use) continue;
            if (protected.contains(block.tool_use.id)) {
                kept += 1;
                continue;
            }
            if (kept < cfg.keep_tool_uses) {
                protected.put(block.tool_use.id, {}) catch {};
                kept += 1;
                continue;
            }
            if (isExcluded(cfg.exclude_tools, block.tool_use.name)) {
                protected.put(block.tool_use.id, {}) catch {};
            }
        }
    }

    const clearable = struct {
        fn check(tr: proto.ToolResultBlock, prot: *const std.StringHashMap(void)) bool {
            if (prot.contains(tr.tool_use_id)) return false;
            if (isCleared(tr.content)) return false;
            return true;
        }
    }.check;

    // Step 2: measure first — a below-floor pass must not perturb the prefix.
    var freed: u64 = 0;
    for (self.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            if (!clearable(block.tool_result, &protected)) continue;
            freed += est.estimate(block.tool_result.content);
        }
    }
    if (freed < cfg.clear_at_least) return 0;

    // Step 3: apply.
    var applied: u64 = 0;
    for (self.msgs.items) |*msg| {
        var touched = false;
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            if (!clearable(block.tool_result, &protected)) continue;
            touched = true;
        }
        if (!touched) continue;

        const new_blocks = self.alloc.alloc(proto.ContentBlock, msg.content.len) catch continue;
        for (msg.content, 0..) |block, bi| {
            if (block != .tool_result or !clearable(block.tool_result, &protected)) {
                new_blocks[bi] = block;
                continue;
            }
            const t = est.estimate(block.tool_result.content);
            const ph = (if (extractOffloadPath(block.tool_result.content)) |offload_path|
                std.fmt.allocPrint(
                    self.alloc,
                    cleared_marker ++ " to save context ({d} tokens freed). Full output still on disk: {s} — read/grep it instead of guessing or re-fetching.]",
                    .{ t, offload_path },
                )
            else
                std.fmt.allocPrint(
                    self.alloc,
                    cleared_marker ++ " to save context ({d} tokens freed). Re-run the tool if the data is needed again.]",
                    .{t},
                )) catch {
                new_blocks[bi] = block;
                continue;
            };
            self.alloc.free(block.tool_result.content);
            applied += t;
            new_blocks[bi] = .{ .tool_result = .{
                // The id slice is moved, not copied: it stays owned by History
                // and is freed exactly once by freeContentBlocks.
                .tool_use_id = block.tool_result.tool_use_id,
                .content = ph,
                .is_error = block.tool_result.is_error,
            } };
        }
        self.alloc.free(msg.content);
        msg.content = new_blocks;
    }

    return applied;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn fakeEstimator(ctx: *anyopaque, text: []const u8) u64 {
    _ = ctx;
    return @intCast(text.len / 4);
}

fn testEst() Estimator {
    return .{ .ctx = undefined, .f = fakeEstimator };
}

/// Builds a history of N (tool_use, tool_result) pairs with distinct ids so the
/// newest-first protection window is actually exercised.
fn buildHistoryNamed(alloc: std.mem.Allocator, pairs: usize, exclude_name: []const u8) !History {
    var h = History.init(alloc);
    errdefer h.deinit();
    try h.addUser("do work");
    var n: usize = 0;
    while (n < pairs) : (n += 1) {
        const id = try std.fmt.allocPrint(alloc, "toolu_{d}", .{n});
        const name = try alloc.dupe(u8, exclude_name);
        const input = try alloc.dupe(u8, "{}");
        const a_blocks = try alloc.alloc(proto.ContentBlock, 1);
        a_blocks[0] = .{ .tool_use = .{ .id = id, .name = name, .input_json = input } };
        try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });

        const out = try alloc.alloc(u8, 8000);
        @memset(out, 'y');
        const u_blocks = try alloc.alloc(proto.ContentBlock, 1);
        u_blocks[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, id), .content = out, .is_error = false } };
        try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });
    }
    return h;
}

fn buildHistory(alloc: std.mem.Allocator, pairs: usize) !History {
    return buildHistoryNamed(alloc, pairs, "bash");
}

test "clearing is a no-op when disabled or below trigger" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 4);
    defer h.deinit();

    var cfg = Config{ .enabled = false };
    try testing.expectEqual(@as(u64, 0), clearOldToolResults(&h, cfg, 999_999, testEst()));

    cfg.enabled = true;
    cfg.trigger_tokens = 100_000;
    cfg.threshold_ratio = 0;
    try testing.expectEqual(@as(u64, 0), clearOldToolResults(&h, cfg, 99_999, testEst()));
}

test "keeps the most recent N tool results untouched" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 6);
    defer h.deinit();

    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 3, .clear_at_least = 1 };
    const freed = clearOldToolResults(&h, cfg, 1, testEst());
    try testing.expect(freed > 0);

    var cleared: usize = 0;
    var intact: usize = 0;
    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            if (isCleared(block.tool_result.content)) cleared += 1 else intact += 1;
        }
    }
    try testing.expectEqual(@as(usize, 3), cleared);
    try testing.expectEqual(@as(usize, 3), intact);
}

test "clear_at_least floor makes a small pass a no-op" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 2);
    defer h.deinit();

    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 0, .clear_at_least = 1_000_000 };
    try testing.expectEqual(@as(u64, 0), clearOldToolResults(&h, cfg, 1, testEst()));
    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            try testing.expect(!isCleared(block.tool_result.content));
        }
    }
}

test "second pass frees nothing because placeholders are marked" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 6);
    defer h.deinit();

    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 1, .clear_at_least = 1 };
    try testing.expect(clearOldToolResults(&h, cfg, 1, testEst()) > 0);
    try testing.expectEqual(@as(u64, 0), clearOldToolResults(&h, cfg, 1, testEst()));
}

test "tool_use records are never cleared" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 6);
    defer h.deinit();

    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 3, .clear_at_least = 1 };
    _ = clearOldToolResults(&h, cfg, 1, testEst());

    // The tool_use record must survive verbatim: the model still needs to know
    // which tool ran with which arguments. Only tool_result *content* is dropped.
    var seen: usize = 0;
    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_use) continue;
            // buildHistory names them toolu_0..toolu_5 in order.
            const want = try std.fmt.allocPrint(alloc, "toolu_{d}", .{seen});
            defer alloc.free(want);
            try testing.expectEqualStrings(want, block.tool_use.id);
            try testing.expectEqualStrings("{}", block.tool_use.input_json);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(usize, 6), seen);
}

test "allowlisted tool results are never cleared" {
    const alloc = testing.allocator;
    // Alternating names: even indices are clearable `bash`, odd are allowlisted.
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("do work");
    var n: usize = 0;
    while (n < 6) : (n += 1) {
        const name = if (n % 2 == 1) "memory_write" else "bash";
        const id = try std.fmt.allocPrint(alloc, "toolu_{d}", .{n});
        const a_blocks = try alloc.alloc(proto.ContentBlock, 1);
        a_blocks[0] = .{ .tool_use = .{ .id = id, .name = try alloc.dupe(u8, name), .input_json = try alloc.dupe(u8, "{}") } };
        try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });

        const out = try alloc.alloc(u8, 8000);
        @memset(out, 'y');
        const u_blocks = try alloc.alloc(proto.ContentBlock, 1);
        u_blocks[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, id), .content = out, .is_error = false } };
        try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });
    }

    // keep_tool_uses = 1 protects only the newest (toolu_5, allowlisted anyway).
    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 1, .clear_at_least = 1 };
    try testing.expect(clearOldToolResults(&h, cfg, 1, testEst()) > 0);

    var cleared_bash: usize = 0;
    var cleared_excluded: usize = 0;
    var intact_excluded: usize = 0;
    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            const excluded = isExcluded(cfg.exclude_tools, if (std.mem.endsWith(u8, block.tool_result.tool_use_id, "1") or
                std.mem.endsWith(u8, block.tool_result.tool_use_id, "3") or
                std.mem.endsWith(u8, block.tool_result.tool_use_id, "5")) "memory_write" else "bash");
            if (isCleared(block.tool_result.content)) {
                if (excluded) cleared_excluded += 1 else cleared_bash += 1;
            } else if (excluded) intact_excluded += 1;
        }
    }
    // bash at indices 0,2,4 are clearable; index 5 is protected but allowlisted.
    try testing.expectEqual(@as(usize, 3), cleared_bash);
    try testing.expectEqual(@as(usize, 0), cleared_excluded);
    try testing.expectEqual(@as(usize, 3), intact_excluded);
}

test "isExcluded matches trimmed entries only" {
    try testing.expect(isExcluded("memory_write, plan_update", "plan_update"));
    try testing.expect(!isExcluded("memory_write, plan_update", "bash"));
    try testing.expect(!isExcluded("", "bash"));
}

test "trailing unconsumed parallel tool batch is never cleared even when larger than keep_tool_uses" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 2); // older toolu_0, toolu_1
    defer h.deinit();

    // Append one assistant message with 6 parallel tool_use calls + matching unconsumed user tool_results.
    const batch_n: usize = 6;
    const a_blocks = try alloc.alloc(proto.ContentBlock, batch_n);
    const u_blocks = try alloc.alloc(proto.ContentBlock, batch_n);
    var k: usize = 0;
    while (k < batch_n) : (k += 1) {
        const id = try std.fmt.allocPrint(alloc, "parallel_{d}", .{k});
        a_blocks[k] = .{ .tool_use = .{
            .id = id,
            .name = try alloc.dupe(u8, "http_request"),
            .input_json = try alloc.dupe(u8, "{}"),
        } };
        const out = try alloc.alloc(u8, 8000);
        @memset(out, 'p');
        u_blocks[k] = .{ .tool_result = .{
            .tool_use_id = try alloc.dupe(u8, id),
            .content = out,
            .is_error = false,
        } };
    }
    try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });
    try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });

    // keep_tool_uses = 3 < 6, yet all 6 unconsumed trailing results must stay intact,
    // while the 2 older results (toolu_0, toolu_1) are cleared.
    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 3, .clear_at_least = 1 };
    const freed = clearOldToolResults(&h, cfg, 1, testEst());
    try testing.expect(freed > 0);

    var older_cleared: usize = 0;
    var parallel_intact: usize = 0;
    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            if (std.mem.startsWith(u8, block.tool_result.tool_use_id, "parallel_")) {
                try testing.expect(!isCleared(block.tool_result.content));
                parallel_intact += 1;
            } else {
                try testing.expect(isCleared(block.tool_result.content));
                older_cleared += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 2), older_cleared);
    try testing.expectEqual(@as(usize, 6), parallel_intact);
}

test "clearing preserves smartTruncate offload path and remains idempotent" {
    const alloc = testing.allocator;
    var h = try buildHistory(alloc, 3);
    defer h.deinit();

    // Inject a smartTruncate offload marker into the oldest tool_result (msgs[2]).
    const old_tr = h.msgs.items[2].content[0].tool_result;
    const pad = try alloc.alloc(u8, 4000);
    defer alloc.free(pad);
    @memset(pad, 'a');
    const new_content = try std.fmt.allocPrint(
        alloc,
        "{s}[... 90000 bytes omitted · full output: /tmp/mini_offload/bash_1.txt]\n[· hint: grep ERROR /tmp/mini_offload/bash_1.txt]",
        .{pad},
    );
    const replaced_blocks = try alloc.alloc(proto.ContentBlock, 1);
    replaced_blocks[0] = .{ .tool_result = .{
        .tool_use_id = old_tr.tool_use_id,
        .content = new_content,
        .is_error = old_tr.is_error,
    } };
    alloc.free(old_tr.content);
    alloc.free(h.msgs.items[2].content);
    h.msgs.items[2].content = replaced_blocks;

    const cfg = Config{ .enabled = true, .trigger_tokens = 0, .threshold_ratio = 0, .keep_tool_uses = 1, .clear_at_least = 1 };
    try testing.expect(clearOldToolResults(&h, cfg, 1, testEst()) > 0);

    const cleared_text = h.msgs.items[2].content[0].tool_result.content;
    try testing.expect(isCleared(cleared_text));
    try testing.expect(std.mem.indexOf(u8, cleared_text, "/tmp/mini_offload/bash_1.txt") != null);

    // Second pass must still be a complete no-op.
    try testing.expectEqual(@as(u64, 0), clearOldToolResults(&h, cfg, 1, testEst()));
}
