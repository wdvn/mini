//! execution.zig — Tool execution pipeline and result tracking for AgentLoop.
//!
//! Handles single and multi-tool execution, output truncation, same-response
//! deduplication, dedupe caching, and structured plan tracking integration.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;
const proto = @import("../protocol.zig");
const json_mod = @import("../json.zig");
const utils = @import("../utils.zig");
const signals = @import("../signals.zig");
const tools_mod = @import("../../tooling/registry.zig");
const image_attach_tool = @import("../../tools/image_attach.zig");
const prompts_mod = @import("../prompts.zig");
const plan_executor = @import("../plan/executor.zig");
const plan_mw = @import("../plan/middleware.zig");
const plan_monitor = @import("../plan/monitor.zig");
const main = @import("../../main.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;
const loop_monitor = @import("loop_monitor.zig");
const truncate_mod = @import("../truncate.zig");

/// Execution summary returned by executeTools for act debug logging.
pub const ToolExecSummary = struct {
    any_tool_err: bool,
    total_dur_ms: u64,
    tool_count: usize,
};

/// Synthesizes `tool_result` blocks (is_error=true) for tool_use blocks present
/// in a truncated/aborted response. Those tool calls were recorded in history
/// via addAssistantResponse but will never be executed — without a matching
/// result the model tends to replay the entire call from scratch. Marking them
/// as "interrupted" closes the protocol loop and steers the model to continue
/// from where it stopped instead.
pub fn closeOrphanedToolUses(self: *AgentLoop, response: *const proto.Response) !void {
    var results = ArrayList(proto.ToolResult).empty;
    defer results.deinit(self.alloc);
    var allocated = ArrayList([]u8).empty;
    defer {
        for (allocated.items) |s| self.alloc.free(s);
        allocated.deinit(self.alloc);
    }
    for (response.content.items) |block| {
        switch (block) {
            .tool_use => |tu| {
                const msg = try std.fmt.allocPrint(
                    self.alloc,
                    "[interrupted: this tool call was truncated before execution — do NOT re-issue it; continue from where the response stopped]",
                    .{},
                );
                try allocated.append(self.alloc, msg);
                try results.append(self.alloc, .{
                    .tool_use_id = tu.id,
                    .content = msg,
                    .is_error = true,
                });
            },
            else => {},
        }
    }
    if (results.items.len > 0) {
        try self.history.addToolResults(results.items);
    }
}

/// Renders tool execution start to interactive REPL or fallback stderr.
pub fn renderToolInvocationStart(self: *AgentLoop, act_id: usize, tu: proto.ToolUse) void {
    // PSEUDOCODE: Update coordinator status and display starting indicator
    self.coordinator.updateStatus(act_id, .executing_tool, tu.name);
    if (main.ui_repl.current_renderer) |r| {
        r.startTool(tu.name, tu.input_json);
        return;
    }
    if (std.mem.eql(u8, tu.name, "bash")) {
        if (json_mod.findString(tu.input_json, "command")) |cmd| {
            var cmd_buf: [100]u8 = undefined;
            const display_cmd = if (cmd.len > 97) std.fmt.bufPrint(&cmd_buf, "{s}...", .{cmd[0..97]}) catch cmd else cmd;
            main.stderrPrint("\x1b[90m[bash]\x1b[0m \x1b[35m{s}\x1b[0m ", .{display_cmd});
        } else {
            main.stderrPrint("\x1b[90m[tool: {s}]\x1b[0m ", .{tu.name});
        }
    } else if (std.mem.eql(u8, tu.name, "file_read") or std.mem.eql(u8, tu.name, "file_write") or std.mem.eql(u8, tu.name, "file_edit")) {
        if (json_mod.findString(tu.input_json, "path")) |path| {
            main.stderrPrint("\x1b[90m[{s}]\x1b[0m \x1b[34m{s}\x1b[0m ", .{ tu.name, path });
        } else {
            main.stderrPrint("\x1b[90m[tool: {s}]\x1b[0m ", .{tu.name});
        }
    } else if (std.mem.eql(u8, tu.name, "codeact")) {
        main.stderrPrint("\x1b[90m[codeact]\x1b[0m \x1b[35mExecuting CodeAct script...\x1b[0m ", .{});
    } else {
        main.stderrPrint("\x1b[90m[tool: {s}]\x1b[0m ", .{tu.name});
    }
}

/// Renders tool execution completion to interactive REPL or fallback stderr.
pub fn renderToolInvocationFinish(self: *AgentLoop, tu: proto.ToolUse, result: []const u8, is_err: bool, dur_ms: u64) void {
    // PSEUDOCODE: If renderer present, extract patch info and finish; else print [ok]/[error]
    _ = self;
    if (main.ui_repl.current_renderer) |r| {
        var patch_path: ?[]const u8 = null;
        var patch_diff: ?[]const u8 = null;
        if (std.mem.eql(u8, tu.name, "file_edit") or std.mem.eql(u8, tu.name, "file_write")) {
            patch_path = json_mod.findString(tu.input_json, "path");
            patch_diff = json_mod.findString(tu.input_json, "patch") orelse json_mod.findString(tu.input_json, "content");
        }
        r.finishTool(tu.name, result, is_err, dur_ms, patch_path, patch_diff);
    } else {
        if (is_err) {
            main.stderrPrint("\x1b[31m[error]\x1b[0m\n", .{});
        } else {
            main.stderrPrint("\x1b[32m[ok]\x1b[0m\n", .{});
        }
    }
}

/// Updates structured plan progress, step completion, and drift monitoring.
pub fn trackPlanToolExecution(self: *AgentLoop, act_id: usize, tu: proto.ToolUse) !?[]u8 {
    // Plan Middleware Pipeline (single-writer redesign):
    //   Snapshot (committed plan) -> Routing -> [HANDLER already ran] ->
    //   Proposal -> Verification (422 on declared failure) -> Commit
    //   (the ONLY writer of steps[].status / phase) -> Gate reads store.
    // This tracker no longer completes steps, closes the plan, or clears it
    // directly; closing clearing is owned by FinalAnswerGate/Settle.
    if (!self.plan.enable_structured_planning or self.plan.current_plan == null) return null;
    var plan = &self.plan.current_plan.?;
    var drift_advisory: ?[]u8 = null;
    const store_ptr = self.plan.plan_store;

    plan_executor.bumpActCounters(&self.plan.plan_ctx);

    if (plan.phase == .rejected) return null;

    // Adopt: proposed/approved become executing immediately (no approval gate).
    {
        const from_phase = plan.phase;
        plan_mw.adoptPlan(plan);
        if (plan.phase != from_phase) {
            if (self.journal) |*j| {
                var desc_buf: [64]u8 = undefined;
                const desc = std.fmt.bufPrint(&desc_buf, "{s} -> executing", .{@tagName(from_phase)}) catch "proposed -> executing";
                j.recordEvent(self.io, act_id, .plan_phase_changed, desc) catch {};
            }
        }
    }

    {
        // Drift is a REPEATED mismatch on the SAME step, not one exploratory
        // tool call. A single `file_read` while the step hints `file_edit` used to
        // score 0.8 and trigger a "re-plan" advisory, which high-effort thinking
        // models answered by rewriting the plan every turn (mini#108 H5).
        if (plan_monitor.checkPlanDrift(plan, &self.plan.plan_ctx, tu.name)) |d| {
            if (self.plan.drift_streak_step != d.step_id) {
                self.plan.drift_streak_step = d.step_id;
                self.plan.drift_streak = 0;
                self.plan.plan_drift_score = 0.0;
            }
            self.plan.drift_streak +|= 1;
            self.plan.plan_drift_score += d.drift_score;
            if (self.plan.drift_streak >= 2 and self.plan.plan_drift_score > 1.0) {
                const c = try plan_monitor.generateReplanSuggestion(plan, self.plan.plan_ctx.steps_completed, self.plan.plan_drift_score, self.alloc);
                defer self.alloc.free(c);
                drift_advisory = try std.fmt.allocPrint(self.alloc, prompts_mod.plan_drift_advisory_prefix, .{c});
                // One advisory per streak: a fresh streak is required for the
                // next one, so it cannot re-fire every act.
                self.plan.plan_drift_score = 0.0;
                self.plan.drift_streak = 0;
                self.plan.drift_streak_step = 0;
            }
        } else {
            // The routed tool matched the step: progress, not drift.
            if (self.plan.plan_drift_score > 0.0) self.plan.plan_drift_score *= 0.5;
            self.plan.drift_streak = 0;
            self.plan.drift_streak_step = 0;
        }
    }

    // Snapshot + Routing + Proposal (proposal writes nothing).
    const snap = plan_mw.PlanSnapshot.fromCommitted(plan);
    const route = plan_mw.routingChoose(snap.plan);
    const cand = plan_mw.proposalFromTool(plan, route, tu.name);

    if (cand) |candidate| {
        const step_ref = &plan.steps.items[candidate.step_idx];
        const step_desc = step_ref.description;
        const step_id = step_ref.id;

        // VerificationMiddleware: mandatory iff the step declares one.
        // Writes only verification_status; undeclared is journaled skipped.
        const verdict = plan_mw.verificationCheck(
            self.io, self.alloc, plan, candidate.step_idx,
            &plan_executor.defaultVerificationRunner,
        );
        var vbuf: [64]u8 = undefined;
        const vtext = plan_mw.verdictJournalText(verdict, &vbuf);
        {
            const desc = std.fmt.allocPrint(self.alloc, "step #{d} -> {s}", .{ step_id, vtext }) catch "";
            defer if (desc.len > 0) self.alloc.free(desc);
            if (self.journal) |*j| j.recordEvent(self.io, act_id, .plan_verification_result, desc) catch {};
        }
        // Make verification_status durable even when rejected (422 path).
        plan_mw.persist(plan, store_ptr);

        // CommitMiddleware: the single writer. A declared verification that
        // did not pass is refused here even if every upstream layer misbehaved.
        const res = plan_mw.commitCandidate(plan, &self.plan.plan_ctx, candidate, verdict, store_ptr);
        {
            const desc = std.fmt.allocPrint(self.alloc, "step #{d} -> {s}", .{ step_id, @tagName(res) }) catch "";
            defer if (desc.len > 0) self.alloc.free(desc);
            if (self.journal) |*j| j.recordEvent(self.io, act_id, .plan_commit_outcome, desc) catch {};
        }
        switch (res) {
            .committed => {
                self.plan.plan_drift_score = 0.0;
                self.plan.drift_streak = 0;
                self.plan.drift_streak_step = 0;
                self.plan.noteVerificationPassed();
                self.plan.clearVerificationError();
                if (!utils.isSubagent()) main.stderrPrint("[agent] Plan step completed: {s}\n", .{step_desc});
            },
            .rejected_verification => {
                self.plan.noteVerificationFailure(step_id);
                if (drift_advisory) |old| self.alloc.free(old);
                const verif_cmd = if (plan.steps.items[candidate.step_idx].verification) |v| v.value else "";
                // A single failed check means "not done yet". Only a repeated
                // failure on the same step hints that the check itself is wrong
                // (mini#108 H5).
                const msg = if (self.plan.verification_fail_count >= 2)
                    if (verif_cmd.len > 0)
                        try std.fmt.allocPrint(
                            self.alloc,
                            "[plan] Verification for step #{d} (check: `{s}`) did not pass (422: {s}) — the step is NOT complete. This check failed {d} times on this step: fix the work and re-run it, and only if the check itself is broken emit a corrected plan that keeps every finished step.",
                            .{ step_id, verif_cmd, vtext, self.plan.verification_fail_count },
                        )
                    else
                        try std.fmt.allocPrint(
                            self.alloc,
                            "[plan] Verification for step #{d} did not pass (422: {s}) — the step is NOT complete. Fix and re-run verification.",
                            .{ step_id, vtext },
                        )
                else if (verif_cmd.len > 0)
                    try std.fmt.allocPrint(
                        self.alloc,
                        "[plan] Verification for step #{d} (check: `{s}`) did not pass (422: {s}) — the step is NOT complete. Fix the work and re-run this same check; a single failure is not a reason to replan.",
                        .{ step_id, verif_cmd, vtext },
                    )
                else
                    try std.fmt.allocPrint(
                        self.alloc,
                        "[plan] Verification for step #{d} did not pass (422: {s}) — the step is NOT complete. Fix and re-run verification.",
                        .{ step_id, vtext },
                    );
                self.plan.setVerificationError(msg);
                drift_advisory = msg;
            },
            .invariant_violation => {
                if (drift_advisory) |old| self.alloc.free(old);
                drift_advisory = try std.fmt.allocPrint(self.alloc,
                    "[plan] Completion of step #{d} refused by commit invariant (complete requires all steps done and required verifications passed).",
                    .{step_id});
            },
            else => {},
        }
    }

    if (plan.isFullyDone()) {
        // The ONLY path to phase=.complete, via Commit's invariant check.
        // Deliberately no clearPlan() here: Settle (after Gate allows the
        // final answer) owns closing/clearing the in-memory plan.
        _ = plan_mw.commitPhase(plan, &self.plan.plan_ctx, .complete, store_ptr);
        if (self.journal) |*j| {
            j.recordEvent(self.io, act_id, .plan_phase_changed, "executing -> complete") catch {};
        }
        if (!utils.isSubagent()) main.stderrPrint("[agent] Plan completed! Saving to store...\n", .{});
    } else {
        // Routing advance only. NoneReady (pending > 0, no ready step) is
        // explicit in routingChoose and is NEVER inferred as complete.
        _ = plan_mw.activateReadyStep(plan, &self.plan.plan_ctx);
        plan_mw.persist(plan, store_ptr);
    }
    return drift_advisory;
}


pub fn checkToolDedupeCache(
    self: *AgentLoop,
    tu: proto.ToolUse,
    results: *ArrayList(proto.ToolResult),
    allocated_strings: *ArrayList([]u8),
) !bool {
    if (!loop_monitor.isReadOnlyTool(tu.name)) return false;
    const cache_hash = loop_monitor.fuzzyArgsHash(tu.input_json);
    const cached = self.lookupToolCache(tu.name, cache_hash) orelse return false;

    main.stderrPrint("\x1b[33m[duplicate: serving cached result]\x1b[0m\n", .{});
    const note = try std.fmt.allocPrint(self.alloc, "[duplicate: identical call already executed this turn — cached result below]\n{s}", .{cached});
    try allocated_strings.append(self.alloc, note);
    try results.append(self.alloc, .{ .tool_use_id = tu.id, .content = note, .is_error = false });
    return true;
}

/// Issue #96: a single `tool_use_id` must yield exactly ONE `tool_result`.
/// The plan advisory used to be pushed as a *second* result for the same id,
/// which buried the real tool output (781/1375 ids had >1 result in a 24h
/// window) and broke consumers that pair results to calls by id.
///
/// Fold the advisory into the result that was just pushed; never append a new
/// element. Returns true when the merge was applied.
fn mergeAdvisoryIntoLastResult(
    results: *std.ArrayList(proto.ToolResult),
    tool_use_id: []const u8,
    merged: []const u8,
) bool {
    if (results.items.len == 0) return false;
    const last = &results.items[results.items.len - 1];
    if (!std.mem.eql(u8, last.tool_use_id, tool_use_id)) return false;
    last.content = merged;
    return true;
}

fn postProcessToolResult(
    self: *AgentLoop,
    act_id: usize,
    tu: proto.ToolUse,
    result: []const u8,
    is_err: bool,
    results: *ArrayList(proto.ToolResult),
    allocated_strings: *ArrayList([]u8),
) !void {
    const cap = truncate_mod.getCap();
    // Smart head+tail truncation with offload recovery hint (issue #11):
    // O(cap) context cost + O(1) recovery instead of a blind 64 KB head-cut.
    const truncated_owned: ?[]u8 = if (result.len > cap) blk: {
        const t = try truncate_mod.smartTruncate(self.alloc, self.io, result, tu.name, act_id);
        try allocated_strings.append(self.alloc, t);
        break :blk t;
    } else null;
    const truncated: []const u8 = truncated_owned orelse result;

    try results.append(self.alloc, .{ .tool_use_id = tu.id, .content = truncated, .is_error = is_err });
    if (!is_err and loop_monitor.isReadOnlyTool(tu.name)) {
        self.storeToolCache(tu.name, loop_monitor.fuzzyArgsHash(tu.input_json), truncated) catch {};
    }

    if (!is_err) {
        self.plan.loop_plan_retries = 0;
        self.plan.plan_execution_pending = false;
        if (!loop_monitor.isExploratoryToolCall(tu.name, tu.input_json)) {
            if (try trackPlanToolExecution(self, act_id, tu)) |adv| {
                try allocated_strings.append(self.alloc, adv);
                // Issue #96: one tool_use_id must produce exactly ONE tool_result.
                // Appending a second result for the same id buries the real tool
                // output (781/1375 ids got >1 result in a 24h window) and breaks
                // consumers that pair results to calls by id. Fold the advisory
                // into the result pushed above instead of emitting a new one.
                const merged = try std.fmt.allocPrint(self.alloc, "{s}\n\n{s}", .{ truncated, adv });
                try allocated_strings.append(self.alloc, merged);
                _ = mergeAdvisoryIntoLastResult(results, tu.id, merged);
            }
        }
    }
}

/// Executes a single tool call, handles caching, snapshot tracking, output truncation, and returns duration.
pub fn executeSingleTool(
    self: *AgentLoop,
    act_id: usize,
    tu: proto.ToolUse,
    results: *ArrayList(proto.ToolResult),
    allocated_strings: *ArrayList([]u8),
    any_tool_err: *bool,
) !u64 {
    // PSEUDOCODE:
    // 1. Check dedupe cache for read-only tools
    // 2. Snapshot file if mutating, execute tool
    // 3. Post-process result, plan tracking, render finish, return duration
    if (try checkToolDedupeCache(self, tu, results, allocated_strings)) return 0;

    const start_tool_ms = utils.milliTimestamp();
    renderToolInvocationStart(self, act_id, tu);

    if (std.mem.eql(u8, tu.name, "file_edit") or std.mem.eql(u8, tu.name, "file_write")) {
        if (json_mod.findString(tu.input_json, "path")) |path| {
            if (self.snapshot_tracker) |*t| t.beforeFileWrite(path);
        }
    }

    var is_err = false;
    var budget_ms: u64 = 0;
    // Promoting the invoked tool keeps its schema visible for the
    // following acts even when the model calls a deferred tool directly
    // (no tool_search round-trip). Grow-only, so the cache prefix is safe.
    if (tools_mod.isDeferredToolsEnabled()) tools_mod.promoteTool(tu.name);
    const result = blk: {
        const exec_out = tools_mod.executeToolDetailed(self.alloc, self.io, tu.name, tu.input_json) catch |e| {
            if (e == error.Interrupted or signals.isInterrupted()) return error.Interrupted;
            is_err = true;
            any_tool_err.* = true;
            break :blk try std.fmt.allocPrint(self.alloc, "Tool error: {s}", .{@errorName(e)});
        };
        budget_ms = exec_out.budget_ms;
        is_err = exec_out.is_error;
        if (is_err) any_tool_err.* = true;
        break :blk exec_out.output;
    };
    if (signals.isInterrupted()) {
        self.alloc.free(result);
        return error.Interrupted;
    }
    try allocated_strings.append(self.alloc, result);

    try postProcessToolResult(self, act_id, tu, result, is_err, results, allocated_strings);

    const end_tool_ms = utils.milliTimestamp();
    const dur_ms = if (end_tool_ms >= start_tool_ms) @as(u64, @intCast(end_tool_ms - start_tool_ms)) else 0;
    renderToolInvocationFinish(self, tu, result, is_err, dur_ms);

    // Single funnel for per-tool telemetry: both the native path and the
    // CodeAct path reach here (a codeact act surfaces as one tool_use named
    // "codeact", its inner mini.* calls are not individually visible).
    self.tool_seq_this_act += 1;
    if (self.journal) |*j| {
        j.recordToolCompleted(self.io, act_id, .{
            .seq = self.tool_seq_this_act - 1,
            .name = tu.name,
            .ok = !is_err,
            .dur_ms = dur_ms,
            .budget_ms = budget_ms,
        });
    }
    return dur_ms;
}

/// Flushes tool execution results and any generated media attachments to history.
pub fn recordToolResultsToHistory(self: *AgentLoop, results: []const proto.ToolResult) !void {
    // PSEUDOCODE: If results non-empty, attach media if available and record in history
    if (results.len == 0) return;
    const turn_attached = image_attach_tool.getTurnAttachments();
    if (turn_attached.len > 0) {
        try self.history.addToolResultsWithImages(results, turn_attached);
        image_attach_tool.clearTurnAttachments(self.alloc);
    } else {
        try self.history.addToolResults(results);
    }
}

/// Dispatches single tool execution, returning duration and whether the loop should break.
pub fn dispatchSingleToolUse(
    self: *AgentLoop,
    act_id: usize,
    tu: proto.ToolUse,
    results: *ArrayList(proto.ToolResult),
    allocated_strings: *ArrayList([]u8),
    any_tool_err: *bool,
) !struct { dur_ms: u64, should_break: bool } {
    // PSEUDOCODE: dispatch a single tool execution and report duration.
    // Legacy-plan cleanup: a plain detected plan commitment is dropped as soon
    // as a non-exploratory tool runs (the commitment is honoured by acting).
    // A *structured* plan must survive this — its lifecycle is owned by
    // `trackPlanToolExecution`, which advances steps and persists at
    // transitions. Clearing it here made `PlanStore.save()` unreachable (D4).
    if (self.plan.plan_active and self.plan.current_plan == null and
        !AgentLoop.isPlanOnlyRequest(self.current_user_request) and
        !loop_monitor.isExploratoryToolCall(tu.name, tu.input_json))
    {
        self.plan.clearPlan();
    }

    const dur = try executeSingleTool(self, act_id, tu, results, allocated_strings, any_tool_err);
    return .{ .dur_ms = dur, .should_break = false };
}

/// Same-response dedupe entry: tool name + whitespace-insensitive args hash.
const SeenToolCall = struct {
    name: []u8,
    args_hash: u64,
};

/// Detects whether a bash tool invocation runs a build/test/verification command.
/// PSEUDOCODE:
/// 1. Only inspect bash/sh/shell/terminal tool calls with a command string.
/// 2. Match common build/test runner invocations so passing verification downshifts reasoning.
pub fn isVerificationBashCall(tool_name: []const u8, input_json: []const u8) bool {
    const is_shell = std.mem.eql(u8, tool_name, "bash") or
        std.mem.eql(u8, tool_name, "sh") or
        std.mem.eql(u8, tool_name, "shell") or
        std.mem.eql(u8, tool_name, "terminal");
    if (!is_shell) return false;
    const cmd = json_mod.findString(input_json, "command") orelse
        json_mod.findString(input_json, "cmd") orelse
        json_mod.findString(input_json, "script") orelse return false;
    const patterns = [_][]const u8{
        "zig build",
        "zig test",
        "pytest",
        "cargo test",
        "cargo check",
        "go test",
        "npm test",
        "make test",
        "ctest",
        "godot",
        "jest",
        "vitest",
        "mvn test",
        "gradle test",
        "./gradlew test",
    };
    for (patterns) |pat| {
        if (std.mem.indexOf(u8, cmd, pat) != null) return true;
    }
    return false;
}

/// Synthesizes interrupted `tool_result` blocks (is_error=true) for any
/// `tool_use` blocks in `remaining_blocks` that were aborted or never started,
/// preventing orphan `tool_use` entries in history.
fn appendInterruptedToolResults(
    alloc: Allocator,
    remaining_blocks: []const proto.ContentBlock,
    results: *ArrayList(proto.ToolResult),
    allocated_strings: *ArrayList([]u8),
) !void {
    // PSEUDOCODE:
    // 1. Scan remaining_blocks for .tool_use entries
    // 2. Append an error ToolResult for each so every tool_use has a matching result
    for (remaining_blocks) |block| {
        if (block == .tool_use) {
            const msg = try alloc.dupe(u8, "[interrupted: tool execution was aborted before completion]");
            try allocated_strings.append(alloc, msg);
            try results.append(alloc, .{
                .tool_use_id = block.tool_use.id,
                .content = msg,
                .is_error = true,
            });
        }
    }
}

/// Executes all tool_use blocks in response.
/// Returns execution summary for act debug logging.
pub fn executeTools(self: *AgentLoop, act_id: usize, response: *const proto.Response) !ToolExecSummary {
    // PSEUDOCODE:
    // 1. Iterate blocks and dispatch each tool_use
    // 2. If interrupted before or during a tool, flush completed results plus
    //    synthesized interrupted results for remaining tool_use blocks, then return error.Interrupted
    // 3. Otherwise record results to history and update act phase kind
    var any_tool_err = false;
    var results = ArrayList(proto.ToolResult).empty;
    defer results.deinit(self.alloc);

    var allocated_strings = ArrayList([]u8).empty;
    defer {
        for (allocated_strings.items) |s| self.alloc.free(s);
        allocated_strings.deinit(self.alloc);
    }
    var total_dur_ms: u64 = 0;
    var tool_count: usize = 0;
    var had_verification = false;
    var had_mutation = false;
    var had_non_exploratory = false;
    var last_was_mutation = false;
    var interrupted_from_idx: ?usize = null;

    // Same-response duplicate guard: identical tool name + args appearing
    // multiple times in ONE assistant response is almost always a model
    // emission glitch; execute the first occurrence and serve a duplicate
    // note for the rest instead of re-running the tool.
    var seen_calls = ArrayList(SeenToolCall).empty;
    defer {
        for (seen_calls.items) |sc| self.alloc.free(sc.name);
        seen_calls.deinit(self.alloc);
    }

    for (response.content.items, 0..) |block, idx| {
        if (signals.isInterrupted()) {
            interrupted_from_idx = idx;
            break;
        }
        switch (block) {
            .tool_use => |tu| {
                // PSEUDOCODE: 1. Hash name+args 2. If seen in this response, serve dup note 3. Else record and execute
                const args_hash = loop_monitor.fuzzyArgsHash(tu.input_json);
                var is_dup = false;
                for (seen_calls.items) |sc| {
                    if (sc.args_hash == args_hash and std.mem.eql(u8, sc.name, tu.name)) {
                        is_dup = true;
                        break;
                    }
                }
                if (is_dup) {
                    const note = try std.fmt.allocPrint(
                        self.alloc,
                        "[duplicate: identical call already executed in this response — result above]",
                        .{},
                    );
                    try allocated_strings.append(self.alloc, note);
                    try results.append(self.alloc, .{ .tool_use_id = tu.id, .content = note, .is_error = false });
                    tool_count += 1;
                    continue;
                }
                try seen_calls.append(self.alloc, .{
                    .name = try self.alloc.dupe(u8, tu.name),
                    .args_hash = args_hash,
                });
                const outcome = dispatchSingleToolUse(self, act_id, tu, &results, &allocated_strings, &any_tool_err) catch |e| {
                    if (e == error.Interrupted) {
                        interrupted_from_idx = idx;
                        break;
                    }
                    return e;
                };
                total_dur_ms += outcome.dur_ms;
                if (outcome.should_break) break;
                const is_exp = loop_monitor.isExploratoryToolCall(tu.name, tu.input_json);
                const is_mut = loop_monitor.isMutatingTool(tu.name);
                const is_verif = isVerificationBashCall(tu.name, tu.input_json);
                if (!is_exp) had_non_exploratory = true;
                if (is_mut) {
                    had_mutation = true;
                    last_was_mutation = true;
                } else if (is_verif) {
                    had_verification = true;
                    last_was_mutation = false;
                } else {
                    last_was_mutation = false;
                }
                tool_count += 1;
            },
            else => {},
        }
    }

    if (interrupted_from_idx) |start_idx| {
        try appendInterruptedToolResults(self.alloc, response.content.items[start_idx..], &results, &allocated_strings);
        try recordToolResultsToHistory(self, results.items);
        return error.Interrupted;
    }

    try recordToolResultsToHistory(self, results.items);
    self.last_act_failed = any_tool_err;
    if (any_tool_err) {
        self.last_act_kind = .failed;
        self.consecutive_mutations = 0;
    } else if (had_verification and !last_was_mutation) {
        self.last_act_kind = .verification_passed;
        self.consecutive_mutations = 0;
    } else if (had_mutation) {
        self.last_act_kind = .mutation;
        self.consecutive_mutations += 1;
    } else if (tool_count > 0 and !had_non_exploratory) {
        self.last_act_kind = .exploratory;
        self.consecutive_mutations = 0;
    } else {
        self.last_act_kind = .none;
        self.consecutive_mutations = 0;
    }
    return .{
        .any_tool_err = any_tool_err,
        .total_dur_ms = total_dur_ms,
        .tool_count = tool_count,
    };
}

test "execution: issue #96 - advisory folds into existing result instead of adding a second one" {
    const alloc = std.testing.allocator;

    var results = std.ArrayList(proto.ToolResult).empty;
    defer results.deinit(alloc);

    // Real tool output for one tool_use_id.
    try results.append(alloc, .{
        .tool_use_id = "call_1",
        .content = "real tool output",
        .is_error = false,
    });

    // The plan advisory must be folded into THAT result, never appended.
    const applied = mergeAdvisoryIntoLastResult(&results, "call_1", "real tool output\n\n[plan] proposed");

    try std.testing.expect(applied);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("real tool output\n\n[plan] proposed", results.items[0].content);
    try std.testing.expectEqualStrings("call_1", results.items[0].tool_use_id);
}

test "execution: issue #96 - merge is refused when the last result belongs to another call" {
    const alloc = std.testing.allocator;

    var results = std.ArrayList(proto.ToolResult).empty;
    defer results.deinit(alloc);

    try results.append(alloc, .{
        .tool_use_id = "call_A",
        .content = "output A",
        .is_error = false,
    });

    // Wrong id: must not touch unrelated results and must not append.
    const applied = mergeAdvisoryIntoLastResult(&results, "call_B", "should not appear");
    try std.testing.expect(!applied);
    try std.testing.expectEqual(@as(usize, 1), results.items.len);
    try std.testing.expectEqualStrings("output A", results.items[0].content);

    // Empty list: must be a no-op, not a panic.
    var empty = std.ArrayList(proto.ToolResult).empty;
    defer empty.deinit(alloc);
    try std.testing.expect(!mergeAdvisoryIntoLastResult(&empty, "call_B", "x"));
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
}

test "execution: isVerificationBashCall detects build and test commands" {
    try std.testing.expect(isVerificationBashCall("bash", "{\"command\":\"cd /repo && zig build test-unit\"}"));
    try std.testing.expect(isVerificationBashCall("bash", "{\"command\":\"pytest tests/\"}"));
    try std.testing.expect(!isVerificationBashCall("bash", "{\"command\":\"sed -n '1,20p' src/main.zig\"}"));
    try std.testing.expect(!isVerificationBashCall("file_edit", "{\"path\":\"a.zig\"}"));
}

test "execution: executeTools flushes synthesized interrupted tool_results when interrupted" {
    const alloc = std.testing.allocator;
    const history_mod = @import("../history.zig");

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.history = history_mod.History.init(alloc);
    defer agent.history.deinit();

    var resp = proto.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_int_1"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"echo 1\"}"),
    } });
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_int_2"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"echo 2\"}"),
    } });

    _ = try agent.history.addAssistantResponse(&resp);

    signals.setInterrupted(true);
    defer signals.setInterrupted(false);

    try std.testing.expectError(error.Interrupted, executeTools(&agent, 1, &resp));

    // Both tool_uses must now have matching error tool_results in history.
    try std.testing.expectEqual(@as(usize, 2), agent.history.msgs.items.len);
    const user_msg = agent.history.msgs.items[1];
    try std.testing.expectEqual(proto.Role.user, user_msg.role);
    try std.testing.expectEqual(@as(usize, 2), user_msg.content.len);
    try std.testing.expectEqualStrings("call_int_1", user_msg.content[0].tool_result.tool_use_id);
    try std.testing.expect(user_msg.content[0].tool_result.is_error);
    try std.testing.expectEqualStrings("call_int_2", user_msg.content[1].tool_result.tool_use_id);
    try std.testing.expect(user_msg.content[1].tool_result.is_error);
    try std.testing.expect(!agent.history.ensureOpenAICompatible());
}

