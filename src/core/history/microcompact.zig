//! history/microcompact.zig — Layer 2: single large tool-result shrinking.
//!
//! Layer 1 (`clearing.zig`) drops *every* old tool result once a session-wide
//! token trigger fires. This layer targets one thing only: a *single* tool
//! result that is so large it dominates the working set on its own — a 30k-token
//! `Read`, a 20k-token `Bash` dump. Proposal §6.
//!
//! The two layers differ in what they change:
//!   - clearing  rewrites the *content* of many results to a placeholder
//!   - micro-compaction shrinks *one* oversized result, leaving all other
//!     conversation structure untouched
//!
//! §6 rule:
//!   - Only apply to re-fetchable tools: Read, Bash, Grep, Glob, WebFetch.
//!     A result the model can reproduce by re-running the tool is the only
//!     thing safe to replace with a pointer.
//!   - Edit / Write are **not** re-fetchable: the result describes a mutation,
//!     not an observation. Shrink those with Layer 3 (summary), never here.
//!   - A result is only a candidate when it exceeds the token threshold AND
//!     has aged past `min_age_turns` user turns without being re-requested.
//!     Shrinking the result the model is currently reading is how you silently
//!     break the task.
//!
//! Replacing content with a marker means the model sees the *record* of the
//! call and can re-run it; it just no longer pays for the body.

const std = @import("std");
const proto = @import("../protocol.zig");
const types = @import("types.zig");
const clearing = @import("clearing.zig");
const prompts_mod = @import("../prompts.zig");
const History = types.History;

/// Prefix that marks a body shrunk by this layer. Distinct from clearing's
/// marker so `/context` can report the two layers separately.
pub const shrunk_marker = prompts_mod.shrunk_tool_result_marker;

/// Re-fetchable tools: the result is an observation that can be reproduced.
pub const re_fetchable = [_][]const u8{ "read", "bash", "grep", "glob", "webfetch", "web_search", "http_request" };

pub fn isReFetchable(name: []const u8) bool {
    var lowered: [32]u8 = undefined;
    const n = @min(name.len, lowered.len);
    for (name[0..n], 0..) |c, i| lowered[i] = std.ascii.toLower(c);
    for (re_fetchable) |tool| {
        if (std.mem.eql(u8, lowered[0..n], tool)) return true;
    }
    return false;
}

pub const Config = struct {
    enabled: bool = false,
    /// A single result must exceed this many estimated tokens to be a candidate.
    tool_result_threshold: u64 = 8_000,
    /// The result must have aged this many user turns without being re-requested.
    min_age_turns: usize = 3,
};

pub const Estimator = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, text: []const u8) u64,

    pub fn estimate(self: Estimator, text: []const u8) u64 {
        return self.f(self.ctx, text);
    }
};

/// Optional callback that persists an oversized tool result to disk and returns
/// an owned path slice (freed by the caller).
pub const OffloadWriter = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, tool_name: []const u8, tool_use_id: []const u8, content: []const u8) ?[]u8,

    pub fn write(self: OffloadWriter, tool_name: []const u8, tool_use_id: []const u8, content: []const u8) ?[]u8 {
        return self.f(self.ctx, tool_name, tool_use_id, content);
    }
};

fn isAlreadyShrunk(content: []const u8) bool {
    return std.mem.startsWith(u8, content, shrunk_marker);
}

/// Map a `tool_result` id back to the `tool_use` that produced it, so we know
/// the tool name (results carry the id, not the name).
fn toolNameFor(history: *const History, tool_use_id: []const u8) ?[]const u8 {
    var i = history.msgs.items.len;
    while (i > 0) {
        i -= 1;
        const msg = history.msgs.items[i];
        if (msg.role != .assistant) continue;
        for (msg.content) |block| {
            if (block == .tool_use and std.mem.eql(u8, block.tool_use.id, tool_use_id)) {
                return block.tool_use.name;
            }
        }
    }
    return null;
}

/// Count the user turns strictly after the given message index. A result that
/// has been re-requested (i.e. the model called the tool again since) sits near
/// the end and reads as young; one deep in the history reads as old.
fn ageInTurns(history: *const History, index: usize) usize {
    const n = history.msgs.items.len;
    var turns: usize = 0;
    var j = index + 1;
    while (j < n) : (j += 1) {
        const msg = history.msgs.items[j];
        if (msg.role != .user) continue;
        for (msg.content) |cb| {
            if (cb != .tool_result) {
                turns += 1;
                break;
            }
        }
    }
    return turns;
}

/// PSEUDOCODE:
/// 1. Pass one: protect any unconsumed trailing tool_result batch after the
///    latest assistant message, then classify every older tool_result block.
///    A candidate is re-fetchable, not already shrunk, aged past
///    `min_age_turns`, and above the token threshold.
/// 2. Pass two: rebuild each affected message's block array once, replacing
///    every candidate's body with a short pointer preserving any existing or
///    newly written offload path on disk and recording that block's freed tokens.
/// 3. Return the number of results shrunk and the estimated tokens freed.
pub const ShrinkReport = struct {
    shrunk: usize,
    tokens_freed: u64,
};

