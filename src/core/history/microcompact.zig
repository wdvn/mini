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
pub const re_fetchable = [_][]const u8{
    "read",        "file_read", "read_file", "list_dir", "session_diagnostics",
    "bash",        "grep",      "glob",      "webfetch", "web_search",
    "http_request",
};

fn containsLower(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// PSEUDOCODE:
// 1. Match known built-in re-fetchable tool names (case-insensitive).
// 2. For MCP tools (`server__tool`), treat read/search/fetch/get/list/query suffixes
//    as re-fetchable unless they also contain a mutating verb (write/delete/create/...).
pub fn isReFetchable(name: []const u8) bool {
    var lowered: [64]u8 = undefined;
    const n = @min(name.len, lowered.len);
    for (name[0..n], 0..) |c, i| lowered[i] = std.ascii.toLower(c);
    for (re_fetchable) |tool| {
        if (std.mem.eql(u8, lowered[0..n], tool)) return true;
    }
    if (std.mem.indexOf(u8, name, "__")) |sep| {
        const suffix = name[sep + 2 ..];
        const mut_verbs = [_][]const u8{ "write", "delete", "create", "update", "post", "put", "click" };
        for (mut_verbs) |mv| {
            if (containsLower(suffix, mv)) return false;
        }
        const read_verbs = [_][]const u8{ "search", "fetch", "read", "get", "list", "query" };
        for (read_verbs) |rv| {
            if (containsLower(suffix, rv)) return true;
        }
    }
    return false;
}

pub const Config = struct {
    enabled: bool = false,
    /// A single result must exceed this many estimated tokens to be a candidate.
    tool_result_threshold: u64 = 4_000,
    /// The result must have aged this many user turns without being re-requested.
    min_age_turns: usize = 3,
    /// Optional assistant-act age threshold so single-turn autonomous runs still shrink old results (0 disables).
    min_age_acts: usize = 0,
    /// Optional minimum aggregate tokens freed before mutating history (prevents per-act cache thrash; 0 disables).
    min_batch_tokens: u64 = 0,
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

/// Count assistant acts strictly after the given message index so long
/// single-turn autonomous sessions can age out stale oversized results.
fn ageInActs(history: *const History, index: usize) usize {
    const n = history.msgs.items.len;
    var acts: usize = 0;
    var j = index + 1;
    while (j < n) : (j += 1) {
        if (history.msgs.items[j].role == .assistant) acts += 1;
    }
    return acts;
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
            const aged = ageInTurns(self, mi) >= cfg.min_age_turns or
                (cfg.min_age_acts > 0 and ageInActs(self, mi) >= cfg.min_age_acts);
            if (!aged) continue;

            const t = est.estimate(tr.content);
            if (t < cfg.tool_result_threshold) continue;

            candidates.append(self.alloc, .{ mi, bi }) catch continue;
            freed += t;
        }
    }
    if (candidates.items.len == 0 or (cfg.min_batch_tokens > 0 and freed < cfg.min_batch_tokens)) {
        return .{ .shrunk = 0, .tokens_freed = 0 };
    }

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
                .images = b.tool_result.images,
            } };
            shrunk += 1;
        }
        self.alloc.free(msg.content);
        msg.content = rebuilt;
    }

    return .{ .shrunk = shrunk, .tokens_freed = freed };
}

/// Default maximum number of `.image` blocks kept in live history across acts.
pub const DEFAULT_MAX_HISTORY_IMAGES: usize = 3;
/// Hysteresis headroom above `max_keep` before batch-pruning triggers.
/// Larger batch window avoids mutating mid-history every few acts and thrashing the prompt prefix cache.
pub const DEFAULT_IMAGE_PRUNE_HYSTERESIS: usize = 9;
/// Safety byte cap across all live history image base64 payloads.
pub const DEFAULT_IMAGE_PRUNE_MAX_BYTES: usize = 12 * 1024 * 1024;

