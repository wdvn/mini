//! Aggregate runner for the layered-context modules (proposal §5–§7 & issue #117).
//! Exists so `zig build test-layered` can run just these without the full
//! `test-unit` aggregate (which OOMs on small machines).
const std = @import("std");
const testing = std.testing;
const mini = @import("mini");
const proto = mini.proto;
const history_mod = mini.history_mod;
const compaction = history_mod.compaction;
const compact = history_mod.compact;
const microcompact = history_mod.microcompact;
const config_mod = mini.config_mod;
const agent_mod = mini.agent_mod;

fn estBy4(ctx: *anyopaque, text: []const u8) u64 {
    _ = ctx;
    return @intCast(text.len / 4);
}

fn historyEstTokens(h: *const history_mod.History) u64 {
    var total: u64 = 0;
    for (h.msgs.items) |msg| {
        for (msg.content) |cb| {
            switch (cb) {
                .text => |t| total += t.len / 4,
                .tool_result => |tr| total += tr.content.len / 4,
                .tool_use => |tu| total += tu.input_json.len / 4,
                .thinking => |th| total += th.thinking.len / 4,
                .image => {},
            }
        }
    }
    return total;
}

fn appendToolPair(h: *history_mod.History, alloc: std.mem.Allocator, id: []const u8, name: []const u8, result_bytes: usize) !void {
    const tu_blocks = try alloc.alloc(proto.ContentBlock, 1);
    tu_blocks[0] = .{ .tool_use = .{
        .id = try alloc.dupe(u8, id),
        .name = try alloc.dupe(u8, name),
        .input_json = try alloc.dupe(u8, "{\"cmd\":\"ls\"}"),
    } };
    try h.msgs.append(alloc, .{ .role = .assistant, .content = tu_blocks, .tier = .recent });

    const body = try alloc.alloc(u8, result_bytes);
    @memset(body, 'x');
    const tr_blocks = try alloc.alloc(proto.ContentBlock, 1);
    tr_blocks[0] = .{ .tool_result = .{
        .tool_use_id = try alloc.dupe(u8, id),
        .content = body,
        .is_error = false,
    } };
    try h.msgs.append(alloc, .{ .role = .user, .content = tr_blocks, .tier = .recent });
}

test "issue #117: default config disables permanent Layer 1 and fixes threshold inversion" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("MINI_LLM_URL", "http://127.0.0.1:8000/v1");

    const b = try config_mod.Config.resolveBackendSettings(&env);
    const m = config_mod.Config.resolveMemActSettings(&env, b.openai_url, b.anthropic_key);
    const l = config_mod.resolvers.resolveLoopAndExecutionSettings(&env);

    try testing.expect(!l.clearing_enabled);
    try testing.expect(l.clearing_fallback_on_breaker);
    try testing.expect(l.micro_compact_enabled);
    try testing.expect(l.compaction_enabled);
    try testing.expectApproxEqAbs(@as(f32, 0.75), m.ctx_compact_threshold, 0.001);
    try testing.expectEqual(@as(u64, 20_000), l.compaction_keep_recent_tokens);
    try testing.expectEqual(@as(usize, 2), l.compaction_keep_recent_min_turns);
    try testing.expectEqual(@as(u64, 4_000), l.compaction_summary_max_tokens);
    try testing.expect(l.compaction_cheap_summarizer);
    try testing.expectEqual(@as(usize, 3), l.repeat_command_threshold);
    try testing.expectApproxEqAbs(@as(f32, 0.9), l.read_only_ratio_guard, 0.001);
}

test "issue #117: effectiveThreshold and headroomOk reserve output + safety margin" {
    const cfg = compaction.Config{
        .enabled = true,
        .threshold_ratio = 0.75,
        .effective_window = 128_000,
        .max_output_tokens = 24_000,
        .safety_margin_tokens = 19_200,
    };
    // min(0.75 * 128k = 96k, 128k - 24k - 19.2k = 84.8k) = 84.8k
    try testing.expectEqual(@as(u64, 84_800), compaction.effectiveThreshold(cfg));
    try testing.expect(compaction.headroomOk(cfg, 84_800));
    try testing.expect(!compaction.headroomOk(cfg, 84_801));

    // When reserves exceed window (e.g. small local Ollama 8k window), ratio arm still applies.
    const small = compaction.Config{
        .enabled = true,
        .threshold_ratio = 0.75,
        .effective_window = 8_192,
        .max_output_tokens = 24_000,
        .safety_margin_tokens = 1_228,
    };
    try testing.expectEqual(@as(u64, 6_144), compaction.effectiveThreshold(small));
}

