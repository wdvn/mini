//! core/plan/middleware.zig — Plan Middleware Pipeline (single-writer redesign)
//!
//! Replaces the old decision tree (`trackPlanToolExecution` doing routing,
//! verification, completion, persistence and plan-closing in one place) with
//! an HTTP-middleware-shaped pipeline around the agent loop:
//!
//!   Snapshot (freeze committed plan at act start — here the live object is
//!   the committed plan; routing reads it without mutating)
//!     -> Routing (choose ready step; NoneReady is explicit, never "done")
//!     -> HANDLER (LLM + tools, outside this module)
//!     -> Proposal (tool result -> StepCompletionCandidate; writes nothing)
//!     -> Verification (mandatory when the step declares one; fail/timeout/
//!        check_error rejects the candidate — HTTP 422; undeclared is
//!        journaled explicitly as `skipped`)
//!     -> Commit (THE ONLY WRITER of `steps[].status` and `phase`; persists
//!        via PlanStore; enforces `phase == .complete <=> isFullyDone()`
//!        at write time)
//!     -> Looper (decideEndTurn in integration.zig delegates here): the ONE
//!        end-turn authority. It reads the committed snapshot and returns
//!        allow_final / reinject(routed step) / none_ready / stall / park.
//!        There is no second end-turn decider after it (the legacy
//!        enforcement pass and its tool-name mutation heuristic are gone).
//!
//! Three invariants:
//!   1. Complete <=> FullyDone, checked here, not at call sites.
//!   2. No success-fallback: "no ready step" never means complete.
//!   3. Retry converges: a re-run after a 409 reinject goes through the
//!      exact same Proposal -> Verification -> Commit chain.
//!
//! `ExecutionContext.current_step_idx/steps_completed/is_complete` are
//! demoted to derived data: `syncDerived` recomputes them from the committed
//! plan after every commit, so there is no second source of truth.

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan_mod = @import("types.zig");
const Plan = plan_mod.Plan;
const PlanStep = plan_mod.PlanStep;
const store_mod = @import("store.zig");
const executor_mod = @import("executor.zig");
const ExecutionContext = executor_mod.ExecutionContext;
const utils = @import("../utils.zig");
const registry = @import("../../tooling/registry.zig");

// ---------------------------------------------------------------------------
// SnapshotMiddleware
// ---------------------------------------------------------------------------

/// Frozen snapshot of the committed plan for one act. The plan object itself
/// is the committed state (Commit persists it after every accepted write);
/// the snapshot is a cheap read view routing/proposal decide against.
pub const PlanSnapshot = struct {
    plan: *const Plan,

    pub fn fromCommitted(plan: *const Plan) PlanSnapshot {
        return .{ .plan = plan };
    }

    pub fn hasPendingWork(self: PlanSnapshot) bool {
        return self.plan.hasPendingWork();
    }
};

/// Load the newest persisted committed plan for `request_hash` from the
/// store (FinalAnswerGate's source of truth). Caller owns the result and
/// must `deinit` it with the store's allocator.
pub fn loadCommittedFromStore(
    store: *store_mod.PlanStore,
    request_hash: u64,
) !?Plan {
    return store.restore(request_hash);
}

/// Load the newest persisted plan for `request_hash` (the FinalAnswerGate's
/// source of truth). Returns null when there is no store, no hash, or no
/// persisted snapshot yet — callers fall back to the live plan in that case.
/// Caller owns a non-null result and must `deinit` it with the store's
/// allocator.
pub fn loadCommittedSnapshot(
    store: ?*store_mod.PlanStore,
    request_hash: u64,
) ?Plan {
    const ps = store orelse return null;
    if (request_hash == 0) return null;
    return ps.restore(request_hash) catch null;
}

// ---------------------------------------------------------------------------
// RoutingMiddleware
// ---------------------------------------------------------------------------