pub const ImagePruneReport = struct {
    omitted: usize,
    bytes_freed: usize,
};

/// Extract the `image_ordinal`-th file path mentioned after `"Image file: "` or
/// `"Attached image: "` inside `haystack` (slicing up to `" ("` or CR/LF).
/// Falls back to the last matched path if fewer paths than images appear.
fn extractImagePathFromText(haystack: []const u8, image_ordinal: usize) ?[]const u8 {
    // PSEUDOCODE:
    // 1. Scan `haystack` from left to right for either "Image file: " or "Attached image: ".
    // 2. Slice up to " (" or CR/LF and trim whitespace.
    // 3. Return the ordinal match if reached, otherwise remember as last_path.
    const prefixes = [_][]const u8{ "Image file: ", "Attached image: " };
    var match_idx: usize = 0;
    var last_path: ?[]const u8 = null;
    var pos: usize = 0;
    while (pos < haystack.len) {
        var best_found: ?usize = null;
        var best_len: usize = 0;
        for (prefixes) |prefix| {
            if (std.mem.indexOfPos(u8, haystack, pos, prefix)) |found| {
                if (best_found == null or found < best_found.?) {
                    best_found = found;
                    best_len = prefix.len;
                }
            }
        }
        const found = best_found orelse break;
        const after = haystack[found + best_len ..];
        var end = after.len;
        if (std.mem.indexOf(u8, after, " (")) |p_idx| end = @min(end, p_idx);
        if (std.mem.indexOfAny(u8, after, "\r\n")) |nl_idx| end = @min(end, nl_idx);
        const path = std.mem.trim(u8, after[0..end], " \t");
        if (path.len > 0) {
            last_path = path;
            if (match_idx == image_ordinal) return path;
            match_idx += 1;
        }
        pos = found + best_len;
    }
    return last_path;
}

/// Extract the `image_ordinal`-th file path mentioned in `"Image file: <path> ("`
/// or `"Attached image: <path> ("` inside `.tool_result` or `.text` blocks of the same message.
/// Falls back to the last matched path if fewer paths than images appear.
fn extractAttachedImagePath(blocks: []const proto.ContentBlock, image_ordinal: usize) ?[]const u8 {
    // PSEUDOCODE:
    // 1. Scan tool_result and text blocks for image path prefixes.
    // 2. Return the first match at `image_ordinal`, otherwise remember last path seen.
    var remaining = image_ordinal;
    var last_path: ?[]const u8 = null;
    for (blocks) |b| {
        const haystack: []const u8 = switch (b) {
            .tool_result => |tr| tr.content,
            .text => |t| t,
            else => continue,
        };
        if (extractImagePathFromText(haystack, remaining)) |p| {
            last_path = p;
            // Count matches in this block to adjust ordinal for subsequent blocks.
            const prefixes = [_][]const u8{ "Image file: ", "Attached image: " };
            var count: usize = 0;
            var pos: usize = 0;
            while (pos < haystack.len) {
                var best_found: ?usize = null;
                var best_len: usize = 0;
                for (prefixes) |prefix| {
                    if (std.mem.indexOfPos(u8, haystack, pos, prefix)) |found| {
                        if (best_found == null or found < best_found.?) {
                            best_found = found;
                            best_len = prefix.len;
                        }
                    }
                }
                const found = best_found orelse break;
                count += 1;
                pos = found + best_len;
            }
            if (remaining < count) return p;
            remaining -= count;
        }
    }
    return last_path;
}