pub fn shrinkOversizedToolResults(
    self: *History,
    cfg: Config,
    est: Estimator,
) ShrinkReport {
    return shrinkOversizedToolResultsWithOffload(self, cfg, est, null);
}

pub fn shrinkOversizedToolResultsWithOffload(
    self: *History,
    cfg: Config,
    est: Estimator,
    offload_writer: ?OffloadWriter,
) ShrinkReport {
    if (!cfg.enabled) return .{ .shrunk = 0, .tokens_freed = 0 };

    // Protect any unconsumed trailing tool_result batch after the last assistant msg
    // (stopped by a non-tool user turn so consumed older results stay eligible).
    var protected_trailing = std.StringHashMap(void).init(self.alloc);
    defer protected_trailing.deinit();
    var tail_idx = self.msgs.items.len;
    while (tail_idx > 0) {
        tail_idx -= 1;
        const msg = self.msgs.items[tail_idx];
        if (msg.role == .assistant) break;
        var has_tr = false;
        for (msg.content) |block| {
            if (block == .tool_result) {
                has_tr = true;
                protected_trailing.put(block.tool_result.tool_use_id, {}) catch {};
            }
        }
        if (!has_tr) {
            protected_trailing.clearRetainingCapacity();
            break;
        }
    }

    // Pass one: classify every tool_result block in every message.
    // (msg index, block index) pairs — collected first so the apply pass can
    // rebuild each touched message exactly once.
    var candidates: std.ArrayListUnmanaged([2]usize) = .empty;
    defer candidates.deinit(self.alloc);
    var freed: u64 = 0;

    for (self.msgs.items, 0..) |msg, mi| {
        for (msg.content, 0..) |block, bi| {
            if (block != .tool_result) continue;
            const tr = block.tool_result;
            if (protected_trailing.contains(tr.tool_use_id)) continue;
            if (isAlreadyShrunk(tr.content)) continue;

            const name = toolNameFor(self, tr.tool_use_id) orelse continue;
            if (!isReFetchable(name)) continue; // Edit/Write stay for Layer 3
            if (ageInTurns(self, mi) < cfg.min_age_turns) continue;

            const t = est.estimate(tr.content);
            if (t < cfg.tool_result_threshold) continue;

            candidates.append(self.alloc, .{ mi, bi }) catch continue;
            freed += t;
        }
    }
    if (candidates.items.len == 0) return .{ .shrunk = 0, .tokens_freed = 0 };

    // Pass two: apply. Rebuild each touched message's block array once, so a
    // message with several candidate results is rewritten a single time.
    var shrunk: usize = 0;
    var mi: usize = 0;
    const n_msgs = self.msgs.items.len;
    while (mi < n_msgs) : (mi += 1) {
        var has = false;
        for (candidates.items) |loc| {
            if (loc[0] == mi) {
                has = true;
                break;
            }
        }
        if (!has) continue;

        const msg = &self.msgs.items[mi];
        const rebuilt = self.alloc.alloc(proto.ContentBlock, msg.content.len) catch continue;
        for (msg.content, 0..) |b, bi| {
            var is_candidate = false;
            for (candidates.items) |loc| {
                if (loc[0] == mi and loc[1] == bi) {
                    is_candidate = true;
                    break;
                }
            }
            if (!is_candidate) {
                rebuilt[bi] = b;
                continue;
            }
            const name = toolNameFor(self, b.tool_result.tool_use_id) orelse {
                rebuilt[bi] = b;
                continue;
            };
            const block_tokens = est.estimate(b.tool_result.content);
            const existing_path = clearing.extractOffloadPath(b.tool_result.content);
            const owned_path: ?[]u8 = if (existing_path == null)
                if (offload_writer) |ow| ow.write(name, b.tool_result.tool_use_id, b.tool_result.content) else null
            else
                null;
            defer if (owned_path) |p| self.alloc.free(p);

            const disk_path: ?[]const u8 = existing_path orelse owned_path;
            const replacement = (if (disk_path) |p|
                std.fmt.allocPrint(
                    self.alloc,
                    prompts_mod.shrunk_tool_result_disk_fmt,
                    .{ name, block_tokens, p },
                )
            else
                std.fmt.allocPrint(
                    self.alloc,
                    prompts_mod.shrunk_tool_result_fmt,
                    .{ name, block_tokens },
                )) catch {
                rebuilt[bi] = b;
                continue;
            };
            // Free the original body: its only owner is this block.
            self.alloc.free(b.tool_result.content);
            rebuilt[bi] = .{ .tool_result = .{
                .tool_use_id = b.tool_result.tool_use_id,
                .content = replacement,
                .is_error = b.tool_result.is_error,
            } };
            shrunk += 1;
        }
        self.alloc.free(msg.content);
        msg.content = rebuilt;
    }

    return .{ .shrunk = shrunk, .tokens_freed = freed };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn fakeEst(ctx: *anyopaque, text: []const u8) u64 {
    _ = ctx;
    return @intCast(text.len / 4);
}

fn testEst() Estimator {
    return .{ .ctx = undefined, .f = fakeEst };
}

/// Takes ownership of `body`; dupes the literal `id`/`name` because those are
/// string literals that History.deinit must not free.
fn addPair(alloc: std.mem.Allocator, h: *History, id: []const u8, name: []const u8, body: []const u8) !void {
    const a_blocks = try alloc.alloc(proto.ContentBlock, 1);
    a_blocks[0] = .{ .tool_use = .{ .id = try alloc.dupe(u8, id), .name = try alloc.dupe(u8, name), .input_json = try alloc.dupe(u8, "{}") } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });

    const u_blocks = try alloc.alloc(proto.ContentBlock, 1);
    u_blocks[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, id), .content = body, .is_error = false } };
    try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });
}

