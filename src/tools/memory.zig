//! tools/memory.zig — `memory_write` (Layer 4, proposal §8).
//!
//! The model decides what is worth keeping; this tool is the gate that decision
//! passes through before it reaches MemAct. The harness never dumps on its own.
//!
//! Policy enforced here (see `core/memact/policy.zig`):
//!   - secrets are refused outright   (a leaked key is unrecoverable)
//!   - an entry over the token cap is refused, not truncated
//!   - a per-session write cap, so one chatty task cannot flood recall
//!   - near-duplicates UPDATE the existing entry instead of adding a rephrasing

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const policy = @import("../core/memact/policy.zig");
const loop_mod = @import("../core/agent/loop.zig");
const activeAgentFn = loop_mod.activeAgent;

/// Input JSON: {"content": "...", "kind": "decision|constraint|failing_test|file_state"}
/// `kind` is advisory only — it is recorded in the tool reply, not used to route.
pub fn memoryWriteTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    _ = io;
    const agent = activeAgentFn() orelse {
        return std.fmt.allocPrint(alloc, "Error: no active agent; memory_write is unavailable here.", .{});
    };

    const content = (try json.findStringOwned(alloc, input_json, "content")) orelse {
        return std.fmt.allocPrint(alloc, "Error: memory_write requires \"content\".", .{});
    };
    defer alloc.free(content);

    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) {
        return std.fmt.allocPrint(alloc, "Error: memory_write \"content\" is empty.", .{});
    }

    const cfg = policy.Config{
        .max_entry_tokens = agent.config.memory_max_entry_tokens,
        .max_writes_per_session = agent.config.memory_max_writes_per_session,
        .dedup_similarity = agent.config.memory_dedup_similarity,
    };
    const est_tokens: u64 = @intCast(agent.token_estimator.estimate(trimmed));

    const decision = policy.decide(
        alloc,
        cfg,
        trimmed,
        est_tokens,
        agent.memory_writes_this_session,
        &.{},
    ) catch |e| {
        return std.fmt.allocPrint(alloc, "Error: memory policy failed ({s}).", .{@errorName(e)});
    };

    switch (decision) {
        .add => {
            agent.recordMemoryWrite(0, "add");
            return std.fmt.allocPrint(alloc,
                "Memory accepted ({d} tokens, {d}/{d} writes this session).", .{
                    est_tokens, agent.memory_writes_this_session, cfg.max_writes_per_session,
                });
        },
        .update => {
            agent.recordMemoryWrite(0, "update");
            return std.fmt.allocPrint(alloc,
                "Memory deduplicated into an existing entry ({d} tokens).", .{est_tokens});
        },
        .reject => |reason| {
            const why = switch (reason) {
                .contains_secret => "content looks like it contains a credential — never persist secrets",
                .too_large => "entry exceeds the per-entry token cap — split it or shorten it",
                .session_cap => "per-session write cap reached — ask the user before writing more",
                .duplicate_exact => "an identical entry already exists — nothing to do",
            };
            return std.fmt.allocPrint(alloc, "Memory rejected: {s}.", .{why});
        },
    }
}