/// Hysteresis wrapper around `pruneOldImages` to prevent per-turn prompt-cache
/// thrashing and repeated full `history.jsonl` snapshot rewrites.
///
/// Leaves history untouched until total image count exceeds `trigger_above` OR
/// total image payload bytes exceed `max_bytes` (when non-zero); when triggered,
/// batch-evicts oldest seen images down to `max_keep` in one pass.
pub fn pruneOldImagesWithTrigger(self: *History, trigger_above: usize, max_keep: usize, max_bytes: usize) ImagePruneReport {
    // PSEUDOCODE:
    // 1. Count total_images and sum total_bytes across all .image and .tool_result.images blocks.
    // 2. If total_images <= trigger_above and (max_bytes == 0 or total_bytes <= max_bytes), return no-op.
    // 3. Otherwise delegate to pruneOldImages(self, max_keep) to batch-evict down to max_keep.
    var total_images: usize = 0;
    var total_bytes: usize = 0;
    for (self.msgs.items) |msg| {
        for (msg.content) |b| {
            switch (b) {
                .image => |img| {
                    total_images += 1;
                    total_bytes += img.data.len;
                },
                .tool_result => |tr| {
                    for (tr.images) |img| {
                        total_images += 1;
                        total_bytes += img.data.len;
                    }
                },
                else => {},
            }
        }
    }
    const over_count = total_images > trigger_above;
    const over_bytes = max_bytes > 0 and total_bytes > max_bytes;
    if (!over_count and !over_bytes) return .{ .omitted = 0, .bytes_freed = 0 };
    return pruneOldImages(self, max_keep);
}

