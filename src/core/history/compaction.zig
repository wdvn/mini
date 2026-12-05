//! history/compaction.zig — Layer 3: token/boundary-driven compaction with a
//! typed boundary, verbatim tail retention, and a circuit breaker.
//!
//! Layer 1 (`clearing.zig`) drops *tool output*. This layer drops *conversation*:
//! it replaces everything before a boundary with one summary block and keeps a
//! fingerprint of recent turns verbatim after it, because paraphrasing the turns
//! the model is currently working on is how a compaction silently destroys a task.
//!
//! Contract from the layered-context proposal §7:
//!   - Two triggers, not one: token threshold **or** task boundary. Waiting only
//!     for a threshold means a phase that just closed still pays rent.
//!   - Ratio and absolute threshold both set → take the **smaller** (compact sooner).
//!   - Post-boundary tail is kept **verbatim** — never paraphrased, never split
//!     mid-turn. Minimum `keep_recent_min_turns`, then extend to
//!     `keep_recent_tokens`.
//!   - Summary is capped; an oversized summary is a failure, not a success.
//!   - Circuit breaker: after `max_consecutive_failures` failed compactions, stop
//!     auto-compacting this session. A compaction loop is worse than no compaction.
//!
//! This module is deliberately pure: it decides *what* to do and reports it. The
//! caller owns the model call that writes the summary. That keeps the policy
//! unit-testable without a backend.

const std = @import("std");
const proto = @import("../protocol.zig");
const types = @import("types.zig");
const History = types.History;

/// Why a compaction pass was requested. Recorded so `/context` and the journal
/// can tell a threshold compaction from a clean task-boundary one.
pub const Trigger = enum {
    /// Measured input tokens crossed the configured threshold.
    threshold,
    /// A plan phase/subtask just closed — the cleanest point to summarize.
    task_boundary,
    /// The user asked with `/compact`.
    manual,
};

pub const Config = struct {
    enabled: bool = false,
    /// Single ratio threshold, shared with MemAct (`ctx_compact_threshold`).
    /// 0.80 = compact once the window is 80% full. 0 disables auto-compaction
    /// on the ratio arm, leaving only `manual` and `task_boundary` triggers.
    threshold_ratio: f32 = 0.80,
    /// Window used to interpret `threshold_ratio`. Callers pass
    /// `Config.context_window`, which is the one value the runtime knows.
    effective_window: u64 = 128_000,
    /// Tokens of tail to keep verbatim; the turn floor still wins if larger.
    keep_recent_tokens: u64 = 20_000,
    /// Never compact below this many recent turns, even if they exceed the
    /// token budget — cutting mid-turn is worse than keeping too much.
    keep_recent_min_turns: usize = 3,
    /// Hard cap on the summary itself.
    summary_max_tokens: u64 = 8_000,
    /// Minimum estimated tokens in the dropped prefix required before an
    /// automatic compaction runs. 0 disables the floor (used by manual `/compact`).
    min_dropped_tokens: u64 = 0,
    /// Consecutive failures before auto-compaction is disabled for the session.
    max_consecutive_failures: usize = 3,
};

/// Session-scoped breaker + counters. Lives on the loop, not on History, so a
/// `/clear` does not silently re-arm a session that is stuck compacting.
pub const State = struct {
    consecutive_failures: usize = 0,
    /// Set once the breaker trips; only `/compact` (manual) may run afterwards.
    tripped: bool = false,
    iterations: usize = 0,
    last_summary_tokens: u64 = 0,
    /// Cumulative measured input tokens before each compaction, for §11 metrics.
    last_input_before: u64 = 0,
    last_input_after: u64 = 0,

    pub fn trip(self: *State) void {
        self.tripped = true;
    }

    /// Record a successful pass: clears the failure streak, counts the iteration.
    pub fn recordSuccess(self: *State, summary_tokens: u64) void {
        self.consecutive_failures = 0;
        self.iterations += 1;
        self.last_summary_tokens = summary_tokens;
    }

    /// Record a failed pass. Returns true if this failure tripped the breaker.
    pub fn recordFailure(self: *State, max_failures: usize) bool {
        self.consecutive_failures += 1;
        if (self.consecutive_failures >= max_failures) {
            self.trip();
            return true;
        }
        return false;
    }

    /// Auto-compaction is allowed only while the breaker is closed.
    pub fn autoAllowed(self: *const State) bool {
        return !self.tripped;
    }
};

/// The threshold actually in force. Ratio and absolute are both honoured; the
/// smaller wins so a small window compacts earlier than the absolute number says.
pub fn effectiveThreshold(cfg: Config) u64 {
    if (cfg.threshold_ratio <= 0 or cfg.effective_window == 0) return 0;
    return @intFromFloat(@as(f64, cfg.threshold_ratio) * @as(f64, @floatFromInt(cfg.effective_window)));
}