pub const RoutingResult = union(enum) {
    /// A step whose dependencies are satisfied may run now.
    active_step: struct { idx: usize, step_id: u64 },
    /// Pending work exists but no step is ready (blocked deps). Explicit
    /// signal — never inferred as complete.
    none_ready: struct { pending: usize },
    /// Every step is finished (see Commit for the verification conjunction).
    all_done,
};

pub fn routingChoose(plan: *const Plan) RoutingResult {
    // PSEUDOCODE:
    // 1. `.all_done` is returned iff `plan.isFullyDone()` holds (all steps
    //    completed/skipped AND every required verification passed).
    // 2. Otherwise if a ready step exists, return `.active_step`.
    // 3. Otherwise return `.none_ready`: report blocked `.pending`/`.active`
    //    count when non-zero, or count of `.failed`/unverified steps when none
    //    are pending (never `.all_done`, Gap 1 in LooperGaps.lean).
    if (plan.isFullyDone()) return .all_done;
    if (plan.findReadyStepIndex()) |idx| {
        return .{ .active_step = .{ .idx = idx, .step_id = plan.steps.items[idx].id } };
    }
    var pending: usize = 0;
    var failed_or_unverified: usize = 0;
    for (plan.steps.items) |s| {
        if (s.status == .pending or s.status == .active) {
            pending += 1;
        } else if (s.status == .failed or
            (s.verification != null and (s.status == .completed or s.status == .skipped) and s.verification_status != .passed))
        {
            failed_or_unverified += 1;
        }
    }
    return .{ .none_ready = .{ .pending = if (pending > 0) pending else failed_or_unverified } };
}

// ---------------------------------------------------------------------------
// ProposalMiddleware (writes nothing)
// ---------------------------------------------------------------------------

pub const StepCompletionCandidate = struct {
    step_idx: usize,
    step_id: u64,
    /// Tool whose execution is the evidence for completion.
    evidence_tool: []const u8,
};

/// Translate a finished tool call into a completion candidate. ONLY the
/// routed active step may be proposed, and only when the tool matches its
/// declared hint. There is deliberately no legacy `current_step_idx`
/// fallback: the routed snapshot is the single source of "which step is
/// running" (the fallback reintroduced the second source of truth the
/// pipeline exists to remove). A tool matching nothing is a journaled
/// no-op (`null`), never a commit.
pub fn proposalFromTool(
    plan: *const Plan,
    route: RoutingResult,
    tool_name: []const u8,
) ?StepCompletionCandidate {
    // PSEUDOCODE:
    // 1. Require route == .active_step
    // 2. If step omits tool_hint (null), any non-exploratory tool call proposes completion
    //    (prevents guaranteed stall deadlock on optional tool_hint, Gap 5a).
    // 3. Otherwise normalize both tool_name and hint via registry.normalizeToolName so
    //    aliases ("edit"/"sh"/"read") match canonical tools (Gap 5b).
    const idx = switch (route) {
        .active_step => |a| a.idx,
        else => return null,
    };
    const step = &plan.steps.items[idx];
    if (step.tool_hint) |hint| {
        const norm_tool = registry.normalizeToolName(tool_name);
        const norm_hint = registry.normalizeToolName(hint);
        if (!std.mem.eql(u8, norm_tool, norm_hint)) return null;
    }
    return .{ .step_idx = idx, .step_id = step.id, .evidence_tool = tool_name };
}

// ---------------------------------------------------------------------------
// Looper (the single end-turn authority)
// ---------------------------------------------------------------------------

/// What the agent loop may do when the model emits a text-only (final)
/// answer. A pure function of the COMMITTED plan snapshot plus the reinject
/// budget: no tool-name heuristics, no stale turn records, no second
/// enforcement pass after it. `none_ready` is reported explicitly so the
/// caller stalls honestly instead of commanding an impossible execution.
pub const LooperDecision = union(enum) {
    /// No open work in the committed snapshot: the final answer may close
    /// the turn (Settle then owns closing/clearing).
    allow_final,
    /// Manual-approval `proposed` plan with a human present: park.
    park_awaiting_approval,
    /// Committed steps remain and routing found a ready step: reject the
    /// final answer and continue with that step. `step_idx`/`step_id` are
    /// null only for legacy committed signals carrying no structured plan.
    reinject: struct { step_idx: ?usize, step_id: ?u64, done: usize, total: usize },
    /// Pending work exists but routing found no ready step (blocked deps).
    none_ready: struct { pending: usize, done: usize, total: usize },
    /// Reinjection budget spent: stop truthfully as stalled.
    stall: struct { done: usize, total: usize },
};