test "issue #117: validateSummary enforces non-empty, cap, progress, and required schema" {
    const cfg = compaction.Config{ .summary_max_tokens = 500 };
    try testing.expectEqual(compaction.FailureReason.empty_summary, compaction.validateSummary(cfg, "   \n", 0, 1000, true, true).?);
    try testing.expectEqual(compaction.FailureReason.summary_too_large, compaction.validateSummary(cfg, "## Goal\n## Progress\n## Next Steps", 501, 1000, true, true).?);
    try testing.expectEqual(compaction.FailureReason.no_progress, compaction.validateSummary(cfg, "## Goal\n## Progress\n## Next Steps", 400, 400, true, true).?);
    try testing.expectEqual(compaction.FailureReason.missing_schema, compaction.validateSummary(cfg, "short summary without headings", 10, 1000, true, true).?);

    const good = "## Goal\nFix #117\n## Progress\n### Done\n- [x] wired\n## Next Steps\n1. Test";
    try testing.expect(compaction.validateSummary(cfg, good, 30, 1000, true, true) == null);
    // Custom instruction skips default headings check.
    try testing.expect(compaction.validateSummary(cfg, "custom ok", 5, 1000, true, false) == null);
}

test "issue #117: 200-act single-turn read-only simulation compacts <= 5 times and merges summaries" {
    const alloc = testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    try h.addUser("original goal: fix issue 117");

    const cfg = compaction.Config{
        .enabled = true,
        .threshold_ratio = 0.75,
        .effective_window = 128_000,
        .max_output_tokens = 24_000,
        .safety_margin_tokens = 19_200,
        .keep_recent_tokens = 20_000,
        .keep_recent_min_turns = 2,
        .summary_max_tokens = 4_000,
        .min_dropped_tokens = 2_000,
    };
    var st = compaction.State{};
    var compactions: usize = 0;

    // 200 acts * ~1500 tokens each = ~300k tokens total (> 3x effective window).
    var act: usize = 0;
    while (act < 200) : (act += 1) {
        const id = try std.fmt.allocPrint(alloc, "call_{d}", .{act});
        defer alloc.free(id);
        try appendToolPair(&h, alloc, id, "bash", 6_000);

        const est_now = historyEstTokens(&h);
        if (compaction.shouldCompactReason(cfg, &st, .threshold, est_now)) {
            const plan = compaction.planCompaction(&h, cfg, estBy4, undefined);
            try testing.expect(plan.dropped > 0);
            try testing.expect(plan.keep_anchor != null);
            try testing.expectEqual(@as(usize, 0), plan.keep_anchor.?);

            const prev = compaction.extractPreviousSummary(&h);
            const summary = if (prev) |p|
                try std.fmt.allocPrint(alloc, "{s}\n- [x] act {d}", .{ p, act })
            else
                try std.fmt.allocPrint(alloc, "## Goal\nfix issue 117\n## Progress\n### Done\n- [x] act {d}\n## Next Steps\n1. Ship\n## read-files\n- src/core/history/compaction.zig\n## offload\n- /tmp/phase_{d}.txt", .{ act, compactions });
            defer alloc.free(summary);

            const sum_tok: u64 = @intCast(summary.len / 4);
            try testing.expect(compaction.validateSummary(cfg, summary, sum_tok, plan.dropped_tokens, true, true) == null);

            try compact.compactAtPlan(&h, plan, summary);
            const after = historyEstTokens(&h);
            try testing.expect(compaction.headroomOk(cfg, after));
            try testing.expect(!h.ensureOpenAICompatible());
            st.recordReasonSuccess(.threshold, sum_tok, plan.dropped, est_now, after);
            compactions += 1;
        }
    }

    try testing.expect(compactions >= 3);
    try testing.expect(compactions <= 5);
    try testing.expectEqualStrings("original goal: fix issue 117", h.msgs.items[0].content[0].text);
    const merged = h.msgs.items[1].content[0].text;
    try testing.expect(std.mem.indexOf(u8, merged, "## Goal\nfix issue 117") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "## Next Steps\n1. Ship") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "src/core/history/compaction.zig") != null);
    try testing.expect(std.mem.indexOf(u8, merged, "/tmp/phase_0.txt") != null);
    try testing.expect(!h.ensureOpenAICompatible());
}