fn bigBody(alloc: std.mem.Allocator, bytes: usize) ![]const u8 {
    const b = try alloc.alloc(u8, bytes);
    @memset(b, 'x');
    return b;
}

fn addUserTurn(alloc: std.mem.Allocator, h: *History, text: []const u8) !void {
    const b = try alloc.alloc(proto.ContentBlock, 1);
    b[0] = .{ .text = try alloc.dupe(u8, text) };
    try h.msgs.append(alloc, .{ .role = .user, .content = b });
}

test "shrinks only aged, oversized, re-fetchable results" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("start");

    // Old big read — should shrink.
    try addPair(alloc, &h, "r_old", "read", try bigBody(alloc, 40_000)); // 10k tokens
    try addUserTurn(alloc, &h, "turn 1");
    try addUserTurn(alloc, &h, "turn 2");
    try addUserTurn(alloc, &h, "turn 3");

    // Old big edit — must NOT shrink (non re-fetchable).
    try addPair(alloc, &h, "e_old", "edit", try bigBody(alloc, 40_000));
    try addUserTurn(alloc, &h, "turn 4");
    try addUserTurn(alloc, &h, "turn 5");
    try addUserTurn(alloc, &h, "turn 6");

    // Recent big read — must NOT shrink (working window).
    try addPair(alloc, &h, "r_new", "read", try bigBody(alloc, 40_000));

    const cfg = Config{ .enabled = true, .tool_result_threshold = 8_000, .min_age_turns = 3 };
    const out = shrinkOversizedToolResults(&h, cfg, testEst());
    try testing.expectEqual(@as(usize, 1), out.shrunk);
    try testing.expect(out.tokens_freed > 0);

    for (h.msgs.items) |msg| {
        for (msg.content) |block| {
            if (block != .tool_result) continue;
            const tr = block.tool_result;
            if (std.mem.eql(u8, tr.tool_use_id, "r_old")) {
                try testing.expect(isAlreadyShrunk(tr.content));
            }
            if (std.mem.eql(u8, tr.tool_use_id, "e_old")) {
                try testing.expect(!isAlreadyShrunk(tr.content));
            }
            if (std.mem.eql(u8, tr.tool_use_id, "r_new")) {
                try testing.expect(!isAlreadyShrunk(tr.content));
            }
        }
    }
}

test "below-threshold results are untouched" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("start");
    try addPair(alloc, &h, "small", "read", try bigBody(alloc, 4_000)); // 1k tokens
    try addUserTurn(alloc, &h, "t1");
    try addUserTurn(alloc, &h, "t2");
    try addUserTurn(alloc, &h, "t3");

    const cfg = Config{ .enabled = true, .tool_result_threshold = 8_000, .min_age_turns = 3 };
    const out = shrinkOversizedToolResults(&h, cfg, testEst());
    try testing.expectEqual(@as(usize, 0), out.shrunk);
}

test "second pass is a no-op (idempotent)" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("start");
    try addPair(alloc, &h, "r", "read", try bigBody(alloc, 40_000));
    try addUserTurn(alloc, &h, "t1");
    try addUserTurn(alloc, &h, "t2");
    try addUserTurn(alloc, &h, "t3");

    const cfg = Config{ .enabled = true, .tool_result_threshold = 8_000, .min_age_turns = 3 };
    _ = shrinkOversizedToolResults(&h, cfg, testEst());
    const second = shrinkOversizedToolResults(&h, cfg, testEst());
    try testing.expectEqual(@as(usize, 0), second.shrunk);
}

test "disabled is a no-op" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();
    try h.addUser("start");
    try addPair(alloc, &h, "r", "read", try bigBody(alloc, 40_000));
    try addUserTurn(alloc, &h, "t1");
    try addUserTurn(alloc, &h, "t2");
    try addUserTurn(alloc, &h, "t3");

    const cfg = Config{ .enabled = false };
    const out = shrinkOversizedToolResults(&h, cfg, testEst());
    try testing.expectEqual(@as(usize, 0), out.shrunk);
}

test "isReFetchable recognises the allowed set and is case-insensitive" {
    try testing.expect(isReFetchable("read"));
    try testing.expect(isReFetchable("Bash"));
    try testing.expect(isReFetchable("webfetch"));
    try testing.expect(!isReFetchable("edit"));
    try testing.expect(!isReFetchable("write"));
    try testing.expect(!isReFetchable(""));
}