test "execution: appendInterruptedToolResults preserves prior results and closes remaining tool_uses" {
    const alloc = std.testing.allocator;
    const history_mod = @import("../history.zig");

    var agent: AgentLoop = undefined;
    agent.alloc = alloc;
    agent.history = history_mod.History.init(alloc);
    defer agent.history.deinit();

    var resp = proto.Response.init(alloc);
    defer resp.deinit();
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_done_0"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"git status\"}"),
    } });
    try resp.content.append(alloc, .{ .tool_use = .{
        .id = try alloc.dupe(u8, "call_killed_1"),
        .name = try alloc.dupe(u8, "bash"),
        .input_json = try alloc.dupe(u8, "{\"command\":\"./scripts/build_mini.sh\"}"),
    } });
    _ = try agent.history.addAssistantResponse(&resp);

    var results = ArrayList(proto.ToolResult).empty;
    defer results.deinit(alloc);
    var allocated_strings = ArrayList([]u8).empty;
    defer {
        for (allocated_strings.items) |s| alloc.free(s);
        allocated_strings.deinit(alloc);
    }

    const done_out = try alloc.dupe(u8, "clean");
    try allocated_strings.append(alloc, done_out);
    try results.append(alloc, .{ .tool_use_id = "call_done_0", .content = done_out, .is_error = false });

    try appendInterruptedToolResults(alloc, resp.content.items[1..], &results, &allocated_strings);
    try recordToolResultsToHistory(&agent, results.items);

    try std.testing.expectEqual(@as(usize, 2), agent.history.msgs.items.len);
    const user_msg = agent.history.msgs.items[1];
    try std.testing.expectEqual(@as(usize, 2), user_msg.content.len);
    try std.testing.expectEqualStrings("clean", user_msg.content[0].tool_result.content);
    try std.testing.expect(!user_msg.content[0].tool_result.is_error);
    try std.testing.expectEqualStrings("call_killed_1", user_msg.content[1].tool_result.tool_use_id);
    try std.testing.expect(user_msg.content[1].tool_result.is_error);
    try std.testing.expect(!agent.history.ensureOpenAICompatible());
}