test "issue #117: long active turn in multi-turn session preserves active prompt and tail pairing" {
    const alloc = testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    try h.addUser("old turn prompt");
    try h.addAssistantText("old reply");
    h.markActiveTurnStart();
    try h.addUser("active turn prompt");

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        const id = try std.fmt.allocPrint(alloc, "t_{d}", .{i});
        defer alloc.free(id);
        try appendToolPair(&h, alloc, id, "bash", 16_000); // 4k tokens each = 40k total
    }

    const cfg = compaction.Config{
        .enabled = true,
        .keep_recent_tokens = 12_000,
        .keep_recent_min_turns = 2,
        .min_dropped_tokens = 2_000,
    };
    const plan = compaction.planCompaction(&h, cfg, estBy4, undefined);
    try testing.expect(plan.dropped > 0);
    try testing.expectEqual(@as(?usize, 2), plan.keep_anchor);

    try compact.compactAtPlan(&h, plan, "## Goal\nactive\n## Progress\nok\n## Next Steps\n1. continue");
    try testing.expectEqualStrings("active turn prompt", h.msgs.items[0].content[0].text);
    try testing.expect(h.msgs.items[1].tier.? == .summarized);
    try testing.expectEqual(@as(usize, 0), h.active_turn_start);
    try testing.expect(!h.ensureOpenAICompatible());
}

test "issue #117: breaker trips after failures, blocks auto, manual bypasses and recovers" {
    const cfg = compaction.Config{ .enabled = true, .threshold_ratio = 0.75, .effective_window = 128_000, .max_consecutive_failures = 3 };
    var st = compaction.State{};

    try testing.expect(!st.recordFailure(3));
    try testing.expect(!st.recordFailure(3));
    try testing.expect(st.recordFailure(3));
    try testing.expect(!compaction.shouldCompactReason(cfg, &st, .threshold, 120_000));
    try testing.expect(!compaction.shouldCompactReason(cfg, &st, .phase, 120_000));
    try testing.expect(!compaction.shouldCompactReason(cfg, &st, .overflow, 120_000));
    try testing.expect(compaction.shouldCompactReason(cfg, &st, .manual, 0));

    st.recordReasonSuccess(.manual, 200, 10, 100_000, 20_000);
    try testing.expect(!st.tripped);
    try testing.expect(compaction.shouldCompactReason(cfg, &st, .threshold, 120_000));
    try testing.expectEqual(@as(usize, 1), st.counts_by_reason[@intFromEnum(compaction.CompactReason.manual)]);
    try testing.expectEqual(@as(usize, 10), st.total_dropped_msgs);
    try testing.expectEqual(@as(u64, 80_000), st.total_tokens_freed);
}

test "issue #117: microcompact preserves offload path, reports per-block tokens, and protects trailing batch" {
    const alloc = testing.allocator;
    var h = history_mod.History.init(alloc);
    defer h.deinit();

    try h.addUser("start");
    try appendToolPair(&h, alloc, "r1", "read", 40_000); // 10k tokens
    try appendToolPair(&h, alloc, "r2", "read", 60_000); // 15k tokens
    try h.addUser("later turn");
    // Unconsumed trailing oversized read (must NOT be shrunk even with min_age_turns = 0)
    try appendToolPair(&h, alloc, "r_trailing", "read", 40_000);

    const Writer = struct {
        fn write(ctx: *anyopaque, tool_name: []const u8, tool_use_id: []const u8, content: []const u8) ?[]u8 {
            _ = ctx;
            _ = content;
            return std.fmt.allocPrint(alloc, "/tmp/offload_{s}_{s}.txt", .{ tool_name, tool_use_id }) catch null;
        }
    };
    const out = microcompact.shrinkOversizedToolResultsWithOffload(
        &h,
        .{ .enabled = true, .tool_result_threshold = 8_000, .min_age_turns = 0 },
        .{ .ctx = undefined, .f = estBy4 },
        .{ .ctx = undefined, .f = Writer.write },
    );
    try testing.expectEqual(@as(usize, 2), out.shrunk);
    try testing.expectEqual(@as(u64, 25_000), out.tokens_freed);

    for (h.msgs.items) |msg| {
        for (msg.content) |cb| {
            if (cb != .tool_result) continue;
            if (std.mem.eql(u8, cb.tool_result.tool_use_id, "r1")) {
                try testing.expect(std.mem.indexOf(u8, cb.tool_result.content, "10000 tokens") != null);
                try testing.expect(std.mem.indexOf(u8, cb.tool_result.content, "/tmp/offload_read_r1.txt") != null);
            } else if (std.mem.eql(u8, cb.tool_result.tool_use_id, "r2")) {
                try testing.expect(std.mem.indexOf(u8, cb.tool_result.content, "15000 tokens") != null);
                try testing.expect(std.mem.indexOf(u8, cb.tool_result.content, "/tmp/offload_read_r2.txt") != null);
            } else if (std.mem.eql(u8, cb.tool_result.tool_use_id, "r_trailing")) {
                try testing.expectEqual(@as(usize, 40_000), cb.tool_result.content.len);
            }
        }
    }
}