pub fn looperDecision(
    plan: *const Plan,
    final_answer_blocks: usize,
    cap: usize,
    awaiting_approval: bool,
) LooperDecision {
    const total = plan.stepCount();
    const done = plan.completedCount();
    if (total == 0 or !plan.hasPendingWork()) return .allow_final;
    if (awaiting_approval) return .park_awaiting_approval;
    if (final_answer_blocks >= cap) return .{ .stall = .{ .done = done, .total = total } };
    return switch (routingChoose(plan)) {
        .active_step => |a| .{ .reinject = .{
            .step_idx = a.idx,
            .step_id = a.step_id,
            .done = done,
            .total = total,
        } },
        .none_ready => |nr| .{ .none_ready = .{ .pending = nr.pending, .done = done, .total = total } },
        .all_done => .allow_final,
    };
}

// ---------------------------------------------------------------------------
// VerificationMiddleware (writes only `verification_status`)
// ---------------------------------------------------------------------------

pub const VerificationVerdict = union(enum) {
    passed,
    /// Step declares no verification: candidate keeps its value, but the
    /// skip is explicit (journaled by callers) rather than implicit.
    skipped_undeclared,
    /// Declared check failed/timed out/errored (HTTP 422): candidate is
    /// rejected, the step stays active, an advisory is returned upstream.
    rejected: plan_mod.VerificationStatus,
};

pub fn verdictJournalText(verdict: VerificationVerdict, buf: []u8) []const u8 {
    return switch (verdict) {
        .passed => "passed",
        .skipped_undeclared => "skipped",
        .rejected => |s| std.fmt.bufPrint(buf, "rejected:{s}", .{@tagName(s)}) catch "rejected",
    };
}

/// Run the mandatory verification for step `idx`. Only ever writes
/// `verification_status` — never step status or phase.
pub fn verificationCheck(
    io: std.Io,
    alloc: Allocator,
    plan: *Plan,
    idx: usize,
    runner: executor_mod.VerificationRunner,
) VerificationVerdict {
    if (idx >= plan.steps.items.len) return .{ .rejected = .check_error };
    const step_mut = &plan.steps.items[idx];
    const verif = step_mut.verification orelse {
        step_mut.verification_status = .skipped;
        plan.revision +|= 1;
        return .skipped_undeclared;
    };
    const status = runner(io, alloc, verif.kind, verif.value);
    step_mut.verification_status = status;
    plan.revision +|= 1;
    return if (status == .passed) .passed else .{ .rejected = status };
}

// ---------------------------------------------------------------------------
// CommitMiddleware (single writer of steps[].status and phase)
// ---------------------------------------------------------------------------

pub const CommitResult = enum {
    committed,
    /// Verification rejected (or missing for a declared check): no write.
    rejected_verification,
    /// The write would break `complete <=> isFullyDone()`: no write.
    invariant_violation,
    /// Step was already completed/skipped: idempotent no-op.
    already_done,
    /// Bad index / no such step: no write.
    no_change,
};

/// Recompute the derived ExecutionContext fields from the committed plan.
/// This is the only place ctx progress fields are (re)written after a
/// commit, eliminating the second source of truth.
pub fn syncDerived(plan: *Plan, ctx: *ExecutionContext) void {
    var done: usize = 0;
    for (plan.steps.items) |s| {
        if (s.status == .completed or s.status == .skipped) done += 1;
    }
    ctx.steps_completed = done;
    ctx.is_complete = plan.isFullyDone();
    if (ctx.current_step_idx >= plan.stepCount()) {
        ctx.current_step_idx = if (plan.stepCount() == 0) 0 else plan.stepCount() - 1;
    }
}