/// Replace oldest already-seen `.image` blocks (both top-level `.image` and
/// `tool_result.images`) with compact text placeholders
/// `[Old image omitted to save context: <path> (<media_type>)]` (or `<media_type>`
/// when no path is available), keeping at most `max_keep` newest images and
/// strictly protecting unconsumed images after the last assistant message.
pub fn pruneOldImages(self: *History, max_keep: usize) ImagePruneReport {
    // PSEUDOCODE:
    // 1. Find latest assistant message; return no-op if none (all images unseen).
    // 2. Count total images across both top-level `.image` blocks and `tool_result.images`.
    // 3. Walk messages 0..=last_assistant_idx, replacing oldest `total - max_keep`
    //    images with compact placeholder text and freeing raw base64 buffers.
    var last_assistant_idx: ?usize = null;
    var total_images: usize = 0;
    for (self.msgs.items, 0..) |msg, idx| {
        if (msg.role == .assistant) last_assistant_idx = idx;
        for (msg.content) |b| {
            switch (b) {
                .image => total_images += 1,
                .tool_result => |tr| total_images += tr.images.len,
                else => {},
            }
        }
    }
    const cutoff = last_assistant_idx orelse return .{ .omitted = 0, .bytes_freed = 0 };
    if (total_images <= max_keep) return .{ .omitted = 0, .bytes_freed = 0 };

    const to_omit = total_images - max_keep;
    var omitted: usize = 0;
    var bytes_freed: usize = 0;

    var mi: usize = 0;
    while (mi <= cutoff and omitted < to_omit) : (mi += 1) {
        var msg = &self.msgs.items[mi];
        var has_img = false;
        for (msg.content) |b| {
            if (b == .image or (b == .tool_result and b.tool_result.images.len > 0)) {
                has_img = true;
                break;
            }
        }
        if (!has_img) continue;

        const rebuilt = self.alloc.alloc(proto.ContentBlock, msg.content.len) catch break;
        var img_ord: usize = 0;
        for (msg.content, 0..) |b, bi| {
            switch (b) {
                .image => |img| {
                    if (omitted < to_omit) {
                        const placeholder = (if (extractAttachedImagePath(msg.content, img_ord)) |path|
                            std.fmt.allocPrint(self.alloc, prompts_mod.omitted_image_path_fmt, .{ path, img.media_type })
                        else
                            std.fmt.allocPrint(self.alloc, prompts_mod.omitted_image_mime_fmt, .{img.media_type})) catch {
                            rebuilt[bi] = b;
                            img_ord += 1;
                            continue;
                        };
                        bytes_freed += img.data.len;
                        self.alloc.free(img.data);
                        self.alloc.free(img.media_type);
                        rebuilt[bi] = .{ .text = placeholder };
                        omitted += 1;
                    } else {
                        rebuilt[bi] = b;
                    }
                    img_ord += 1;
                },
                .tool_result => |tr| {
                    if (tr.images.len == 0 or omitted >= to_omit) {
                        rebuilt[bi] = b;
                        continue;
                    }
                    const omit_count = @min(tr.images.len, to_omit - omitted);
                    const keep_count = tr.images.len - omit_count;

                    var content_buf = std.ArrayList(u8).empty;
                    var build_ok = true;
                    content_buf.appendSlice(self.alloc, tr.content) catch {
                        build_ok = false;
                    };
                    if (build_ok) {
                        var k: usize = 0;
                        while (k < omit_count) : (k += 1) {
                            const img = tr.images[k];
                            if (content_buf.items.len > 0) {
                                content_buf.append(self.alloc, '\n') catch {
                                    build_ok = false;
                                    break;
                                };
                            }
                            const placeholder = (if (extractImagePathFromText(tr.content, k)) |path|
                                std.fmt.allocPrint(self.alloc, prompts_mod.omitted_image_path_fmt, .{ path, img.media_type })
                            else
                                std.fmt.allocPrint(self.alloc, prompts_mod.omitted_image_mime_fmt, .{img.media_type})) catch {
                                build_ok = false;
                                break;
                            };
                            defer self.alloc.free(placeholder);
                            content_buf.appendSlice(self.alloc, placeholder) catch {
                                build_ok = false;
                                break;
                            };
                        }
                    }

                    if (!build_ok) {
                        content_buf.deinit(self.alloc);
                        rebuilt[bi] = b;
                        continue;
                    }

                    const new_content = content_buf.toOwnedSlice(self.alloc) catch {
                        content_buf.deinit(self.alloc);
                        rebuilt[bi] = b;
                        continue;
                    };

                    const kept_imgs: []proto.ImageBlock = if (keep_count == 0)
                        &.{}
                    else
                        self.alloc.alloc(proto.ImageBlock, keep_count) catch {
                            self.alloc.free(new_content);
                            rebuilt[bi] = b;
                            continue;
                        };
                    if (keep_count > 0) {
                        @memcpy(kept_imgs, tr.images[omit_count..]);
                    }

                    for (tr.images[0..omit_count]) |img| {
                        bytes_freed += img.data.len;
                        self.alloc.free(img.data);
                        self.alloc.free(img.media_type);
                    }
                    self.alloc.free(tr.images);
                    self.alloc.free(tr.content);

                    rebuilt[bi] = .{ .tool_result = .{
                        .tool_use_id = tr.tool_use_id,
                        .content = new_content,
                        .is_error = tr.is_error,
                        .images = kept_imgs,
                    } };
                    omitted += omit_count;
                },
                else => rebuilt[bi] = b,
            }
        }
        self.alloc.free(msg.content);
        msg.content = rebuilt;
    }

    return .{ .omitted = omitted, .bytes_freed = bytes_freed };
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

fn addAttachedImageTurn(alloc: std.mem.Allocator, h: *History, id: []const u8, path: []const u8, mime: []const u8, data_len: usize) !void {
    const a_blocks = try alloc.alloc(proto.ContentBlock, 1);
    a_blocks[0] = .{ .tool_use = .{ .id = try alloc.dupe(u8, id), .name = try alloc.dupe(u8, "file_read"), .input_json = try alloc.dupe(u8, "{}") } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });

    const note = try std.fmt.allocPrint(alloc, "Attached image: {s} ({s}, {d} bytes)", .{ path, mime, data_len });
    const img_data = try alloc.alloc(u8, data_len);
    @memset(img_data, 'A');
    const u_blocks = try alloc.alloc(proto.ContentBlock, 2);
    u_blocks[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, id), .content = note, .is_error = false } };
    u_blocks[1] = .{ .image = .{ .data = img_data, .media_type = try alloc.dupe(u8, mime) } };
    try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });
}