test "issue #117: loop guard detects repeated commands and high read-only ratio" {
    const alloc = testing.allocator;
    var agent: agent_mod.AgentLoop = undefined;
    agent.alloc = alloc;
    agent.turn_cmd_counts = .empty;
    defer agent.turn_cmd_counts.deinit(alloc);
    agent.turn_total_tool_calls = 0;
    agent.turn_readonly_tool_calls = 0;
    agent.turn_write_tool_calls = 0;
    agent.turn_readonly_warned = false;
    agent.turn_write_warned = false;

    try testing.expect(agent_mod.AgentLoop.recordLoopGuardToolCall(&agent, "bash", "{\"command\":\"ls\"}", 3, 0.9) == null);
    try testing.expect(agent_mod.AgentLoop.recordLoopGuardToolCall(&agent, "bash", "{\"command\":\"ls\"}", 3, 0.9) == null);
    const n3 = agent_mod.AgentLoop.recordLoopGuardToolCall(&agent, "bash", "{\"command\":\"ls\"}", 3, 0.9).?;
    try testing.expectEqual(@as(usize, 3), n3.repeat);

    // Distinct read-only calls up to 12 total with 0 writes trigger readonly_ratio warning.
    var k: usize = 0;
    var saw_ro_warn = false;
    while (k < 12) : (k += 1) {
        var buf: [64]u8 = undefined;
        const args = try std.fmt.bufPrint(&buf, "{{\"command\":\"ls dir_{d}\"}}", .{k});
        if (agent_mod.AgentLoop.recordLoopGuardToolCall(&agent, "bash", args, 3, 0.9)) |notice| {
            if (notice == .readonly_ratio) saw_ro_warn = true;
        }
    }
    try testing.expect(saw_ro_warn);
    try testing.expect(agent_mod.AgentLoop.isMutatingShellCommand("bash", "{\"command\":\"sed -i 's/a/b/' f.txt\"}"));
    try testing.expect(!agent_mod.AgentLoop.isMutatingShellCommand("bash", "{\"command\":\"ls -la\"}"));
}

