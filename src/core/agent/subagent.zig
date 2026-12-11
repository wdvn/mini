//! subagent.zig — Subagent runner and plan dispatch orchestration for AgentLoop.
//!
//! Provides child-process subagent invocation via `invoke_subagent` and parallel
//! batch dispatch via `batch_invoke_subagents` according to

const std = @import("std");
const proto = @import("../protocol.zig");
const json_mod = @import("../json.zig");
const utils = @import("../utils.zig");
const tools_mod = @import("../../tooling/registry.zig");
const plan_mod = @import("../plan.zig");
const plan_executor = @import("../plan/executor.zig");
const plan_mw = @import("../plan/middleware.zig");
const plan_dispatch = @import("../plan/dispatch.zig");
const main = @import("../../main.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;

/// Real subagent runner — wraps the `invoke_subagent` tool so
/// plan steps can be dispatched to a child mini process. Module-level so it
/// can be passed as a `plan_dispatch.SubagentRunner`.
pub fn subagentRunner(io: std.Io, alloc: std.mem.Allocator, task: []const u8) anyerror![]u8 {
    const esc = try json_mod.escape(alloc, task);
    defer alloc.free(esc);
    const input = try std.fmt.allocPrint(alloc, "{{\"task\":\"{s}\"}}", .{esc});
    defer alloc.free(input);
    return tools_mod.executeTool(alloc, io, "invoke_subagent", input);
}

/// Batch subagent runner — wraps `batch_invoke_subagents` so
/// multiple independent plan steps are executed in one parallel dispatch.
/// Builds `{"tasks":[t1,t2,...]}` JSON, escaped.
pub fn batchSubagentRunner(
    io: std.Io,
    alloc: std.mem.Allocator,
    tasks: []const []const u8,
) anyerror![]u8 {
    // PSEUDOCODE:
    // 1. Build a JSON array of escaped task strings.
    // 2. Wrap in {"tasks":[...]} and call batch_invoke_subagents.
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    try buf.writeAll("{\"tasks\":[");
    for (tasks, 0..) |task, i| {
        if (i > 0) try buf.writeByte(',');
        const esc = try json_mod.escape(alloc, task);
        defer alloc.free(esc);
        try buf.writeAll(esc);
    }
    try buf.writeAll("]}");
    const input = try buf.toOwnedSlice();
    defer alloc.free(input);
    return tools_mod.executeTool(alloc, io, "batch_invoke_subagents", input);
}

/// Dispatch a set of independent parallel plan steps in one
/// `batch_invoke_subagents` call. On success (or unblocked review) every
/// batched step is completed via `completeStepByIndex` and `ctx` advances
/// to the next ready step; a blocked review yields a re-run advisory
/// instead. Returns the note to surface to the model.
pub fn maybeBatchPlanStep(
    self: *AgentLoop,
    act_id: usize,
    plan: *plan_mod.Plan,
    ctx: *plan_executor.ExecutionContext,
    ids: []const u64,
    mode: []const u8,
) ![]u8 {
    const out = try plan_dispatch.dispatchParallelBatch(
        self.io,
        self.alloc,
        plan,
        ids,
        &batchSubagentRunner,
        true,
    );
    defer self.alloc.free(out.subagent_output);

    // Journal the review verdict when a review ran.
    {
        if (self.journal) |*j| {
            const desc = try std.fmt.allocPrint(self.alloc,
                "batch review ({d} steps): critical={d} important={d} minor={d} blocked={}",
                .{ ids.len, out.verdict.critical, out.verdict.important, out.verdict.minor, out.blocked });
            j.recordEvent(self.io, act_id, .plan_review_outcome, desc) catch {};
            self.alloc.free(desc);
        }
    }

    if (out.blocked) {
        const adv = try std.fmt.allocPrint(self.alloc,
            \\[plan] Parallel batch ({d} steps, mode={s}) was blocked by the review gate
            \\(critical={d} important={d} minor={d}). The steps are NOT complete — fix and re-run.
        , .{ ids.len, mode, out.verdict.critical, out.verdict.important, out.verdict.minor });
        return adv;
    }

    // Unblocked steps go through the SAME Proposal -> Verification ->
    // Commit chain as the tool tracker (retry convergence): candidates
    // whose declared verification fails are rejected (422) and stay active.
    {
        var cands_buf: [64]plan_mw.StepCompletionCandidate = undefined;
        var verdicts_buf: [64]plan_mw.VerificationVerdict = undefined;
        var n: usize = 0;
        for (ids) |sid| {
            if (n >= cands_buf.len) break;
            if (plan_executor.findStepIndexById(plan, sid)) |idx| {
                cands_buf[n] = .{ .step_idx = idx, .step_id = sid, .evidence_tool = "batch_invoke_subagents" };
                verdicts_buf[n] = plan_mw.verificationCheck(self.io, self.alloc, plan, idx, &plan_executor.defaultVerificationRunner);
                n += 1;
            }
        }
        _ = plan_mw.commitCandidates(plan, ctx, cands_buf[0..n], verdicts_buf[0..n], self.plan.plan_store);
        if (self.journal) |*j| {
            const desc = std.fmt.allocPrint(self.alloc, "batch commit ({d} steps)", .{n}) catch "";
            defer if (desc.len > 0) self.alloc.free(desc);
            j.recordEvent(self.io, act_id, .plan_commit_outcome, desc) catch {};
        }
    }
    // Advance to the next dependency-ready step via Commit routing.
    // NoneReady with pending work is never inferred as complete.
    _ = plan_mw.activateReadyStep(plan, ctx);
    plan_mw.persist(plan, self.plan.plan_store);

    // Build a "3 steps [1,2,3]" descriptor for the note.
    var id_buf = utils.BufWriter.init(self.alloc);
    defer id_buf.deinit();
    try id_buf.print("{d} steps [", .{ids.len});
    for (ids, 0..) |sid, i| {
        if (i > 0) try id_buf.writeByte(',');
        try id_buf.print("{d}", .{sid});
    }
    try id_buf.writeByte(']');
    const ids_joined = try id_buf.toOwnedSlice();
    defer self.alloc.free(ids_joined);

    return try std.fmt.allocPrint(self.alloc,
        \\[plan] Parallel batch of {s} dispatched via batch_invoke_subagents
        \\(mode={s}); review verdict critical={d} important={d} minor={d}.
        \\Aggregate result:\n{s}
    , .{
        ids_joined,
        mode,
        out.verdict.critical,
        out.verdict.important,
        out.verdict.minor,
        out.subagent_output,
    });
}

/// When subagent dispatch is enabled and the current step
/// requests a `subagent` / `parallel` executor mode, dispatch the step to
/// a child process and optionally run the two-stage review gate. The step
/// is only completed on a passing verification (or unblocked review).
/// Returns an advisory string to append to tool results, or null.
pub fn maybeDispatchPlanStep(self: *AgentLoop, act_id: usize) !?[]u8 {
    if (!self.config.enable_structured_planning) return null;
    if (self.plan.current_plan == null) return null;
    const plan = &self.plan.current_plan.?;
    const ctx = &self.plan.plan_ctx;
    // PSEUDOCODE:
    // 1. Route via findReadyStepIndex() rather than raw current_step_idx so an
    //    already-completed step can never be re-dispatched (Gap 7 in LooperGaps.lean).
    // 2. Sync ctx.current_step_idx to the routed ready step.
    const ready_idx = plan.findReadyStepIndex() orelse return null;
    ctx.current_step_idx = ready_idx;
    const step = &plan.steps.items[ready_idx];
    const mode = step.executor_mode orelse return null;
    if (!std.mem.startsWith(u8, mode, "subagent") and !plan_dispatch.isParallelMode(mode)) return null;

    // auto-batching: when the current step requests a
    // parallel mode and >= 2 mutually-independent parallel steps are
    // ready, dispatch them ALL in one `batch_invoke_subagents` call
    // instead of one-per-step. A single ready step falls through to
    // the single-step dispatch below.
    if (plan_dispatch.isParallelMode(mode)) {
        if (plan_dispatch.findParallelBatch(plan, self.alloc) catch null) |ids| {
            defer self.alloc.free(ids);
            if (ids.len >= 2) {
                return try maybeBatchPlanStep(self, act_id, plan, ctx, ids, mode);
            }
        }
    }

    const out = try plan_dispatch.dispatchStep(
        self.io, self.alloc, plan, step,
        &subagentRunner,
        true,
    );
    defer self.alloc.free(out.subagent_output);

    // Journal the review verdict when a review ran.
    {
        if (self.journal) |*j| {
            const desc = try std.fmt.allocPrint(self.alloc,
                "review verdict: critical={d} important={d} minor={d} blocked={}",
                .{ out.verdict.critical, out.verdict.important, out.verdict.minor, out.blocked });
            j.recordEvent(self.io, act_id, .plan_review_outcome, desc) catch {};
            self.alloc.free(desc);
        }
    }

    if (out.blocked) {
        // Critical finding -> the step is failed, feed a replan advisory.
        const adv = try std.fmt.allocPrint(self.alloc,
            \\[plan] Subagent review for step "{s}" reported a Critical finding — the step is NOT complete.
            \\Address the issue and re-run the step.
        , .{step.description});
        return adv;
    }

    // Unblocked (or review off): SAME Proposal -> Verification -> Commit
    // chain as every other completion path. A declared verification that
    // fails rejects the candidate (422): the step stays active and an
    // advisory is returned instead of a completion note.
    {
        const idx = ctx.current_step_idx;
        const verdict = plan_mw.verificationCheck(self.io, self.alloc, plan, idx, &plan_executor.defaultVerificationRunner);
        const cand: plan_mw.StepCompletionCandidate = .{
            .step_idx = idx,
            .step_id = plan.steps.items[idx].id,
            .evidence_tool = "invoke_subagent",
        };
        const res = plan_mw.commitCandidate(plan, ctx, cand, verdict, self.plan.plan_store);
        _ = plan_mw.activateReadyStep(plan, ctx);
        plan_mw.persist(plan, self.plan.plan_store);
        if (self.journal) |*j| {
            var vbuf: [64]u8 = undefined;
            const vtext = plan_mw.verdictJournalText(verdict, &vbuf);
            const desc = std.fmt.allocPrint(self.alloc, "step {s} verification={s} commit={s}", .{ step.description, vtext, @tagName(res) }) catch "";
            defer if (desc.len > 0) self.alloc.free(desc);
            j.recordEvent(self.io, act_id, .plan_verification_result, desc) catch {};
        }
        if (res == .rejected_verification) {
            return try std.fmt.allocPrint(self.alloc,
                \\[plan] Verification for step "{s}" did not pass (422) after subagent dispatch - the step is NOT complete. Fix and re-run.
            , .{step.description});
        }
        if (res == .invariant_violation) {
            return try std.fmt.allocPrint(self.alloc,
                \\[plan] Completion of step "{s}" refused by commit invariant - the step is NOT complete.
            , .{step.description});
        }
    }
    const note = try std.fmt.allocPrint(self.alloc,
        \\[plan] Step "{s}" dispatched to subagent (mode={s}); review verdict critical={d} important={d} minor={d}.
    , .{ step.description, mode, out.verdict.critical, out.verdict.important, out.verdict.minor });
    return note;
}