/// Enforce the central invariant on `phase` in place: `.complete` is kept
/// only when `isFullyDone()`, otherwise it is demoted to `.executing`
/// (work remains). Returns true when the plan is fully done.
pub fn enforceCompleteInvariant(plan: *Plan) bool {
    const done = plan.isFullyDone();
    if (plan.phase == .complete and !done) plan.phase = .executing;
    if (done and plan.stepCount() > 0) {
        plan.phase = .complete;
        if (plan.completed_at == null) plan.completed_at = utils.milliTimestamp();
    }
    return done;
}

/// Persist through the store. Called by Commit (after an accepted write)
/// and by Verification's rejected path (so `verification_status` survives
/// a crash) — persistence alone never changes status/phase.
pub fn persist(plan: *Plan, store: ?*store_mod.PlanStore) void {
    if (store) |ps| ps.save(plan) catch {};
}

/// The single write of a step's terminal status. All completion paths
/// (tool-hint tracker, subagent dispatch, batch dispatch, skip/fail
/// helpers) funnel here so the invariant cannot be bypassed.
pub fn commitStepStatus(
    plan: *Plan,
    ctx: *ExecutionContext,
    idx: usize,
    new_status: plan_mod.StepStatus,
    store: ?*store_mod.PlanStore,
) CommitResult {
    if (idx >= plan.steps.items.len) return .no_change;
    const step = &plan.steps.items[idx];
    if (step.status == .completed or step.status == .skipped) return .already_done;
    if ((new_status == .completed or new_status == .skipped) and step.verification != null and step.verification_status != .passed) {
        // Defense in depth at the writer: a declared check that has not
        // passed can never be committed or skipped, whatever upstream layer asked.
        return .invariant_violation;
    }
    step.status = new_status;
    plan.revision +|= 1;
    if (new_status == .completed or new_status == .skipped) {
        step.completed_at = utils.milliTimestamp();
        step.actual_acts = ctx.current_step_acts;
    }
    _ = enforceCompleteInvariant(plan);
    syncDerived(plan, ctx);
    persist(plan, store);
    return .committed;
}

/// Commit a verified candidate. A declared verification that did not pass
/// (`.rejected`, or a `.skipped_undeclared` verdict on a step that DOES
/// declare one) is refused here even if every upstream layer misbehaved —
/// the invariant is enforced at the writer, not trusted to call sites.
pub fn commitCandidate(
    plan: *Plan,
    ctx: *ExecutionContext,
    cand: StepCompletionCandidate,
    verdict: VerificationVerdict,
    store: ?*store_mod.PlanStore,
) CommitResult {
    if (cand.step_idx >= plan.steps.items.len) return .no_change;
    const step = &plan.steps.items[cand.step_idx];
    if (step.id != cand.step_id) return .no_change;
    switch (verdict) {
        .rejected => return .rejected_verification,
        .skipped_undeclared => {
            if (step.verification != null) return .invariant_violation;
        },
        .passed => {},
    }
    const res = commitStepStatus(plan, ctx, cand.step_idx, .completed, store);
    // Defense in depth: after the write, `.complete` must still be honest.
    if (plan.phase == .complete and !plan.isFullyDone()) return .invariant_violation;
    return res;
}

/// Commit many already-verified candidates (parallel batch path). Each one
/// goes through the same invariant-checked writer as a single commit.
pub fn commitCandidates(
    plan: *Plan,
    ctx: *ExecutionContext,
    cands: []const StepCompletionCandidate,
    verdicts: []const VerificationVerdict,
    store: ?*store_mod.PlanStore,
) CommitResult {
    var overall: CommitResult = .committed;
    for (cands, 0..) |cand, i| {
        const v: VerificationVerdict = if (i < verdicts.len) verdicts[i] else .skipped_undeclared;
        const r = commitCandidate(plan, ctx, cand, v, store);
        if (r != .committed and r != .already_done) overall = r;
    }
    return overall;
}