fn addToolResultImagesTurn(
    alloc: std.mem.Allocator,
    h: *History,
    id: []const u8,
    tool_name: []const u8,
    note_text: []const u8,
    count: usize,
    mime: []const u8,
    data_len: usize,
) !void {
    const a_blocks = try alloc.alloc(proto.ContentBlock, 1);
    a_blocks[0] = .{ .tool_use = .{ .id = try alloc.dupe(u8, id), .name = try alloc.dupe(u8, tool_name), .input_json = try alloc.dupe(u8, "{}") } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = a_blocks });

    const imgs = try alloc.alloc(proto.ImageBlock, count);
    for (0..count) |i| {
        const d = try alloc.alloc(u8, data_len);
        @memset(d, 'D');
        imgs[i] = .{ .data = d, .media_type = try alloc.dupe(u8, mime) };
    }
    const u_blocks = try alloc.alloc(proto.ContentBlock, 1);
    u_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try alloc.dupe(u8, id),
        .content = try alloc.dupe(u8, note_text),
        .is_error = false,
        .images = imgs,
    } };
    try h.msgs.append(alloc, .{ .role = .user, .content = u_blocks });
}

test "pruneOldImages replaces older attached images with path/media_type placeholder and keeps newest N" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("inspect images");
    try addAttachedImageTurn(alloc, &h, "c1", "/tmp/p1.png", "image/png", 512);
    try addAttachedImageTurn(alloc, &h, "c2", "/tmp/p2.png", "image/png", 512);
    try addAttachedImageTurn(alloc, &h, "c3", "/tmp/p3.png", "image/png", 512);
    try addAttachedImageTurn(alloc, &h, "c4", "/tmp/p4.png", "image/png", 512);
    try addAttachedImageTurn(alloc, &h, "c5", "/tmp/p5.png", "image/png", 512);
    try h.addAssistantText("done looking");

    const rep = pruneOldImages(&h, 2);
    try testing.expectEqual(@as(usize, 3), rep.omitted);
    try testing.expectEqual(@as(usize, 3 * 512), rep.bytes_freed);

    try testing.expect(h.msgs.items[2].content[1] == .text);
    try testing.expectEqualStrings("[Old image omitted to save context: /tmp/p1.png (image/png)]", h.msgs.items[2].content[1].text);
    try testing.expect(h.msgs.items[4].content[1] == .text);
    try testing.expectEqualStrings("[Old image omitted to save context: /tmp/p2.png (image/png)]", h.msgs.items[4].content[1].text);
    try testing.expect(h.msgs.items[6].content[1] == .text);
    try testing.expectEqualStrings("[Old image omitted to save context: /tmp/p3.png (image/png)]", h.msgs.items[6].content[1].text);
    try testing.expect(h.msgs.items[8].content[1] == .image);
    try testing.expect(h.msgs.items[10].content[1] == .image);
}

test "pruneOldImages protects unconsumed images after last assistant message" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("start");
    try addAttachedImageTurn(alloc, &h, "c1", "/tmp/old1.png", "image/png", 256);
    try addAttachedImageTurn(alloc, &h, "c2", "/tmp/old2.png", "image/png", 256);
    try addAttachedImageTurn(alloc, &h, "c3", "/tmp/old3.png", "image/png", 256);
    try h.addAssistantText("ready for fresh images");

    // 4 unconsumed images in trailing user message after last assistant turn.
    const fresh_blocks = try alloc.alloc(proto.ContentBlock, 4);
    for (0..4) |idx| {
        const d = try alloc.alloc(u8, 128);
        @memset(d, 'B');
        fresh_blocks[idx] = .{ .image = .{ .data = d, .media_type = try alloc.dupe(u8, "image/png") } };
    }
    try h.msgs.append(alloc, .{ .role = .user, .content = fresh_blocks });

    const rep = pruneOldImages(&h, 3);
    try testing.expectEqual(@as(usize, 3), rep.omitted);
    try testing.expectEqual(@as(usize, 3 * 256), rep.bytes_freed);
    // All 4 trailing unconsumed images must remain intact.
    for (h.msgs.items[h.msgs.items.len - 1].content) |b| {
        try testing.expect(b == .image);
    }
}