test "issue #117: breaker OPEN pauses Layer 3 and fallback ladder frees context while preserving offload path" {
    const alloc = testing.allocator;
    var cfg: config_mod.Config = undefined;
    cfg.compaction_enabled = true;
    cfg.ctx_compact_threshold = 0.75;
    cfg.context_window = 128_000;
    cfg.ctx_safety_margin = 0.15;
    cfg.max_tokens = 24_000;
    cfg.compaction_keep_recent_tokens = 20_000;
    cfg.compaction_keep_recent_min_turns = 2;
    cfg.compaction_summary_max_tokens = 4_000;
    cfg.compaction_max_consecutive_failures = 3;
    cfg.micro_compact_enabled = true;
    cfg.micro_compact_tool_result_threshold = 8_000;
    cfg.micro_compact_min_age_turns = 3;
    cfg.clearing_enabled = false;
    cfg.clearing_fallback_on_breaker = true;
    cfg.clearing_effective_window = 128_000;
    cfg.clearing_keep_tool_uses = 1;
    cfg.clearing_clear_at_least = 1;
    cfg.clearing_exclude_tools = "memory_write,compact";
    cfg.system_prompt = "sys";

    var agent: agent_mod.AgentLoop = undefined;
    agent.alloc = alloc;
    agent.io = testing.io;
    agent.config = &cfg;
    agent.history = history_mod.History.init(alloc);
    defer agent.history.deinit();
    agent.token_estimator = mini.tokens_mod.TokenEstimator.init(alloc);
    defer agent.token_estimator.deinit();
    agent.compaction_state = .{};
    agent.journal = null;
    agent.task_mgr = null;
    agent.last_measured_input_tokens = 0;
    agent.clearing_tokens_freed = 0;
    agent.clearing_passes = 0;
    agent.micro_compact_shrunk = 0;
    agent.micro_compact_tokens_freed = 0;

    try agent.history.addUser("goal");
    // Build 3 tool pairs; oldest includes a smartTruncate offload pointer.
    try appendToolPair(&agent.history, alloc, "old_0", "bash", 8_000);
    const old_tr = agent.history.msgs.items[2].content[0].tool_result;
    const pad = try alloc.alloc(u8, 8_000);
    defer alloc.free(pad);
    @memset(pad, 'z');
    const with_offload = try std.fmt.allocPrint(alloc, "{s}[... omitted · full output: /tmp/mini_test_offload.txt]", .{pad});
    const replaced = try alloc.alloc(proto.ContentBlock, 1);
    replaced[0] = .{ .tool_result = .{ .tool_use_id = old_tr.tool_use_id, .content = with_offload, .is_error = false } };
    alloc.free(old_tr.content);
    alloc.free(agent.history.msgs.items[2].content);
    agent.history.msgs.items[2].content = replaced;
    try appendToolPair(&agent.history, alloc, "old_1", "bash", 8_000);
    try appendToolPair(&agent.history, alloc, "new_2", "bash", 8_000);

    // Trip breaker -> auto Layer 3 must return .noop = .breaker_open and log once.
    _ = agent.compaction_state.recordFailure(3);
    _ = agent.compaction_state.recordFailure(3);
    _ = agent.compaction_state.recordFailure(3);
    try testing.expect(agent.compaction_state.tripped);
    const outcome = agent.compactLayer3(1, .{ .reason = .threshold });
    try testing.expect(outcome == .noop);
    try testing.expectEqual(compaction.NoopReason.breaker_open, outcome.noop);
    try testing.expect(agent.compaction_state.tripped_logged);

    // Fallback ladder must clear old results while preserving disk pointer and newest tool result.
    const freed = agent.runFallbackLadder(1, "breaker-open", false);
    try testing.expect(freed > 0);
    try testing.expect(agent.clearing_passes == 1);
    try testing.expect(std.mem.indexOf(u8, agent.history.msgs.items[2].content[0].tool_result.content, "/tmp/mini_test_offload.txt") != null);
    try testing.expectEqual(@as(usize, 8_000), agent.history.msgs.items[6].content[0].tool_result.content.len);
}

test "regression: AgentLoop.runMicroCompact offloads oversized result via Writer without segfault" {
    const alloc = testing.allocator;
    const io = testing.io;
    defer std.Io.Dir.cwd().deleteTree(io, "/tmp/test_mini_offload") catch {};

    var cfg: config_mod.Config = undefined;
    cfg.micro_compact_enabled = true;
    cfg.micro_compact_tool_result_threshold = 4_000;
    cfg.micro_compact_min_age_turns = 3;
    cfg.system_prompt = "sys";

    var agent: agent_mod.AgentLoop = undefined;
    agent.alloc = alloc;
    agent.io = io;
    agent.config = &cfg;
    agent.history = history_mod.History.init(alloc);
    defer agent.history.deinit();
    agent.token_estimator = mini.tokens_mod.TokenEstimator.init(alloc);
    defer agent.token_estimator.deinit();
    agent.journal = null;
    agent.task_mgr = null;
    agent.micro_compact_shrunk = 0;
    agent.micro_compact_tokens_freed = 0;

    // Single user turn + 48KB file_read output (no pre-existing offload path -> exercises Writer.write)
    // followed by 12 assistant acts so act-age & 12k-token batch gate both trigger.
    try agent.history.addUser("long single-turn task");
    try appendToolPair(&agent.history, alloc, "call_mc_segfault", "file_read", 48_000);
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        try agent.history.addAssistantText("next act");
    }

    agent.runMicroCompact(13);

    try testing.expectEqual(@as(usize, 1), agent.micro_compact_shrunk);
    try testing.expect(agent.micro_compact_tokens_freed >= 12_000);
    const shrunk_text = agent.history.msgs.items[2].content[0].tool_result.content;
    try testing.expect(std.mem.indexOf(u8, shrunk_text, "mc_file_read_call_mc_segfault_") != null);
}

test {
    _ = mini.history_mod.clearing;
    _ = mini.history_mod.compaction;
    _ = mini.history_mod.microcompact;
    _ = @import("mini").policy_mod;
}