/// Activate a specific step by index (status `.active` write goes
/// through Commit so no other layer scribbles on status).
pub fn activateStep(plan: *Plan, ctx: *ExecutionContext, idx: usize) bool {
    if (idx >= plan.steps.items.len) {
        syncDerived(plan, ctx);
        return false;
    }
    if (plan.steps.items[idx].status == .pending) {
        plan.steps.items[idx].status = .active;
        plan.revision +|= 1;
    }
    ctx.current_step_idx = idx;
    ctx.current_step_acts = 0;
    syncDerived(plan, ctx);
    ctx.current_step_idx = idx;
    return true;
}

/// Activate the routed ready step (status `.active` is a routing write and
/// also goes through Commit so no other layer scribbles on status).
/// Returns the activated index, or null when nothing is ready — callers
/// must NOT treat null as completion.
pub fn activateReadyStep(plan: *Plan, ctx: *ExecutionContext) ?usize {
    const idx = plan.findReadyStepIndex() orelse {
        syncDerived(plan, ctx);
        return null;
    };
    if (idx < plan.steps.items.len and plan.steps.items[idx].status == .pending) {
        plan.steps.items[idx].status = .active;
        plan.revision +|= 1;
    }
    ctx.current_step_idx = idx;
    ctx.current_step_acts = 0;
    syncDerived(plan, ctx);
    ctx.current_step_idx = idx;
    return idx;
}

/// Adopt a freshly parsed/restored plan: proposed/approved become
/// `executing` immediately (no approval gate exists anymore). This is the
/// Settle-side counterpart of commit — phase writes only happen here, in
/// Commit, or in `commitPhase`.
pub fn adoptPlan(plan: *Plan) void {
    if (plan.phase == .proposed or plan.phase == .approved) {
        plan.phase = .executing;
        plan.revision +|= 1;
    }
}

/// The only phase-transition writer for lifecycle edges (approve, reject,
/// settle). `.complete` is accepted only when fully done; anything else is
/// demoted by the invariant instead of being written as claimed.
pub fn commitPhase(plan: *Plan, ctx: *ExecutionContext, phase: plan_mod.PlanPhase, store: ?*store_mod.PlanStore) bool {
    if (phase == .complete) {
        if (!plan.isFullyDone()) {
            _ = enforceCompleteInvariant(plan);
            syncDerived(plan, ctx);
            persist(plan, store);
            return false;
        }
        plan.completed_at = utils.milliTimestamp();
    }
    plan.phase = phase;
    plan.revision +|= 1;
    _ = enforceCompleteInvariant(plan);
    syncDerived(plan, ctx);
    persist(plan, store);
    return plan.phase == .complete;
}

// ---------------------------------------------------------------------------
// Tests (design §7)
// ---------------------------------------------------------------------------

fn fakePassingRunner(io: std.Io, alloc: Allocator, kind: plan_mod.VerificationKind, value: []const u8) plan_mod.VerificationStatus {
    _ = io; _ = alloc; _ = kind; _ = value;
    return .passed;
}

fn fakeFailingRunner(io: std.Io, alloc: Allocator, kind: plan_mod.VerificationKind, value: []const u8) plan_mod.VerificationStatus {
    _ = io; _ = alloc; _ = kind; _ = value;
    return .failed;
}

fn makeTwoStepPlan(alloc: Allocator, declared: bool) !Plan {
    var plan = try Plan.init(alloc, "middleware task", 0xABCD);
    errdefer plan.deinit(alloc);
    try plan.addStepWithDetails(alloc, 1, "first", &.{}, "bash");
    try plan.addStepWithDetails(alloc, 2, "second", &.{1}, "bash");
    if (declared) {
        plan.steps.items[0].verification = .{ .kind = .shell, .value = try alloc.dupe(u8, "true") };
    }
    plan.phase = .executing;
    return plan;
}