test "pruneOldImages uses media_type fallback when no Attached image path exists" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    const blocks = try alloc.alloc(proto.ContentBlock, 2);
    blocks[0] = .{ .text = try alloc.dupe(u8, "look at this") };
    const d = try alloc.alloc(u8, 300);
    @memset(d, 'C');
    blocks[1] = .{ .image = .{ .data = d, .media_type = try alloc.dupe(u8, "image/jpeg") } };
    try h.msgs.append(alloc, .{ .role = .user, .content = blocks });
    try h.addAssistantText("seen");

    const rep = pruneOldImages(&h, 0);
    try testing.expectEqual(@as(usize, 1), rep.omitted);
    try testing.expectEqualStrings("[Old image omitted to save context: image/jpeg]", h.msgs.items[0].content[1].text);
}

test "pruneOldImages prunes tool_result.images partially and fully and protects trailing unseen" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    try h.addUser("inspect native tool images");
    try addToolResultImagesTurn(
        alloc,
        &h,
        "tr1",
        "file_read",
        "Image file: /tmp/foo.png (image/png, 10x10, 200 bytes)",
        1,
        "image/png",
        200,
    );
    try addToolResultImagesTurn(
        alloc,
        &h,
        "tr2",
        "browser__screenshot",
        "Image file: /tmp/s1.png (image/png, 100 bytes)\nImage file: /tmp/s2.png (image/png, 100 bytes)",
        2,
        "image/png",
        100,
    );
    try h.addAssistantText("saw all 3");

    // Trailing unseen tool_result image after last assistant must be protected.
    try addToolResultImagesTurn(
        alloc,
        &h,
        "tr3",
        "file_read",
        "Image file: /tmp/fresh.png (image/png, 300 bytes)",
        1,
        "image/png",
        300,
    );

    // Total images = 4; keep 2 => omit 2 (1 from tr1, 1 of 2 from tr2).
    const rep = pruneOldImages(&h, 2);
    try testing.expectEqual(@as(usize, 2), rep.omitted);
    try testing.expectEqual(@as(usize, 300), rep.bytes_freed);

    const tr1 = h.msgs.items[2].content[0].tool_result;
    try testing.expectEqual(@as(usize, 0), tr1.images.len);
    try testing.expect(std.mem.indexOf(u8, tr1.content, "[Old image omitted to save context: /tmp/foo.png (image/png)]") != null);

    const tr2 = h.msgs.items[4].content[0].tool_result;
    try testing.expectEqual(@as(usize, 1), tr2.images.len);
    try testing.expect(std.mem.indexOf(u8, tr2.content, "[Old image omitted to save context: /tmp/s1.png (image/png)]") != null);

    // Trailing unseen image remains intact.
    const tr3 = h.msgs.items[7].content[0].tool_result;
    try testing.expectEqual(@as(usize, 1), tr3.images.len);
}