/// Pure trigger decision. `manual` always fires; auto triggers respect the
/// breaker and the enable flag.
pub fn shouldCompact(cfg: Config, st: *const State, trigger: Trigger, measured_input_tokens: u64) bool {
    // PSEUDOCODE:
    // 1. Manual trigger always runs regardless of threshold or breaker state.
    // 2. Auto triggers require enabled && !tripped.
    // 3. Threshold trigger requires a non-zero effective threshold AND a non-zero
    //    measured token count so threshold=0 (disabled) or unmeasured (0) never
    //    satisfy `0 >= 0`.
    if (trigger == .manual) return true;
    if (!cfg.enabled) return false;
    if (!st.autoAllowed()) return false;
    if (trigger == .task_boundary) return true;
    const thresh = effectiveThreshold(cfg);
    if (thresh == 0 or measured_input_tokens == 0) return false;
    return measured_input_tokens >= thresh;
}

pub const Plan = struct {
    /// Index of the first message that survives verbatim.
    tail_start: usize,
    /// Number of messages that will be dropped (replaced by the summary).
    dropped: usize,
    /// Number of turns (user/assistant pairs) surviving verbatim.
    kept_turns: usize,
    /// Estimated tokens in the dropped prefix `msgs[0..tail_start]`.
    dropped_tokens: u64 = 0,
};

const noop_plan = Plan{ .tail_start = 0, .dropped = 0, .kept_turns = 0, .dropped_tokens = 0 };

fn estimateMsgTokens(
    msg: proto.Message,
    est: *const fn (*anyopaque, []const u8) u64,
    est_ctx: *anyopaque,
) u64 {
    var msg_tokens: u64 = 0;
    for (msg.content) |cb| {
        switch (cb) {
            .text => |t| msg_tokens += est(est_ctx, t),
            .tool_result => |tr| msg_tokens += est(est_ctx, tr.content),
            .tool_use => |tu| msg_tokens += est(est_ctx, tu.input_json),
            .thinking => |th| msg_tokens += est(est_ctx, th.thinking),
            .image => {},
        }
    }
    return msg_tokens;
}

fn hasToolResult(msg: proto.Message) bool {
    for (msg.content) |cb| {
        if (cb == .tool_result) return true;
    }
    return false;
}

fn isUserTurnStart(msg: proto.Message) bool {
    return msg.role == .user and !hasToolResult(msg);
}

/// Choose where the verbatim tail begins.
///
/// PSEUDOCODE:
/// 1. Never compact the original prompt away: floor the tail at
///    `active_turn_start + 1` when that anchor is live, else at 1.
/// 2. Walk backwards from the end accumulating turns until we have
///    `keep_recent_min_turns` turns AND `keep_recent_tokens` worth of content.
/// 3. Snap the boundary to a user-turn start so the tail never begins with a
///    dangling `tool_result` or a bare assistant message.
/// 4. If the resulting boundary leaves nothing to drop, return a no-op plan.
pub fn planCompaction(
    self: *const History,
    cfg: Config,
    est: *const fn (*anyopaque, []const u8) u64,
    est_ctx: *anyopaque,
) Plan {
    const n = self.msgs.items.len;
    if (n == 0) return noop_plan;

    // Step 1: floor — the active turn's prompt must survive verbatim.
    const anchor: usize = if (self.active_turn_start < n) self.active_turn_start else 0;
    const floor: usize = if (anchor > 0) anchor else 1;
    if (floor >= n) return noop_plan;

    // Step 2: walk backwards, counting turns and tokens.
    var tail_start: usize = n;
    var turns: usize = 0;
    var tokens: u64 = 0;
    var i: usize = n;
    while (i > floor) {
        i -= 1;
        const msg = self.msgs.items[i];
        tokens += estimateMsgTokens(msg, est, est_ctx);
        if (isUserTurnStart(msg)) turns += 1;
        tail_start = i;
        // Stop once both floors are satisfied — keeping more only costs money.
        if (turns >= cfg.keep_recent_min_turns and tokens >= cfg.keep_recent_tokens) break;
    }

    // Step 3: snap forward to a user-turn start so the tail is well formed.
    var snapped: usize = tail_start;
    while (snapped < n and !isUserTurnStart(self.msgs.items[snapped])) {
        snapped += 1;
    }
    if (snapped >= n) return noop_plan;

    // Step 3b: the active turn's prompt is non-negotiable. The backward walk
    // stops as soon as the turn/token floors are met, which can place the
    // boundary *after* `anchor` — that would summarize away the prompt the
    // current turn is still executing. Pull the boundary back to the anchor.
    if (anchor > 0 and snapped > anchor) snapped = anchor;

    // Step 4: nothing meaningful to drop?
    // Guard against re-compacting a lone prior summary at index 0: after
    // `compactAtBoundary` puts [summary] at msgs[0] and sets active_turn_start = 1,
    // snapping to anchor = 1 would otherwise return `dropped = 1` forever.
    if (snapped == 0) return noop_plan;
    if (snapped == 1 and self.msgs.items[0].tier == .summarized) return noop_plan;

    var dropped_tokens: u64 = 0;
    for (self.msgs.items[0..snapped]) |msg| {
        dropped_tokens += estimateMsgTokens(msg, est, est_ctx);
    }
    if (cfg.min_dropped_tokens > 0 and dropped_tokens < cfg.min_dropped_tokens) {
        return noop_plan;
    }

    // Recount turns in the accepted tail for reporting.
    var kept: usize = 0;
    for (self.msgs.items[snapped..]) |msg| {
        if (isUserTurnStart(msg)) kept += 1;
    }

    return .{
        .tail_start = snapped,
        .dropped = snapped,
        .kept_turns = kept,
        .dropped_tokens = dropped_tokens,
    };
}