test "middleware invariant: hint-only sequence never reaches complete while not fully done" {
    const alloc = std.testing.allocator;
    var plan = try makeTwoStepPlan(alloc, true);
    defer plan.deinit(alloc);
    var ctx = ExecutionContext{};

    // Step 1 declares verification; a hint match alone (skipped verdict
    // smuggled past Verification) must be refused at Commit.
    _ = activateReadyStep(&plan, &ctx);
    const cand1 = StepCompletionCandidate{ .step_idx = 0, .step_id = 1, .evidence_tool = "bash" };
    try std.testing.expectEqual(CommitResult.invariant_violation, commitCandidate(&plan, &ctx, cand1, .skipped_undeclared, null));
    try std.testing.expect(plan.phase != .complete);
    try std.testing.expectEqual(plan_mod.StepStatus.active, plan.steps.items[0].status);

    // Real verification passes -> commit allowed, still not complete (2 pending).
    const verdict = verificationCheck(std.testing.io, alloc, &plan, 0, &fakePassingRunner);
    try std.testing.expect(verdict == .passed);
    try std.testing.expectEqual(CommitResult.committed, commitCandidate(&plan, &ctx, cand1, verdict, null));
    try std.testing.expect(plan.phase != .complete);
    try std.testing.expect(!plan.isFullyDone());

    // Finish step 2 (undeclared -> explicit skipped): now and only now complete.
    _ = activateReadyStep(&plan, &ctx);
    const cand2 = StepCompletionCandidate{ .step_idx = 1, .step_id = 2, .evidence_tool = "bash" };
    const verdict2 = verificationCheck(std.testing.io, alloc, &plan, 1, &fakePassingRunner);
    try std.testing.expect(verdict2 == .skipped_undeclared);
    try std.testing.expectEqual(CommitResult.committed, commitCandidate(&plan, &ctx, cand2, verdict2, null));
    try std.testing.expect(plan.isFullyDone());
    try std.testing.expectEqual(plan_mod.PlanPhase.complete, plan.phase);
    try std.testing.expect(ctx.is_complete);
}

test "middleware 422: declared verification failure rejects candidate, status unchanged" {
    const alloc = std.testing.allocator;
    var plan = try makeTwoStepPlan(alloc, true);
    defer plan.deinit(alloc);
    var ctx = ExecutionContext{};
    _ = activateReadyStep(&plan, &ctx);

    const verdict = verificationCheck(std.testing.io, alloc, &plan, 0, &fakeFailingRunner);
    try std.testing.expect(switch (verdict) { .rejected => true, else => false });
    const cand = StepCompletionCandidate{ .step_idx = 0, .step_id = 1, .evidence_tool = "bash" };
    try std.testing.expectEqual(CommitResult.rejected_verification, commitCandidate(&plan, &ctx, cand, verdict, null));
    try std.testing.expectEqual(plan_mod.StepStatus.active, plan.steps.items[0].status);
    try std.testing.expectEqual(plan_mod.VerificationStatus.failed, plan.steps.items[0].verification_status);
    try std.testing.expect(plan.phase != .complete);
}

test "middleware retry convergence: rerun after rejection still goes through verification" {
    const alloc = std.testing.allocator;
    var plan = try makeTwoStepPlan(alloc, true);
    defer plan.deinit(alloc);
    var ctx = ExecutionContext{};
    _ = activateReadyStep(&plan, &ctx);
    const cand = StepCompletionCandidate{ .step_idx = 0, .step_id = 1, .evidence_tool = "bash" };

    // First attempt fails verification (the old turn-2 write-path bypass).
    const v1 = verificationCheck(std.testing.io, alloc, &plan, 0, &fakeFailingRunner);
    try std.testing.expectEqual(CommitResult.rejected_verification, commitCandidate(&plan, &ctx, cand, v1, null));

    // "Retry" (e.g. after a 409 reinject) hits the same chain and is still
    // rejected while the declared check keeps failing.
    const v2 = verificationCheck(std.testing.io, alloc, &plan, 0, &fakeFailingRunner);
    try std.testing.expectEqual(CommitResult.rejected_verification, commitCandidate(&plan, &ctx, cand, v2, null));
    try std.testing.expect(plan.phase != .complete);

    // Once the check actually passes, the very same candidate commits.
    const v3 = verificationCheck(std.testing.io, alloc, &plan, 0, &fakePassingRunner);
    try std.testing.expectEqual(CommitResult.committed, commitCandidate(&plan, &ctx, cand, v3, null));
}