test "pruneOldImagesWithTrigger batches eviction via hysteresis and respects max_bytes" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // Add 6 seen images (100 bytes each): stays <= trigger_above (6) and <= max_bytes (12MB).
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        try addAttachedImageTurn(alloc, &h, "tid", "/tmp/img.png", "image/png", 100);
        try h.addAssistantText("ok");
        if (i >= 3) {
            const rep = pruneOldImagesWithTrigger(&h, 6, 3, DEFAULT_IMAGE_PRUNE_MAX_BYTES);
            try testing.expectEqual(@as(usize, 0), rep.omitted);
        }
    }

    // 7th seen image exceeds trigger_above (6): batch-prunes 4 down to keep 3.
    try addAttachedImageTurn(alloc, &h, "tid7", "/tmp/img7.png", "image/png", 100);
    try h.addAssistantText("ok");
    const batch_rep = pruneOldImagesWithTrigger(&h, 6, 3, DEFAULT_IMAGE_PRUNE_MAX_BYTES);
    try testing.expectEqual(@as(usize, 4), batch_rep.omitted);
    try testing.expectEqual(@as(usize, 400), batch_rep.bytes_freed);

    // Byte cap triggers even when count <= trigger_above.
    var h2 = History.init(alloc);
    defer h2.deinit();
    try addAttachedImageTurn(alloc, &h2, "big1", "/tmp/huge1.png", "image/png", 400);
    try h2.addAssistantText("ok");
    try addAttachedImageTurn(alloc, &h2, "big2", "/tmp/huge2.png", "image/png", 400);
    try h2.addAssistantText("ok");
    const byte_rep = pruneOldImagesWithTrigger(&h2, 6, 1, 500);
    try testing.expectEqual(@as(usize, 1), byte_rep.omitted);
    try testing.expectEqual(@as(usize, 400), byte_rep.bytes_freed);
}

test "isReFetchable includes file_read and read-only MCP tools while excluding mutating MCP tools" {
    try testing.expect(isReFetchable("file_read"));
    try testing.expect(isReFetchable("read_file"));
    try testing.expect(isReFetchable("list_dir"));
    try testing.expect(isReFetchable("session_diagnostics"));
    try testing.expect(isReFetchable("parallel__web_search"));
    try testing.expect(isReFetchable("parallel__web_fetch"));
    try testing.expect(!isReFetchable("memory__write_fact"));
    try testing.expect(!isReFetchable("github__create_issue"));
    try testing.expect(!isReFetchable("file_edit"));
}

test "microcompact ages by assistant acts in single turn and respects min_batch_tokens" {
    const alloc = testing.allocator;
    var h = History.init(alloc);
    defer h.deinit();

    // One single user turn with an oversized file_read result followed by 4 assistant acts.
    try h.addUser("do long autonomous work");
    const tu_blocks = try alloc.alloc(proto.ContentBlock, 1);
    tu_blocks[0] = .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_big"),
        .name = try alloc.dupe(u8, "file_read"),
        .input_json = try alloc.dupe(u8, "{}"),
    } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = tu_blocks });

    const big_body = try alloc.alloc(u8, 20_000);
    @memset(big_body, 'x');
    const tr_blocks = try alloc.alloc(proto.ContentBlock, 1);
    tr_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try alloc.dupe(u8, "call_big"),
        .content = big_body,
        .is_error = false,
    } };
    try h.msgs.append(alloc, .{ .role = .user, .content = tr_blocks });

    var i: usize = 0;
    while (i < 4) : (i += 1) try h.addAssistantText("working");

    // fakeEst returns len/4 = 5000 tokens. Batch gate of 10000 blocks single 5000-token shrink.
    const blocked = shrinkOversizedToolResults(&h, .{
        .enabled = true,
        .tool_result_threshold = 4_000,
        .min_age_turns = 3,
        .min_age_acts = 3,
        .min_batch_tokens = 10_000,
    }, .{ .ctx = @ptrFromInt(1), .f = fakeEst });
    try testing.expectEqual(@as(usize, 0), blocked.shrunk);

    // Lower batch gate allows act-aged shrink even though user turn count after result is 0.
    const rep = shrinkOversizedToolResults(&h, .{
        .enabled = true,
        .tool_result_threshold = 4_000,
        .min_age_turns = 3,
        .min_age_acts = 3,
        .min_batch_tokens = 4_000,
    }, .{ .ctx = @ptrFromInt(1), .f = fakeEst });
    try testing.expectEqual(@as(usize, 1), rep.shrunk);
    try testing.expectEqual(@as(u64, 5_000), rep.tokens_freed);
}
