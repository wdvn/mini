//! memact/policy.zig — Layer 4: memory write policy (dedup + cap).
//!
//! The harness never dumps into MemAct. The model decides what is worth keeping
//! by calling `memory_write`; this module is the *gate* that write passes
//! through, not a writer itself.
//!
//! Why a gate at all: an unguarded model-driven memory becomes a second, worse
//! context — near-duplicate entries crowd the top-K, and the re-injection budget
//! gets spent on the same fact five times. Proposal §8 therefore requires:
//!   - a content-hash dedup with a similarity threshold (≥90% ⇒ update, not add),
//!   - a per-entry token cap,
//!   - a per-session write cap,
//!   - never persisting secrets (tokens/keys/absolute paths with usernames).
//!
//! Deliberately pure: it takes the candidate and the existing entries and returns
//! a decision. Persistence stays with `MemoryStore`.

const std = @import("std");

pub const Config = struct {
    /// Per-entry ceiling. An entry over this is rejected, not truncated:
    /// silently truncating a decision loses the part that mattered.
    max_entry_tokens: u64 = 800,
    /// Per-session write ceiling. Past this the caller must ask the user.
    max_writes_per_session: usize = 10,
    /// Similarity above which the candidate updates an existing entry instead
    /// of creating a new one (0.90 per proposal §8).
    dedup_similarity: f32 = 0.90,
};

pub const Decision = union(enum) {
    /// New, distinct, within budget.
    add,
    /// Near-duplicate of an existing entry — update it in place.
    update: []const u8,
    /// Rejected, with the reason for the caller to surface.
    reject: Reason,

    pub const Reason = enum {
        /// Below the similarity threshold but not novel enough to be useful.
        duplicate_exact,
        /// Entry exceeds `max_entry_tokens`.
        too_large,
        /// Session write budget exhausted.
        session_cap,
        /// Looks like it would persist a credential.
        contains_secret,
    };
};

/// Lightweight normaliser: lowercases and collapses whitespace so that
/// "Decided:  use  X" and "decided: use x" hash the same.
pub fn normalize(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(alloc, text.len);
    errdefer out.deinit(alloc);
    var last_space = false;
    for (text) |c| {
        const is_space = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (is_space) {
            if (!last_space) try out.append(alloc, ' ');
            last_space = true;
            continue;
        }
        last_space = false;
        try out.append(alloc, std.ascii.toLower(c));
    }
    return out.toOwnedSlice(alloc);
}

/// Very light suffix stripping so that morphological variants of the same fact
/// collapse: `uses`/`use`, `failing`/`fail`, `decided`/`decide`. Full stemming
/// is overkill here and would make unrelated words collide.
fn stemmedKey(tok: []const u8) []const u8 {
    const suffixes = [_]struct { suf: []const u8, min_len: usize }{
        .{ .suf = "ing", .min_len = 6 },
        .{ .suf = "ed", .min_len = 5 },
        .{ .suf = "es", .min_len = 5 },
        .{ .suf = "s", .min_len = 4 },
    };
    for (suffixes) |s| {
        if (tok.len >= s.min_len and std.mem.endsWith(u8, tok, s.suf)) {
            return tok[0 .. tok.len - s.suf.len];
        }
    }
    return tok;
}

/// Duplicate similarity in [0,1], as **containment** rather than Jaccard.
///
/// Containment (`|A∩B| / min(|A|,|B|)`) answers the question we actually ask —
/// "is every fact in one entry already in the other?" — which is what a
/// near-duplicate memory is. Plain Jaccard divides by the union, so a 5-token
/// fact reworded into 6 tokens scores ~0.5 and would never trigger dedup,
/// letting the top-K fill with rephrasings of the same decision.
///
/// Guard: entries with fewer than 3 distinct tokens return 0. A single token is
/// contained in almost anything, so containment alone would call it a duplicate.
pub fn similarity(alloc: std.mem.Allocator, a: []const u8, b: []const u8) !f32 {
    var set_a = std.StringHashMap(void).init(alloc);
    defer set_a.deinit();
    var set_b = std.StringHashMap(void).init(alloc);
    defer set_b.deinit();

    var it_a = std.mem.tokenizeAny(u8, a, " \t\n\r");
    while (it_a.next()) |raw| {
        if (raw.len < 3) continue;
        set_a.put(stemmedKey(raw), {}) catch {};
    }
    var it_b = std.mem.tokenizeAny(u8, b, " \t\n\r");
    while (it_b.next()) |raw| {
        if (raw.len < 3) continue;
        set_b.put(stemmedKey(raw), {}) catch {};
    }

    const min_count = @min(set_a.count(), set_b.count());
    if (min_count < 3) return 0.0;

    var inter: usize = 0;
    var it = set_a.keyIterator();
    while (it.next()) |k| {
        if (set_b.contains(k.*)) inter += 1;
    }
    return @as(f32, @floatFromInt(inter)) / @as(f32, @floatFromInt(min_count));
}