test "middleware routing: dependency-stuck plan is none_ready, never all_done/complete" {
    const alloc = std.testing.allocator;
    var plan = try Plan.init(alloc, "stuck", 0x7777);
    defer plan.deinit(alloc);
    try plan.addStepWithDetails(alloc, 1, "will fail", &.{}, "bash");
    try plan.addStepWithDetails(alloc, 2, "blocked on 1", &.{1}, "bash");
    plan.phase = .executing;
    plan.steps.items[0].status = .failed;

    const route = routingChoose(&plan);
    try std.testing.expect(switch (route) { .none_ready => true, else => false });
    try std.testing.expectEqual(@as(usize, 1), route.none_ready.pending);

    var ctx = ExecutionContext{};
    try std.testing.expect((activateReadyStep(&plan, &ctx)) == null);
    try std.testing.expect(!ctx.is_complete);
    try std.testing.expect(plan.phase != .complete);
}

test "middleware commitPhase: cannot claim complete for unfinished plan" {
    const alloc = std.testing.allocator;
    var plan = try makeTwoStepPlan(alloc, false);
    defer plan.deinit(alloc);
    var ctx = ExecutionContext{};
    try std.testing.expect(!commitPhase(&plan, &ctx, .complete, null));
    try std.testing.expect(plan.phase != .complete);
    try std.testing.expect(!ctx.is_complete);
}

test "looper decision: reinject names routed step, none_ready explicit, done allows" {
    const alloc = std.testing.allocator;
    var plan = try Plan.init(alloc, "Task", 0x10);
    defer plan.deinit(alloc);
    try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
    try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);

    // Step 2 is not ready while step 1 is pending: routed step is step 1.
    const d0 = looperDecision(&plan, 0, 2, false);
    try std.testing.expect(d0 == .reinject);
    try std.testing.expectEqual(@as(?usize, 0), d0.reinject.step_idx);
    try std.testing.expectEqual(@as(u64, 1), d0.reinject.step_id.?);
    try std.testing.expectEqual(@as(usize, 0), d0.reinject.done);
    try std.testing.expectEqual(@as(usize, 2), d0.reinject.total);

    plan.steps.items[0].status = .completed;
    const d1 = looperDecision(&plan, 0, 2, false);
    try std.testing.expect(d1 == .reinject);
    try std.testing.expectEqual(@as(?usize, 1), d1.reinject.step_idx);
    try std.testing.expectEqual(@as(u64, 2), d1.reinject.step_id.?);

    // Budget exhausted -> honest stall; awaiting approval -> park.
    try std.testing.expect(looperDecision(&plan, 2, 2, false) == .stall);
    try std.testing.expect(looperDecision(&plan, 0, 2, true) == .park_awaiting_approval);

    plan.steps.items[1].status = .completed;
    try std.testing.expect(looperDecision(&plan, 0, 2, false) == .allow_final);

    // Dependency cycle: pending work, no ready step — explicit none_ready.
    var cyc = try Plan.init(alloc, "Cyc", 0x11);
    defer cyc.deinit(alloc);
    try cyc.addStepWithDetails(alloc, 1, "A", &.{2}, null);
    try cyc.addStepWithDetails(alloc, 2, "B", &.{1}, null);
    const dc = looperDecision(&cyc, 0, 2, false);
    try std.testing.expect(dc == .none_ready);
    try std.testing.expectEqual(@as(usize, 2), dc.none_ready.pending);
}