/// Summary budget check. A summary that blows the cap is a failed compaction,
/// not a bigger context: §7.5 says rewrite shorter, so we refuse it here and
/// let the caller retry.
pub fn summaryWithinCap(cfg: Config, summary_tokens: u64) bool {
    return summary_tokens <= cfg.summary_max_tokens;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn countEst(ctx: *anyopaque, text: []const u8) u64 {
    _ = ctx;
    return @intCast(text.len / 4);
}

fn estFn() *const fn (*anyopaque, []const u8) u64 {
    return countEst;
}

fn buildTurn(h: *History, alloc: std.mem.Allocator, tag: usize, body_len: usize) !void {
    const user_text = try std.fmt.allocPrint(alloc, "user turn {d}", .{tag});
    const ub = try alloc.alloc(proto.ContentBlock, 1);
    ub[0] = .{ .text = user_text };
    try h.msgs.append(alloc, .{ .role = .user, .content = ub });

    const body = try alloc.alloc(u8, body_len);
    @memset(body, 'a');
    const ab = try alloc.alloc(proto.ContentBlock, 1);
    ab[0] = .{ .text = body };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = ab });
}

test "effectiveThreshold is the ratio applied to the live window" {
    // 0.80 * 128k = 102_400 — the value the old min(abs, ratio) arm always won with.
    const dflt = Config{ .threshold_ratio = 0.80, .effective_window = 128_000 };
    try testing.expectEqual(@as(u64, 102_400), effectiveThreshold(dflt));

    // The threshold tracks the window instead of a literal 128k.
    const big = Config{ .threshold_ratio = 0.80, .effective_window = 200_000 };
    try testing.expectEqual(@as(u64, 160_000), effectiveThreshold(big));

    // Same ratio as MemAct's ctx_compact_threshold default (0.85).
    const memact = Config{ .threshold_ratio = 0.85, .effective_window = 128_000 };
    try testing.expectEqual(@as(u64, 108_800), effectiveThreshold(memact));

    // 0 disables the ratio arm entirely.
    const off = Config{ .threshold_ratio = 0, .effective_window = 128_000 };
    try testing.expectEqual(@as(u64, 0), effectiveThreshold(off));
}

test "shouldCompact: disabled blocks auto but manual always runs" {
    const cfg = Config{ .enabled = false };
    const st = State{};
    try testing.expect(!shouldCompact(cfg, &st, .threshold, 999_999));
    try testing.expect(shouldCompact(cfg, &st, .manual, 0));
}

test "shouldCompact: task boundary fires without a threshold breach" {
    const cfg = Config{ .enabled = true };
    const st = State{};
    try testing.expect(shouldCompact(cfg, &st, .task_boundary, 10));
}

test "circuit breaker trips after the configured failures and blocks auto" {
    const cfg = Config{ .enabled = true };
    var st = State{};

    try testing.expect(!st.recordFailure(cfg.max_consecutive_failures));
    try testing.expect(!st.recordFailure(cfg.max_consecutive_failures));
    try testing.expect(st.recordFailure(cfg.max_consecutive_failures)); // 3rd trips
    try testing.expect(st.tripped);
    try testing.expect(!shouldCompact(cfg, &st, .threshold, 999_999));
    // Manual remains available — the user can always force one.
    try testing.expect(shouldCompact(cfg, &st, .manual, 0));
}