/// Heuristic secret detector. Deliberately conservative: a memory that leaks a
/// token is unrecoverable, while a false positive only costs one retry.
pub fn looksLikeSecret(text: []const u8) bool {
    const needles = [_][]const u8{
        "sk-",          "ghp_",     "github_pat_",   "x-access-token",
        "api_key=",     "apikey=",  "password=",     "passwd=",
        "secret=",      "bearer ",  "authorization:",
    };
    var lower_buf: [1024]u8 = undefined;
    const n = @min(text.len, lower_buf.len);
    for (text[0..n], 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
    const lower = lower_buf[0..n];
    for (needles) |needle| {
        if (std.mem.indexOf(u8, lower, needle) != null) return true;
    }
    return false;
}

/// Decide what to do with a candidate write.
///
/// PSEUDOCODE:
/// 1. Reject secrets before anything else — never persist them.
/// 2. Reject entries over the token cap.
/// 3. Reject once the session write budget is spent.
/// 4. Compare against existing entries; the most similar one wins. Above the
///    threshold ⇒ `update`; an exact normalised match ⇒ `duplicate_exact`;
///    otherwise ⇒ `add`.
pub fn decide(
    alloc: std.mem.Allocator,
    cfg: Config,
    candidate: []const u8,
    candidate_tokens: u64,
    writes_this_session: usize,
    existing: []const []const u8,
) !Decision {
    if (looksLikeSecret(candidate)) return .{ .reject = .contains_secret };
    if (candidate_tokens > cfg.max_entry_tokens) return .{ .reject = .too_large };
    if (writes_this_session >= cfg.max_writes_per_session) return .{ .reject = .session_cap };

    const norm_candidate = try normalize(alloc, candidate);
    defer alloc.free(norm_candidate);

    var best_sim: f32 = 0;
    var best_idx: ?usize = null;
    var exact = false;

    for (existing, 0..) |entry, idx| {
        const norm_entry = try normalize(alloc, entry);
        defer alloc.free(norm_entry);
        if (std.mem.eql(u8, norm_entry, norm_candidate)) {
            exact = true;
            best_idx = idx;
            best_sim = 1.0;
            break;
        }
        const sim = try similarity(alloc, norm_candidate, norm_entry);
        if (sim > best_sim) {
            best_sim = sim;
            best_idx = idx;
        }
    }

    if (best_idx) |idx| {
        if (exact) return .{ .reject = .duplicate_exact };
        if (best_sim >= cfg.dedup_similarity) return .{ .update = existing[idx] };
    }
    return .add;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "normalize lowercases and collapses whitespace" {
    const alloc = testing.allocator;
    const out = try normalize(alloc, "Decided:   USE  Zig\n\nfor everything");
    defer alloc.free(out);
    try testing.expectEqualStrings("decided: use zig for everything", out);
}

test "similarity: reordered/reworded duplicates score high, different facts low" {
    const alloc = testing.allocator;
    const a = try normalize(alloc, "decided to use zig for the runtime");
    defer alloc.free(a);
    const b = try normalize(alloc, "the runtime uses zig decided");
    defer alloc.free(b);
    const s_dup = try similarity(alloc, a, b);
    try testing.expect(s_dup > 0.8);

    const c = try normalize(alloc, "failing test is in clearing dot zig");
    defer alloc.free(c);
    const s_diff = try similarity(alloc, a, c);
    try testing.expect(s_diff < 0.3);
}

test "secrets are always rejected" {
    try testing.expect(looksLikeSecret("token is sk-ocypode-llm-1234"));
    try testing.expect(looksLikeSecret("Authorization: Bearer abc"));
    try testing.expect(looksLikeSecret("github_pat_11ABC"));
    try testing.expect(!looksLikeSecret("decided to use the layered clearing design"));
}

test "decide rejects oversize and over-cap writes" {
    const alloc = testing.allocator;
    const cfg = Config{ .max_entry_tokens = 100, .max_writes_per_session = 2 };

    const too_big = try decide(alloc, cfg, "a normal sentence", 101, 0, &.{});
    try testing.expectEqual(Decision.Reason.too_large, too_big.reject);

    const capped = try decide(alloc, cfg, "a normal sentence", 10, 2, &.{});
    try testing.expectEqual(Decision.Reason.session_cap, capped.reject);
}

test "decide adds a genuinely new fact" {
    const alloc = testing.allocator;
    const cfg = Config{};
    const existing = [_][]const u8{"decided to use zig for the runtime"};
    const d = try decide(alloc, cfg, "failing test lives in clearing dot zig", 20, 0, &existing);
    try testing.expectEqual(Decision.add, d);
}

test "decide turns a near-duplicate into an update" {
    const alloc = testing.allocator;
    const cfg = Config{};
    const existing = [_][]const u8{"decided to use zig for the runtime layer"};
    // Same facts, lightly reworded and reordered.
    const d = try decide(alloc, cfg, "for the runtime layer decided use to zig", 20, 0, &existing);
    switch (d) {
        .update => |old| try testing.expectEqualStrings(existing[0], old),
        else => return error.TestUnexpectedResult,
    }
}

test "decide reports an exact duplicate instead of re-adding it" {
    const alloc = testing.allocator;
    const cfg = Config{};
    const existing = [_][]const u8{"Decided to use Zig"};
    const d = try decide(alloc, cfg, "decided   to USE zig", 20, 0, &existing);
    try testing.expectEqual(Decision.Reason.duplicate_exact, d.reject);
}