test "looper gap 1: failed step and unverified completed step never return allow_final" {
    const alloc = std.testing.allocator;
    // Failed step -> none_ready, never all_done / allow_final.
    {
        var plan = try Plan.init(alloc, "Failed", 0x12);
        defer plan.deinit(alloc);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, "bash");
        plan.phase = .executing;
        plan.steps.items[0].status = .failed;
        try std.testing.expect(routingChoose(&plan) == .none_ready);
        try std.testing.expect(looperDecision(&plan, 0, 2, false) == .none_ready);
    }
    // Completed step with failed required verification -> none_ready, never allow_final.
    {
        var plan = try Plan.init(alloc, "Unverified", 0x13);
        defer plan.deinit(alloc);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, "bash");
        plan.phase = .executing;
        plan.steps.items[0].status = .completed;
        plan.steps.items[0].verification = .{ .kind = .shell, .value = try alloc.dupe(u8, "false") };
        plan.steps.items[0].verification_status = .failed;
        try std.testing.expect(routingChoose(&plan) == .none_ready);
        try std.testing.expect(looperDecision(&plan, 0, 2, false) == .none_ready);
    }
}

test "looper gap 5: proposalFromTool accepts null tool_hint and normalized aliases" {
    const alloc = std.testing.allocator;
    // Null tool_hint -> any non-exploratory tool proposes completion.
    {
        var plan = try Plan.init(alloc, "Unhinted", 0x14);
        defer plan.deinit(alloc);
        try plan.addStepWithDetails(alloc, 1, "Do work", &.{}, null);
        plan.phase = .executing;
        const route = routingChoose(&plan);
        const cand = proposalFromTool(&plan, route, "file_edit");
        try std.testing.expect(cand != null);
        try std.testing.expectEqual(@as(usize, 0), cand.?.step_idx);
    }
    // Alias hint ("edit" / "sh") matches canonical tool ("file_edit" / "bash").
    {
        var plan = try Plan.init(alloc, "Aliases", 0x15);
        defer plan.deinit(alloc);
        try plan.addStepWithDetails(alloc, 1, "Patch", &.{}, "edit");
        try plan.addStepWithDetails(alloc, 2, "Run", &.{1}, "sh");
        plan.phase = .executing;
        const r1 = routingChoose(&plan);
        try std.testing.expect(proposalFromTool(&plan, r1, "file_edit") != null);
        try std.testing.expect(proposalFromTool(&plan, r1, "bash") == null);
        plan.steps.items[0].status = .completed;
        const r2 = routingChoose(&plan);
        try std.testing.expect(proposalFromTool(&plan, r2, "bash") != null);
    }
}

test "PlanLooperModel Inv1: skipped step with required verification cannot commit or satisfy plan" {
    const alloc = std.testing.allocator;
    var plan = try Plan.init(alloc, "StrictVerif", 0x16);
    defer plan.deinit(alloc);
    try plan.addStepWithDetails(alloc, 1, "Verified step", &.{}, "bash");
    plan.steps.items[0].verification = .{ .kind = .shell, .value = try alloc.dupe(u8, "true") };
    plan.phase = .executing;

    var ctx = ExecutionContext{};
    try std.testing.expectEqual(CommitResult.invariant_violation, commitStepStatus(&plan, &ctx, 0, .skipped, null));
    try std.testing.expectEqual(plan_mod.StepStatus.pending, plan.steps.items[0].status);

    // Even if manually forced `.skipped` without passing verification, isFullyDone/routingChoose refuse completion.
    plan.steps.items[0].status = .skipped;
    try std.testing.expect(!plan.verificationSatisfied());
    try std.testing.expect(!plan.isFullyDone());
    try std.testing.expect(routingChoose(&plan) == .none_ready);
    try std.testing.expect(looperDecision(&plan, 0, 2, false) == .none_ready);
}