test "recordSuccess clears the streak" {
    var st = State{};
    _ = st.recordFailure(3);
    st.recordSuccess(100);
    try testing.expectEqual(@as(usize, 0), st.consecutive_failures);
    try testing.expectEqual(@as(usize, 1), st.iterations);
    try testing.expectEqual(@as(u64, 100), st.last_summary_tokens);
}

test "planCompaction keeps at least the turn floor and snaps to a user boundary" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    var t: usize = 0;
    while (t < 8) : (t += 1) try buildTurn(&h, alloc, t, 400);

    const cfg = Config{ .keep_recent_min_turns = 3, .keep_recent_tokens = 0 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);

    try testing.expect(plan.kept_turns >= 3);
    try testing.expect(plan.dropped > 0);
    // The boundary must be a user-turn start, never a dangling tool_result or
    // a bare assistant message.
    try testing.expect(h.msgs.items[plan.tail_start].role == .user);
    try testing.expect(!hasToolResult(h.msgs.items[plan.tail_start]));
    // Everything before the boundary is what gets summarized.
    try testing.expectEqual(plan.tail_start, plan.dropped);
}

test "planCompaction honours the token budget when it needs more turns" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // 8 turns of ~500 tokens each (2000 bytes / 4).
    var t: usize = 0;
    while (t < 8) : (t += 1) try buildTurn(&h, alloc, t, 2000);

    const cfg = Config{ .keep_recent_min_turns = 1, .keep_recent_tokens = 4000 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);
    try testing.expect(plan.kept_turns >= 2); // token budget forced extra turns
    try testing.expect(plan.dropped > 0);
}

test "planCompaction is a no-op when everything would be kept" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try buildTurn(&h, alloc, 0, 10);

    const cfg = Config{ .keep_recent_min_turns = 3, .keep_recent_tokens = 0 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);
    try testing.expectEqual(@as(usize, 0), plan.dropped);
}

test "planCompaction never drops the active turn prompt" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    var t: usize = 0;
    while (t < 6) : (t += 1) try buildTurn(&h, alloc, t, 400);
    h.active_turn_start = 6; // last user turn

    const cfg = Config{ .keep_recent_min_turns = 1, .keep_recent_tokens = 0 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);
    try testing.expect(plan.tail_start <= 6);
}

test "summary cap rejects an oversized summary" {
    const cfg = Config{ .summary_max_tokens = 100 };
    try testing.expect(summaryWithinCap(cfg, 100));
    try testing.expect(!summaryWithinCap(cfg, 101));
}

test "shouldCompact: zero threshold or zero measured tokens never fire (#78)" {
    const st = State{};
    const zero_ratio = Config{ .enabled = true, .threshold_ratio = 0, .effective_window = 128_000 };
    try testing.expect(!shouldCompact(zero_ratio, &st, .threshold, 0));
    try testing.expect(!shouldCompact(zero_ratio, &st, .threshold, 200_000));

    const zero_window = Config{ .enabled = true, .threshold_ratio = 0.85, .effective_window = 0 };
    try testing.expect(!shouldCompact(zero_window, &st, .threshold, 0));
    try testing.expect(!shouldCompact(zero_window, &st, .threshold, 200_000));

    const normal = Config{ .enabled = true, .threshold_ratio = 0.85, .effective_window = 128_000 };
    try testing.expect(!shouldCompact(normal, &st, .threshold, 0));
}

test "planCompaction refuses to re-compact a lone prior summary at index 0 (#78)" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Post-compactAtBoundary shape: msgs[0] is .summarized, active_turn_start = 1.
    const sb = try alloc.alloc(proto.ContentBlock, 1);
    sb[0] = .{ .text = try alloc.dupe(u8, "prior summary content") };
    try h.msgs.append(alloc, .{ .role = .user, .content = sb, .tier = .summarized });
    try buildTurn(&h, alloc, 1, 400);
    h.active_turn_start = 1;

    const cfg = Config{ .keep_recent_min_turns = 1, .keep_recent_tokens = 0 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);
    try testing.expectEqual(@as(usize, 0), plan.dropped);
}

test "planCompaction enforces min_dropped_tokens floor (#78)" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    var t: usize = 0;
    while (t < 6) : (t += 1) try buildTurn(&h, alloc, t, 400);

    // Total dropped is ~300 tokens; requiring 2000 must return a no-op plan.
    const cfg = Config{ .keep_recent_min_turns = 3, .keep_recent_tokens = 0, .min_dropped_tokens = 2_000 };
    const plan = planCompaction(&h, cfg, estFn(), undefined);
    try testing.expectEqual(@as(usize, 0), plan.dropped);
}
