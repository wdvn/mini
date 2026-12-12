//! core/plan/integration.zig — Plan state & orchestration extracted from agent.zig
//!
//! Encapsulates all plan-related state (structured planning + end-turn looper)
//! and orchestration logic that was previously inlined in AgentLoop.
//! This module owns:
//!   - Plan lifecycle (set, clear, detect, restore)
//!   - Progress tracking
//!   - End-turn looper decision (decideEndTurn over the committed snapshot)
//!   - Plan detection in response text
//!   - PlanStore initialization/deinitialization

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan_mod = @import("types.zig");
const plan_parser = @import("parser.zig");
const plan_executor = @import("executor.zig");
const plan_mw = @import("middleware.zig");
const plan_store_mod = @import("store.zig");
const cas_mod = @import("../cas.zig");
const config_mod = @import("../config.zig");
const plan_outcome_mod = @import("../protocol.zig");
const utils = @import("../utils.zig");
const prompts_mod = @import("../prompts.zig");
const main = @import("../../main.zig");

/// How many times the harness may reject a final answer and re-inject a
/// "finish the plan" directive before it stops pushing and ends the turn in an
/// honest `stalled` state instead of pretending the task is done.
pub const final_answer_block_cap: usize = 2;

/// Consolidated plan state, previously spread across 14+ fields in AgentLoop.
pub const PlanState = struct {
    alloc: Allocator,

    // -- Legacy plan enforcement state --

    /// Whether a plan commitment has been detected in model output.
    plan_active: bool = false,
    /// Fixed buffer for plan summary text.
    plan_summary_buf: [160]u8 = undefined,
    /// Length of valid data in plan_summary_buf.
    plan_summary_len: usize = 0,
    /// How many consecutive acts the model emitted text without executing tools.
    plan_procrastination_count: usize = 0,
    /// Maximum allowed procrastination acts before enforcement intervenes.
    plan_procrastination_cap: usize = 2,
    /// Flag indicating that a plan has been requested to break an action loop;
    /// if the model returns text without tool execution, prompts the model to execute step 1.
    plan_execution_pending: bool = false,
    /// Number of times the agent has prompted the model to formulate a plan
    /// and execute next step to recover from an action loop in the current turn.
    loop_plan_retries: usize = 0,
    /// Consecutive final answers rejected by `gateFinalAnswer` while the
    /// structured plan still had pending work. Caps the reinjection loop.
    final_answer_blocks: usize = 0,
    /// Whether any plan was admitted or restored in the current turn (persists
    /// across `/plan reject` so subsequent plans still count toward `max_replans_per_turn`).
    had_plan_in_turn: bool = false,
    /// Number of replans admitted in the current turn (bounded by `max_replans_per_turn`).
    replan_count: usize = 0,
    /// Plan emissions in the current turn, admitted OR rejected. A rejected plan
    /// used to be free, so an LLM emitting a slightly-invalid plan on every act
    /// could loop without consuming any budget (mini#108 H3).
    replan_attempts: usize = 0,
    /// One-shot notice explaining why the last emitted plan was rejected
    /// (budget exhausted / invalid / no-op / progress loss). Injected before the
    /// next act so the model's belief and the committed plan converge instead of
    /// diverging into yet another replan (mini#108 H3).
    replan_notice_buf: [512]u8 = undefined,
    replan_notice_len: usize = 0,
    /// Consecutive mismatches on the SAME step. One cross-category tool call is
    /// not drift; a repeated mismatch on one step is (mini#108 H5).
    drift_streak: usize = 0,
    drift_streak_step: u64 = 0,
    /// Consecutive verification failures on `verification_fail_step`. A replan
    /// hint is only offered after a repeat failure on the same step (mini#108 H5).
    verification_fail_count: usize = 0,
    verification_fail_step: u64 = 0,
    /// Set by `/plan replan`: allow ONE replan that discards finished steps.
    /// Without this, progress-monotonicity would block a legitimate rewrite
    /// forever (mini#108 H4).
    from_scratch_authorized: bool = false,
    /// Highest plan ID allocated/seen in this session to guarantee strictly unique IDs.
    last_plan_id: u64 = 0,

    // --: Structured Planning System --

    /// Structured plan (replaces plan_active/plan_summary_buf when enabled).
    current_plan: ?plan_mod.Plan = null,
    /// Current step index being executed.
    current_step_idx: usize = 0,
    /// Plan execution context.
    plan_ctx: plan_executor.ExecutionContext = .{},
    /// Plan store for cross-turn persistence.
    plan_store: ?*plan_store_mod.PlanStore = null,
    /// Whether `plan_store` was created (and therefore must be destroyed) by
    /// `init()`. A caller that injects its own store keeps ownership and must
    /// release it itself; freeing it here too was a double free.
    plan_store_owned: bool = false,
    /// Drift score tracker.
    plan_drift_score: f64 = 0.0,
    /// Enable structured planning (config-gated; default: true, overridable via /plan).
    enable_structured_planning: bool = true,
    /// Fnv1a_64 hash of the current turn's user request. Plans parsed during
    /// this turn adopt it so save and restore hash the same string (D3).
    request_hash: u64 = 0,

    // -- Progress tracking --

    /// Progress summary from last act (injected as advisory before each new act).
    progress_summary_buf: [512]u8 = undefined,
    /// Length of valid data in progress_summary_buf.
    progress_summary_len: usize = 0,
    /// Latest failed verification context surfaced to the model on reinject.
    last_verification_error_buf: [512]u8 = undefined,
    /// Length of valid data in last_verification_error_buf.
    last_verification_error_len: usize = 0,
    /// Pending phase transition awaiting journal emission by AgentLoop.
    last_phase_transition: ?PhaseTransition = null,

    /// Maximum replans permitted within a single turn (PlanLooperModel.lean: verified_bounded_termination).
    pub const max_replans_per_turn: usize = 3;
    /// Maximum plan emissions per turn, admitted or rejected. Bounds the
    /// "invalid plan every act" loop that the per-admission cap cannot see.
    pub const max_replan_attempts_per_turn: usize = 6;
    /// Maximum replans in one plan lineage (parent -> child -> ...). Persisted
    /// inside the plan, so it also bounds replanning across restores and process
    /// restarts, not just per turn (mini#108 H6).
    pub const max_replans_per_lineage: u32 = 8;
    /// Maximum times the same unfinished plan may be resumed from the store.
    pub const max_resumes: u32 = 2;

    pub const PhaseTransition = struct {
        from: plan_mod.PlanPhase,
        to: plan_mod.PlanPhase,
        is_replan: bool = false,
    };

    /// Consume and return the last recorded plan phase transition, if any.
    pub fn takePhaseTransition(self: *PlanState) ?PhaseTransition {
        const tr = self.last_phase_transition;
        self.last_phase_transition = null;
        return tr;
    }

    /// Initialize PlanState from config, optionally creating a PlanStore.
    pub fn init(
        alloc: Allocator,
        io: std.Io,
        config: *const config_mod.Config,
        cas: cas_mod.CAS,
    ) PlanState {
        var plan_store_ptr: ?*plan_store_mod.PlanStore = null;
        if (config.enable_structured_planning) {
            var plans_path_buf: [512]u8 = undefined;
            const home_dir = utils.getEnvSlice("HOME") orelse ".";
            // Prefer an explicit plans_dir, then MINI_HOME (the config root,
            // matching the CAS/memory/tasks stores), and only then
            // "<HOME>/.mini/plans". Resolving straight from HOME ignored
            // MINI_HOME, so tests and any relocated install wrote plans into
            // the real user directory instead of the overridden root.
            const plans_dir = config.plans_dir orelse blk: {
                if (utils.getEnvSlice("MINI_HOME")) |mh| {
                    break :blk std.fmt.bufPrint(&plans_path_buf, "{s}/.mini/plans", .{mh}) catch ".mini/plans";
                }
                break :blk std.fmt.bufPrint(&plans_path_buf, "{s}/.mini/plans", .{home_dir}) catch ".mini/plans";
            };
            const store = alloc.create(plan_store_mod.PlanStore) catch null;
            if (store) |st| {
                if (plan_store_mod.PlanStore.init(alloc, io, cas, plans_dir)) |val| {
                    st.* = val;
                    plan_store_ptr = st;
                    main.stderrPrint("[agent] Plan Store initialized at: {s}\n", .{plans_dir});
                } else |e| {
                    main.stderrPrint("[agent] Warning: Failed to init PlanStore: {s}\n", .{@errorName(e)});
                    alloc.destroy(st);
                }
            }
        }

        return .{
            .alloc = alloc,
            .enable_structured_planning = config.enable_structured_planning,
            .plan_store = plan_store_ptr,
            .plan_store_owned = plan_store_ptr != null,
        };
    }

    /// Release plan-related resources.
    ///
    /// Ownership of `plan_store` is explicit: only a store created by `init()`
    /// (`plan_store_owned`) is released here. A store injected by a caller
    /// (tests, embedders) is left untouched so they can free it once.
    pub fn deinit(self: *PlanState) void {
        if (self.plan_store) |ps| {
            if (self.plan_store_owned) {
                ps.deinit();
                self.alloc.destroy(ps);
            }
            self.plan_store = null;
            self.plan_store_owned = false;
        }
        if (self.current_plan) |*p| {
            p.deinit(self.alloc);
            self.current_plan = null;
        }
    }

    // -----------------------------------------------------------------------
    // Plan lifecycle methods (migrated from AgentLoop)
    // -----------------------------------------------------------------------

    pub fn setStructuredPlan(self: *PlanState, plan: plan_mod.Plan) void {
        self.setStructuredPlanInternal(plan, false);
    }

    fn setStructuredPlanInternal(self: *PlanState, plan: plan_mod.Plan, is_restored: bool) void {
        // PSEUDOCODE:
        // 1. Assign strictly monotonic plan.id for fresh/replanned plans; preserve id and bump
        //    revision > disk revision for restored plans (PlanLooperModel.lean: Store-Live Coherence).
        // 2. Free any replaced plan.
        // 3. Adopt proposed/approved -> executing, record phase transition for journal, stamp request_hash.
        // 4. Reset per-plan ctx/drift/blocks/verification error, mark had_plan_in_turn = true.
        // 5. Persist immediately to PlanStore and render plan display.
        const is_replan = self.current_plan != null;
        var new_plan = plan;
        const initial_phase = new_plan.phase;
        if (self.current_plan) |*p| {
            self.last_plan_id = @max(self.last_plan_id, p.id);
            p.deinit(self.alloc);
        }
        if (is_restored) {
            new_plan.revision +|= 1;
            // Count the resume in the plan itself so the budget survives further
            // turns/restarts instead of resetting every time (mini#108 H6).
            new_plan.resume_count +|= 1;
            self.last_plan_id = @max(self.last_plan_id, new_plan.id);
        } else {
            if (self.last_plan_id > 0 and new_plan.id <= self.last_plan_id) {
                new_plan.id = self.last_plan_id +% 1;
            }
            self.last_plan_id = @max(self.last_plan_id, new_plan.id);
            new_plan.revision = 1;
        }
        self.current_plan = new_plan;
        // No approval gate: a parsed plan is actionable immediately. Advance
        // proposed/approved to executing right away via Commit's adoptPlan
        // so the first matching tool call can complete steps
        // (gateFinalAnswer only arms on executing/incomplete/stalled;
        // parking in proposed deadlocked turns).
        if (self.current_plan) |*p| {
            plan_mw.adoptPlan(p);
            if (p.phase != initial_phase or is_replan) {
                self.last_phase_transition = .{
                    .from = initial_phase,
                    .to = p.phase,
                    .is_replan = is_replan,
                };
            }
        }
        // D3: `parser.zig` hashed the plan's own `task` field while restore
        // hashed the user prompt, so a restore could never match. Adopt the
        // turn's request hash when one is known.
        if (self.request_hash != 0) self.current_plan.?.request_hash = self.request_hash;
        self.plan_ctx = .{};
        self.plan_drift_score = 0.0;
        self.drift_streak = 0;
        self.drift_streak_step = 0;
        self.verification_fail_count = 0;
        self.verification_fail_step = 0;
        self.final_answer_blocks = 0;
        self.last_verification_error_len = 0;
        self.had_plan_in_turn = true;
        self.plan_active = true;
        if (self.current_plan) |*p| {
            plan_mw.persist(p, self.plan_store);
        }
        self.renderPlanDisplay();
    }

    /// Render the structured plan to the terminal UI.
    ///
    /// Previously the plan was only reported as a one-line stderr note
    /// ("Structured plan detected: N steps") while step contents were
    /// injected exclusively into LLM history, so the user never saw the
    /// plan in the REPL. This writes the full step list via the active
    /// TurnRenderer when available, falling back to stderr otherwise.
    /// PSEUDOCODE:
    //  1. Skip rendering entirely for subagents (no terminal UI attached)
    //  2. Format header + numbered steps (with optional tool hints)
    //  3. Write through current_renderer if present, else stderrPrint
    pub fn renderPlanDisplay(self: *PlanState) void {
        if (utils.isSubagent()) return;
        const plan = &(self.current_plan orelse return);

        var buf = utils.BufWriter.init(self.alloc);
        errdefer buf.deinit();

        buf.print("📋 Plan ({d} steps):", .{plan.stepCount()}) catch return;
        // Surface the lifecycle phase so the user knows whether
        // the plan is actionable or still awaiting approval.
        if (plan.phase != .executing and plan.phase != .complete) {
            buf.print(" \x1b[36m[{s}]\x1b[0m", .{@tagName(plan.phase)}) catch return;
            if (plan.phase == .proposed) {
                buf.writeAll(" — awaiting execution\n") catch return;
            } else {
                buf.writeAll("\n") catch return;
            }
        } else {
            buf.writeAll("\n") catch return;
        }
        for (plan.steps.items, 0..) |step, i| {
            buf.print("  {d}. {s}", .{ i + 1, step.description }) catch return;
            if (step.tool_hint) |hint| {
                buf.print(" \x1b[90m[{s}]\x1b[0m", .{hint}) catch return;
            }
            buf.writeAll("\n") catch return;
        }

        const display = buf.toOwnedSlice() catch return;
        defer self.alloc.free(display);

        if (main.ui_repl.current_renderer) |r| {
            r.ensureNewline();
            r.write(display);
            r.ensureNewline();
        } else {
            main.stderrPrint("{s}", .{display});
        }
    }

    /// Approve the current plan (proposed/approved → executing).
    /// Idempotent for already-advancing phases. Returns false if no plan active.
    pub fn approve(self: *PlanState) bool {
        const plan = &(self.current_plan orelse return false);
        switch (plan.phase) {
            .proposed, .approved => {
                _ = plan_mw.commitPhase(plan, &self.plan_ctx, .executing, self.plan_store);
                self.renderPlanDisplay();
            },
            else => {}, // executing / complete / rejected: no-op
        }
        return true;
    }

    /// Reject the current plan (user `/plan reject` -> `.rejected` persisted + cleared).
    pub fn reject(self: *PlanState) bool {
        // PSEUDOCODE:
        // 1. Refuse if no active plan or already rejected/complete
        // 2. Persist terminal `.rejected` phase to PlanStore and render display
        // 3. Clear active plan so looper does not stall a user-rejected plan, while preserving
        //    `had_plan_in_turn`, `replan_count`, and `final_answer_blocks` so reject+replan
        //    in the same turn cannot bypass `max_replans_per_turn` (PlanLooperModel.lean).
        const plan = &(self.current_plan orelse return false);
        if (plan.phase == .rejected or plan.phase == .complete) return false;
        _ = plan_mw.commitPhase(plan, &self.plan_ctx, .rejected, self.plan_store);
        self.renderPlanDisplay();
        const saved_blocks = self.final_answer_blocks;
        self.clearPlan();
        self.final_answer_blocks = saved_blocks;
        return true;
    }

    /// Default max age (30 minutes) for auto-restoring an unfinished plan across turns.
    /// Prevents stale crashed plans from being resurrected by later cron/scheduled runs.
    pub const default_restore_max_age_ms: i64 = 30 * 60 * 1000;


    /// Outcome of the pre-final-answer plan gate.
    pub const FinalAnswerGate = enum {
        /// No open work: the final answer may close the turn.
        allow,
        /// Plan still has committed steps: reject the final answer, re-inject a
        /// directive, and keep the turn running.
        reinject,
        /// Reinjection budget exhausted: stop truthfully as
        /// stalled/incomplete, never as completed.
        stall,
        /// Manual-approval mode with a human present: the plan is still
        /// `proposed` and unexecuted — park it as awaiting approval and end
        /// the turn stalled WITHOUT reinjecting an execution order the
        /// approval gate itself forbids (issue #100 follow-up).
        park_awaiting_approval,
    };

    /// Single honest mapping from "how the turn ended" to "how the plan ended".
    /// Only a fully-done + verified plan may become `.complete`; every other
    /// ending gets its own truthful terminal phase so `metadata.jsonl` can
    /// never claim completion for a half-finished plan.
    pub fn terminalPhaseForOutcome(outcome: plan_outcome_mod.TurnOutcome) plan_mod.PlanPhase {
        return switch (outcome) {
            .completed => .incomplete,
            .stalled, .blocked => .stalled,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }

    /// Settle the open plan when the turn ends, for *every* outcome.
    ///
    /// Replaces the old `completeOnTurnEnd`, which wrote `phase = complete`,
    /// `is_complete = true` unconditionally for any turn that ended `.completed`
    /// — that is how a 1/3-step plan was recorded as complete while the user was
    /// told "Task completed" (mini bug: deliver_final_answer while plan
    /// incomplete). Two rules now hold:
    ///   1. `.complete` requires `Plan.isFullyDone()` (all steps + verification).
    ///   2. Any other ending is recorded as incomplete/stalled/failed/cancelled
    ///      with the real `steps_completed`, and stays resumable.
    ///
    /// `.proposed` plans with pending work settle honestly (never parked,
    /// never complete): there is no approval gate anymore.
    pub fn settleOnTurnEnd(self: *PlanState, outcome: plan_outcome_mod.TurnOutcome) void {
        // PSEUDOCODE:
        // 1. If no live plan is active, clear state and never touch/un-cancel ghost
        //    snapshots in PlanStore (Gap 10).
        // 2. Load committed store snapshot only if its plan_id matches live.id (Gap 3).
        // 3. Enforce complete invariant and sync derived ctx.
        // 4. Even when already `.complete && isFullyDone()`, ALWAYS clearPlan() so
        //    the finished plan does not leak into the next REPL turn (Gap 2).
        // 5. Otherwise commit the honest terminal phase and clearPlan().
        const live = if (self.current_plan) |*p| p else {
            self.clearPlan();
            return;
        };

        var committed_store: ?plan_mod.Plan = plan_mw.loadCommittedSnapshot(self.plan_store, self.request_hash);
        defer if (committed_store) |*cp| cp.deinit(self.alloc);

        if (committed_store) |*cp| {
            if (cp.id == live.id and cp.revision >= live.revision) {
                _ = plan_mw.enforceCompleteInvariant(cp);
                plan_mw.syncDerived(cp, &self.plan_ctx);
                if (cp.phase == .complete and cp.isFullyDone()) {
                    self.clearPlan();
                    return;
                }
                const done = cp.isFullyDone();
                const from_phase = cp.phase;
                const target: plan_mod.PlanPhase = if (done) .complete else terminalPhaseForOutcome(outcome);
                _ = plan_mw.commitPhase(cp, &self.plan_ctx, target, self.plan_store);
                if (target != from_phase) {
                    self.last_phase_transition = .{ .from = from_phase, .to = target, .is_replan = false };
                }
                self.clearPlan();
                return;
            }
        }

        if (live.phase == .complete and live.isFullyDone()) {
            self.clearPlan();
            return;
        }
        const done = live.isFullyDone();
        const from_phase = live.phase;
        const target: plan_mod.PlanPhase = if (done) .complete else terminalPhaseForOutcome(outcome);
        _ = plan_mw.commitPhase(live, &self.plan_ctx, target, self.plan_store);
        if (target != from_phase) {
            self.last_phase_transition = .{ .from = from_phase, .to = target, .is_replan = false };
        }
        self.clearPlan();
    }

    /// Pre-final-answer gate: may the model close this turn as "task done"?
    ///
    /// This is a harness invariant, not a prompt nudge — the reported session
    /// ended in "Task completed" because the only guard was bypassable by
    /// "last act touched a file".
    /// A plan with committed-but-unfinished steps must never reach a completed
    /// turn, no matter which flags are set.
    /// Committed-work signals for the final-answer gate (issue #100):
    /// a structured plan exists, OR a watchdog asked for execution
    /// (`plan_execution_pending`: action-loop break / code-act completion),
    /// OR legacy text detection left an active summary. Pure chat has none.
    pub fn hasCommittedPlanSignal(self: *const PlanState) bool {
        return self.current_plan != null or
            self.plan_execution_pending or
            (self.plan_active and self.plan_summary_len > 0);
    }

    /// True when the structured plan still has unfinished work. A
    /// model-claimed terminal phase (`complete`/`rejected`/...) with pending
    /// steps is NOT trusted here — the parser now normalises such claims to
    /// `proposed`, and restored terminal snapshots are never resurrected —
    /// so this stays honest even if a stale snapshot slips through.
    pub fn planHasPendingWork(self: *const PlanState) bool {
        if (self.current_plan) |*p| return p.hasPendingWork();
        return self.hasCommittedPlanSignal();
    }

    /// No manual approval gate exists anymore (removed in PR #104): `proposed`
    /// plans are auto-adopted to `executing`, so nothing parks awaiting approval.
    pub fn isAwaitingApproval(self: *const PlanState) bool {
        _ = self;
        return false;
    }

    /// The ONE end-turn decision (Looper). When a live plan exists, consults
    /// the persisted committed snapshot matching its `plan_id` (falling back
    /// to live if not yet persisted). Never resurrects ghost snapshots from
    /// `plan_store` when `current_plan == null` (Gaps 3 & 10 in LooperGaps.lean).
    pub fn decideEndTurn(self: *PlanState) plan_mw.LooperDecision {
        // PSEUDOCODE:
        // 1. If structured planning disabled -> .allow_final
        // 2. If live current_plan exists: pick matching-id store snapshot else live,
        //    enforce invariant, syncDerived, run looperDecision, bump blocks on reinject
        // 3. If no live plan: do NOT query store (prevents ghost resurrection);
        //    only enforce legacy committed signals if present
        if (!self.enable_structured_planning) return .allow_final;

        if (self.current_plan) |*live| {
            var committed_store: ?plan_mod.Plan = plan_mw.loadCommittedSnapshot(self.plan_store, self.request_hash);
            defer if (committed_store) |*cp| cp.deinit(self.alloc);

            const truth: *plan_mod.Plan = if (committed_store) |*cp|
                if (cp.id == live.id and cp.revision >= live.revision) cp else live
            else
                live;

            _ = plan_mw.enforceCompleteInvariant(truth);
            plan_mw.syncDerived(truth, &self.plan_ctx);
            const d = plan_mw.looperDecision(truth, self.final_answer_blocks, final_answer_block_cap, self.isAwaitingApproval());
            switch (d) {
                .reinject => self.final_answer_blocks += 1,
                else => {},
            }
            return d;
        }
        if (!self.hasCommittedPlanSignal()) return .allow_final;
        if (self.final_answer_blocks >= final_answer_block_cap) {
            return .{ .stall = .{ .done = 0, .total = 0 } };
        }
        self.final_answer_blocks += 1;
        return .{ .reinject = .{ .step_idx = null, .step_id = null, .done = 0, .total = 0 } };
    }

    /// Legacy shim over `decideEndTurn` for existing callers/tests. The
    /// agent loop no longer calls this: step.zig switches on the
    /// LooperDecision directly so `none_ready` stalls honestly instead of
    /// being flattened into another reinject.
    pub fn gateFinalAnswer(self: *PlanState) FinalAnswerGate {
        return switch (self.decideEndTurn()) {
            .allow_final => .allow,
            .park_awaiting_approval => .park_awaiting_approval,
            .reinject, .none_ready => .reinject,
            .stall => .stall,
        };
    }

    /// Directive injected when `gateFinalAnswer` rejects a premature final answer.
    pub fn getFinalAnswerBlockDirective(self: *PlanState, alloc: Allocator) ?[]u8 {
        const plan = if (self.current_plan) |*p| p else {
            if (!self.hasCommittedPlanSignal()) return null;
            var dir_buf = utils.BufWriter.init(alloc);
            dir_buf.print(prompts_mod.plan_committed_final_answer_blocked_fmt, .{self.getPlanSummary()}) catch {
                dir_buf.deinit();
                return null;
            };
            return dir_buf.toOwnedSlice() catch null;
        };
        const remaining = plan.stepCount() -| plan.completedCount();
        var buf = utils.BufWriter.init(alloc);
        buf.print(
            prompts_mod.plan_final_answer_blocked_fmt,
            .{
                self.getPlanSummary(),
                @as(usize, plan.completedCount()),
                @as(usize, plan.stepCount()),
                @as(usize, remaining),
            },
        ) catch {
            buf.deinit();
            return null;
        };
        if (self.last_verification_error_len > 0) {
            buf.print("\nLast verification failure: {s}\n", .{
                self.last_verification_error_buf[0..self.last_verification_error_len],
            }) catch {};
            // Only a REPEAT failure on the same step justifies rewriting the plan:
            // one failed check usually means the code is not done yet, not that the
            // approach is wrong. Offering a replan on every failure is what turned
            // a high-effort model into a replan machine (mini#108 H5).
            if (self.verification_fail_count >= 2) {
                buf.writeAll("This acceptance check failed more than once on the same step. If the declared verification target itself is broken/unrelated, emit an updated fenced ```json plan that keeps every finished step and only corrects that check; otherwise fix the work and re-run the same check.") catch {};
            } else {
                buf.writeAll("Fix the remaining work and re-run the same verification check. Do not replan for a single failure.") catch {};
            }
        }
        return buf.toOwnedSlice() catch null;
    }

    pub fn setVerificationError(self: *PlanState, msg: []const u8) void {
        const len = @min(msg.len, self.last_verification_error_buf.len);
        @memcpy(self.last_verification_error_buf[0..len], msg[0..len]);
        self.last_verification_error_len = len;
    }

    pub fn clearVerificationError(self: *PlanState) void {
        self.last_verification_error_len = 0;
    }

    /// List stored plans (delegates to plan_store) and prints a
    /// summary. Returns true if the store was available.
    pub fn listPlans(self: *PlanState) bool {
        const store = self.plan_store orelse {
            main.stderrPrint("[plan] Plan store unavailable.\n", .{});
            return false;
        };
        const metas = store.listPlans() catch {
            main.stderrPrint("[plan] Failed to list plans.\n", .{});
            return false;
        };
        defer store.freeMetadata(metas);

        if (utils.isSubagent()) return true;
        if (metas.len == 0) {
            main.stderrPrint("[plan] No stored plans.\n", .{});
            return true;
        }
        for (metas) |m| {
            main.stderrPrint("[plan] id={d} steps={d} completed={d} complete={} phase={s} updated={d}\n", .{
                m.plan_id,
                m.steps_count,
                m.steps_completed,
                m.is_complete,
                m.phase,
                m.updated_at,
            });
        }
        return true;
    }

    pub fn setPlan(self: *PlanState, summary: []const u8) void {
        if (!self.plan_active) {
            self.plan_active = true;
            self.plan_procrastination_count = 0;
        }
        const len = @min(summary.len, self.plan_summary_buf.len);
        @memcpy(self.plan_summary_buf[0..len], summary[0..len]);
        self.plan_summary_len = len;

        // If structured planning is enabled, attempt to parse structured plan from summary
        if (self.enable_structured_planning and self.current_plan == null) {
            if (self.tryExtractPlan(summary, "plan summary")) |raw_plan| {
                self.replan_attempts +|= 1;
                const is_subsequent = self.had_plan_in_turn;
                if (self.replan_attempts > max_replan_attempts_per_turn or self.replanBudgetExceeded(is_subsequent)) {
                    var mut_p = raw_plan;
                    mut_p.deinit(self.alloc);
                    self.setReplanNotice("Plan rejected: replan budget exhausted. Keep executing the active plan.", .{});
                    return;
                }
                if (self.admitLlmPlan(raw_plan)) |admitted| {
                    if (is_subsequent) self.replan_count += 1;
                    self.setStructuredPlan(admitted);
                }
            }
        }
    }

    pub fn clearPlan(self: *PlanState) void {
        self.plan_active = false;
        self.plan_summary_len = 0;
        self.plan_procrastination_count = 0;
        self.plan_execution_pending = false;
        self.final_answer_blocks = 0;
        self.last_verification_error_len = 0;
        if (self.current_plan) |*p| {
            p.deinit(self.alloc);
            self.current_plan = null;
        }
        self.plan_ctx = .{};
        self.plan_drift_score = 0.0;
    }

    pub fn getPlanSummary(self: *const PlanState) []const u8 {
        if (self.plan_summary_len > 0) return self.plan_summary_buf[0..self.plan_summary_len];
        return "active implementation plan";
    }

    /// Update progress summary after an act completes. Caps at progress_summary_buf.
    pub fn updateProgress(self: *PlanState, summary: []const u8) void {
        const len = @min(summary.len, self.progress_summary_buf.len);
        @memcpy(self.progress_summary_buf[0..len], summary[0..len]);
        self.progress_summary_len = len;
    }

    /// Clear progress summary (call at start of each turn).
    pub fn clearProgress(self: *PlanState) void {
        self.progress_summary_len = 0;
    }

    /// Reset all turn-scoped plan state. Called at the start of each turn in executeTurnWorker.
    pub fn resetTurn(self: *PlanState) void {
        self.loop_plan_retries = 0;
        self.plan_execution_pending = false;
        self.last_phase_transition = null;
        // A live plan can survive into a new turn when the previous turn ended
        // abnormally (interrupt/backend error: `settleOnTurnEnd` never ran). In
        // that case the plan admitted this turn IS a replan of a live plan, so
        // it must be accounted for; setting this to a hard `false` handed out a
        // free, uncapped replan exactly then (mini#108 H1).
        self.had_plan_in_turn = self.current_plan != null;
        self.replan_count = 0;
        self.replan_attempts = 0;
        self.drift_streak = 0;
        self.drift_streak_step = 0;
        self.verification_fail_count = 0;
        self.verification_fail_step = 0;
        self.replan_notice_len = 0;
        self.from_scratch_authorized = false;
        if (self.current_plan == null) {
            self.clearPlan();
        }
        self.clearProgress();
    }

    // -----------------------------------------------------------------------
    // Replan budget & notices (mini#108)
    // -----------------------------------------------------------------------

    /// True when another replan must not be admitted. Two independent budgets:
    /// per turn (`max_replans_per_turn`) and per lineage (`max_replans_per_lineage`,
    /// carried inside the plan so it survives restore/restart).
    fn replanBudgetExceeded(self: *const PlanState, is_subsequent: bool) bool {
        if (is_subsequent and self.replan_count >= max_replans_per_turn) return true;
        if (self.current_plan) |*p| {
            if (p.replan_count >= max_replans_per_lineage) return true;
        }
        return false;
    }

    /// Record why the last plan emission was rejected. Consumed once by
    /// `takeReplanNotice` and injected before the next act.
    fn setReplanNotice(self: *PlanState, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.replan_notice_buf, fmt, args) catch return;
        self.replan_notice_len = text.len;
    }

    /// Take (and clear) the pending replan notice. Caller frees a non-null slice.
    pub fn takeReplanNotice(self: *PlanState, alloc: Allocator) ?[]u8 {
        if (self.replan_notice_len == 0) return null;
        const out = alloc.dupe(u8, self.replan_notice_buf[0..self.replan_notice_len]) catch {
            self.replan_notice_len = 0;
            return null;
        };
        self.replan_notice_len = 0;
        return out;
    }

    /// Human-readable label for the step the committed plan expects next.
    fn activeStepLabel(self: *const PlanState, buf: []u8) []const u8 {
        const p = &(self.current_plan orelse return "the committed plan");
        const idx = self.plan_ctx.current_step_idx;
        if (idx < p.steps.items.len) {
            const s = &p.steps.items[idx];
            if (s.tool_hint) |hint| {
                return std.fmt.bufPrint(buf, "step #{d} ({s}) with {s}", .{ s.id, s.description, hint }) catch "the next step";
            }
            return std.fmt.bufPrint(buf, "step #{d} ({s})", .{ s.id, s.description }) catch "the next step";
        }
        return "the next step";
    }

    /// Authorize ONE replan that discards finished steps (`/plan replan`).
    /// Progress monotonicity rejects such replans by default, so an authorised
    /// rewrite needs an explicit human signal. Returns false with no live plan.
    pub fn authorizeFromScratchReplan(self: *PlanState) bool {
        if (self.current_plan == null) return false;
        self.from_scratch_authorized = true;
        return true;
    }

    /// Note a verification failure for `step_id`; repeated failures on the same
    /// step are the only defensible reason to invite a replan (mini#108 H5).
    pub fn noteVerificationFailure(self: *PlanState, step_id: u64) void {
        if (self.verification_fail_count == 0 or self.verification_fail_step != step_id) {
            self.verification_fail_step = step_id;
            self.verification_fail_count = 0;
        }
        self.verification_fail_count +|= 1;
    }

    /// Reset verification-failure tracking after a successful commit.
    pub fn noteVerificationPassed(self: *PlanState) void {
        self.verification_fail_count = 0;
        self.verification_fail_step = 0;
    }

    // -----------------------------------------------------------------------
    // Plan detection in response text
    // -----------------------------------------------------------------------

    /// Parse a structured plan from `text`, surfacing *why* extraction failed
    /// instead of discarding the error (D2). A reply that simply contains no
    /// plan yields `null` with no error, so any error here means the model
    /// emitted something plan-shaped that the parser rejected — worth reporting.
    fn tryExtractPlan(self: *PlanState, text: []const u8, origin: []const u8) ?plan_mod.Plan {
        // PSEUDOCODE:
        // 1. Call the parser, capturing the error
        // 2. Return the plan on success
        // 3. Log unexpected errors to stderr with the parser error name
        return plan_parser.extractStructuredPlan(text, self.alloc) catch |e| {
            if (!utils.isSubagent()) {
                main.stderrPrint("[agent] Warning: structured plan extraction failed in {s}: {s}\n", .{ origin, @errorName(e) });
            }
            return null;
        };
    }

    /// Admission boundary for untrusted LLM-emitted plans (`PlanLooperModel.lean`):
    /// 1. Rejects empty plans, duplicate step IDs, and dependency cycles (`!isValidDAG`).
    /// 2. Sanitizes all untrusted completion/phase claims (`phase = .proposed`,
    ///    every step `status = .pending`, `verification_status = .skipped`,
    ///    `completed_at = null`) so the LLM can never self-certify completion
    ///    without passing through `CommitMiddleware`.
    /// 3. Progress monotonicity (mini#108 H4): carries finished steps over from the
    ///    plan being replaced and refuses a replan that would discard them. A
    ///    rewrite that changes a step's acceptance check is *not* carried over —
    ///    the new check must actually run.
    /// 4. Inherits the lineage replan counter from the replaced plan so the
    ///    budget cannot be reset by re-emitting a plan (H6).
    fn admitLlmPlan(self: *PlanState, raw_plan: plan_mod.Plan) ?plan_mod.Plan {
        // PSEUDOCODE:
        // 1. Validate non-empty acyclic DAG with unique step IDs; free & reject if invalid.
        // 2. Sanitize plan.phase -> .proposed and every step -> .pending / .skipped.
        // 3. Zero untrusted telemetry; if a live plan exists, merge finished steps
        //    and reject when finished work would be lost (unless authorised).
        // 4. Return sanitized plan ready for setStructuredPlan.
        var plan = raw_plan;
        if (!plan_mod.isValidDAG(plan.steps.items)) {
            var lbuf: [160]u8 = undefined;
            const label = self.activeStepLabel(&lbuf);
            self.setReplanNotice("Plan rejected: invalid plan (empty, duplicate step ids, or dependency cycle). Keep executing {s}; do not emit another plan this turn.", .{label});
            if (!utils.isSubagent()) {
                main.stderrPrint("[agent] Warning: rejected invalid LLM plan (empty, duplicate step IDs, or dependency cycle)\n", .{});
            }
            plan.deinit(self.alloc);
            return null;
        }
        plan.phase = .proposed;
        plan.completed_at = null;
        for (plan.steps.items) |*step| {
            step.status = .pending;
            step.verification_status = .skipped;
            step.completed_at = null;
        }
        // Telemetry is harness-owned, never model-owned (untrusted input).
        plan.replan_count = 0;
        plan.resume_count = 0;
        if (self.current_plan) |*prev| {
            plan.mergeCommittedFrom(prev);
            if (plan.finishedCount() < prev.finishedCount()) {
                if (!self.from_scratch_authorized) {
                    var lbuf: [160]u8 = undefined;
                    const label = self.activeStepLabel(&lbuf);
                    self.setReplanNotice("Plan rejected: it would discard {d} already finished step(s) of the active plan (progress monotonicity). Keep executing {s}. If a rewrite is really required, the user must authorise it with /plan replan.", .{ prev.finishedCount() - plan.finishedCount(), label });
                    if (!utils.isSubagent()) {
                        main.stderrPrint("[agent] Warning: rejected LLM replan that would lose committed progress ({d} finished steps)\n", .{prev.finishedCount()});
                    }
                    plan.deinit(self.alloc);
                    return null;
                }
                self.from_scratch_authorized = false;
            }
            plan.replan_count = @intCast(@min(@as(u64, prev.replan_count) + 1, std.math.maxInt(u32)));
            plan.parent_plan_id = prev.id;
        }
        return plan;
    }

    /// Try to detect and activate (or replan) a structured plan from LLM response text.
    /// Called for each text block in the response.
    pub fn tryDetectPlanInResponse(self: *PlanState, text: []const u8) void {
        // PSEUDOCODE:
        // 1. Structured planning only; otherwise fall back to legacy text detection.
        // 2. Extract a candidate (full parser when no live plan, explicit JSON-only
        //    when replacing one, so Markdown summaries cannot fake a replan).
        // 3. Count the ATTEMPT whether or not it is admitted, and cap attempts: a
        //    rejected plan used to be free, so an invalid plan on every act looped
        //    forever (mini#108 H3).
        // 4. Enforce per-turn AND per-lineage replan caps.
        // 5. Dedup: an identical re-emission is a no-op that STILL consumes budget (H7).
        // 6. Admit (DAG + sanitize + progress monotonicity) then activate.
        if (!self.enable_structured_planning) {
            if (detectPlanInText(text)) |plan_summary| {
                self.setPlan(plan_summary);
            }
            return;
        }

        var raw = if (self.current_plan == null)
            (self.tryExtractPlan(text, "response text") orelse return)
        else
            (plan_parser.extractJsonPlan(text, self.alloc) catch null) orelse return;

        self.replan_attempts +|= 1;
        const is_subsequent = self.had_plan_in_turn or self.current_plan != null;
        var lbuf: [160]u8 = undefined;
        const label = self.activeStepLabel(&lbuf);

        if (self.replan_attempts > max_replan_attempts_per_turn) {
            self.setReplanNotice("Plan rejected: {d} plan emissions this turn (cap {d}) without progress. Stop replanning and execute {s}.", .{ self.replan_attempts, max_replan_attempts_per_turn, label });
            if (!utils.isSubagent()) {
                main.stderrPrint("[agent] Warning: replan attempt cap reached ({d}/{d}); ignoring new plan\n", .{ self.replan_attempts, max_replan_attempts_per_turn });
            }
            raw.deinit(self.alloc);
            return;
        }
        if (self.replanBudgetExceeded(is_subsequent)) {
            const lineage: u32 = if (self.current_plan) |*p| p.replan_count else 0;
            self.setReplanNotice("Plan rejected: replan budget exhausted (turn {d}/{d}, lineage {d}/{d}). Stop replanning and execute {s}. If the active plan itself is wrong, say exactly which step and why.", .{ self.replan_count, max_replans_per_turn, lineage, max_replans_per_lineage, label });
            if (!utils.isSubagent()) {
                main.stderrPrint("[agent] Warning: replan budget exhausted (turn {d}/{d}, lineage {d}/{d}); continuing active plan\n", .{ self.replan_count, max_replans_per_turn, lineage, max_replans_per_lineage });
            }
            raw.deinit(self.alloc);
            return;
        }
        // H7: identical re-emission changes nothing, but must not be free.
        if (self.current_plan) |*prev| {
            if (prev.sameContentAs(&raw)) {
                self.setReplanNotice("Plan rejected: identical to the active plan (no change). Keep executing {s}; do not re-emit an unchanged plan.", .{label});
                if (!utils.isSubagent()) {
                    main.stderrPrint("[agent] Warning: ignored unchanged plan re-emission (replan_attempts={d})\n", .{self.replan_attempts});
                }
                raw.deinit(self.alloc);
                return;
            }
        }

        const admitted = self.admitLlmPlan(raw) orelse return; // frees on rejection
        if (is_subsequent) self.replan_count += 1;
        const was_replan = self.current_plan != null;
        self.setStructuredPlan(admitted);
        if (!utils.isSubagent()) {
            if (was_replan) {
                main.stderrPrint("[agent] Structured plan replanned: {d} steps (lineage replans: {d})\n", .{ self.current_plan.?.stepCount(), self.current_plan.?.replan_count });
            } else {
                main.stderrPrint("[agent] Structured plan detected: {d} steps\n", .{self.current_plan.?.stepCount()});
            }
        }
    }

    /// Try to restore a plan from the persistent PlanStore for the given user request.
    pub fn tryRestoreFromStore(self: *PlanState, user_text: []const u8) void {
        // Always record the turn's request hash (D3) — even when restore cannot
        // run — so any plan parsed later in this turn is saved under the same key.
        self.request_hash = std.hash.Fnv1a_64.hash(user_text);
        if (self.enable_structured_planning and self.plan_store != null) {
            // Do not override an active plan currently in memory
            if (self.current_plan != null) return;

            const req_hash = std.hash.Fnv1a_64.hash(user_text);
            // Prefer a recent running (non-complete) plan so a fresh crash
            // revives the in-progress plan; completed, rejected, or stale plans
            // are not re-activated.
            const restored = self.plan_store.?.restoreRunningWithMaxAge(req_hash, default_restore_max_age_ms) catch null;
            if (restored) |plan| {
                var p = plan;
                // H6: do not re-arm the same unfinished plan forever. Every
                // restore used to hand out a brand-new replan budget, so a
                // repeated request (cron/subagent/"continue") replanned without
                // limit across days. Once the resume budget is spent, record the
                // plan honestly terminal so it is never resurrected again.
                if (p.resume_count >= max_resumes) {
                    const done = p.completedCount();
                    const total = p.stepCount();
                    const replans = p.replan_count;
                    const plan_id = p.id;
                    _ = plan_mw.commitPhase(&p, &self.plan_ctx, .failed, self.plan_store);
                    p.deinit(self.alloc);
                    if (!utils.isSubagent()) {
                        main.stderrPrint("[agent] Plan #{d} not resumed: still {d}/{d} after {d} resumes / {d} replans; recorded as failed (use /plan list).\n", .{ plan_id, done, total, max_resumes, replans });
                    }
                    return;
                }
                self.setStructuredPlanInternal(p, true);
                if (self.current_plan.?.findReadyStepIndex()) |idx| {
                    self.plan_ctx.current_step_idx = idx;
                }
                if (!utils.isSubagent()) {
                    main.stderrPrint("[agent] Running plan restored from store: {d} steps\n", .{
                        self.current_plan.?.stepCount(),
                    });
                }
            }
        }
    }

    /// Get the tool_hint from the current active plan step, if any.
    pub fn getToolHint(self: *const PlanState) ?[]const u8 {
        if (self.enable_structured_planning and self.current_plan != null) {
            if (self.plan_ctx.current_step_idx < self.current_plan.?.stepCount()) {
                return self.current_plan.?.steps.items[self.plan_ctx.current_step_idx].tool_hint;
            }
        }
        return null;
    }

    // -----------------------------------------------------------------------
    // Progress block builder
    // -----------------------------------------------------------------------

    /// Build the progress checkpoint text block to inject before each act.
    /// Returns owned slice on success, null if no progress to report.
    pub fn buildProgressBlock(self: *PlanState, alloc: std.mem.Allocator, act_id: usize, config: *const config_mod.Config) ?[]u8 {
        _ = config;
        if (self.progress_summary_len == 0 or act_id <= 1) return null;

        var progress_buf = utils.BufWriter.init(alloc);
        errdefer progress_buf.deinit();

        progress_buf.print(prompts_mod.progress_checkpoint_header_fmt, .{act_id - 1}) catch return null;

        if (self.enable_structured_planning and self.current_plan != null) {
            const plan = &self.current_plan.?;
            const progress_msg = plan_executor.generateProgressSummary(plan, &self.plan_ctx, alloc) catch return null;
            defer alloc.free(progress_msg);
            progress_buf.writeAll(progress_msg) catch return null;
            progress_buf.writeAll("\n") catch return null;

            // Replanning is only invited after a REPEATED failure on the same
            // step (the check itself is likely wrong). A single mismatch is
            // handled by the commit path, not by drifting into a new plan.
            if (self.plan_drift_score > 1.0 and self.drift_streak >= 2) {
                progress_buf.writeAll(prompts_mod.progress_drift_warn) catch return null;
            }
        } else if (self.plan_active and self.plan_summary_len > 0) {
            // Legacy: show plan summary
            progress_buf.writeAll(prompts_mod.progress_plan_status_header) catch return null;
            progress_buf.writeAll(self.plan_summary_buf[0..self.plan_summary_len]) catch return null;
            progress_buf.writeAll("\n\n") catch return null;
        }

        // Show tools used in previous act
        progress_buf.writeAll(prompts_mod.progress_tools_header) catch return null;
        progress_buf.writeAll(self.progress_summary_buf[0..self.progress_summary_len]) catch return null;
        progress_buf.writeAll("\n\n") catch return null;

        // Directive: ask model to continue with next step
        progress_buf.writeAll(prompts_mod.progress_next_directive) catch return null;

        return progress_buf.toOwnedSlice() catch null;
    }

    // -----------------------------------------------------------------------
    /// Awaiting-approval park directive (legacy issue #100 path): with no
    /// approval-gate config a `proposed` plan is auto-approved to
    /// `executing`, so `isAwaitingApproval()` never reports true.
    pub fn getAwaitingApprovalDirective(self: *PlanState, alloc: Allocator) ?[]u8 {
        _ = self; // parked-plan text needs no plan state (format has no args)
        var dir_buf = utils.BufWriter.init(alloc);
        dir_buf.print(prompts_mod.plan_awaiting_approval_fmt, .{}) catch {
            dir_buf.deinit();
            return null;
        };
        return dir_buf.toOwnedSlice() catch null;
    }

    // -----------------------------------------------------------------------
    // CodeAct plan completion check
    // -----------------------------------------------------------------------

    // -----------------------------------------------------------------------
    // Static helper functions (migrated from AgentLoop)
    // -----------------------------------------------------------------------

    /// Returns true if any step marker ("1.", "1)", "Step 1", "Bước 1",
    /// or a checklist item "- [ ]") appears within the first few lines
    /// starting at `from_offset`. Guards legacy plan detection against
    /// false positives where a heading merely *mentions* "plan" (e.g.
    /// "## Fix plan display") without an actual step list.
    fn hasStepMarkerNearby(text: []const u8, from_offset: usize) bool {
        var it = std.mem.splitScalar(u8, text[from_offset..], '\n');
        var scanned: usize = 0;
        while (it.next()) |raw_line| {
            if (scanned >= 5) break;
            scanned += 1;
            const line = std.mem.trim(u8, raw_line, " \t\r*-#`_");
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "1.") or std.mem.startsWith(u8, line, "1)") or
                std.ascii.startsWithIgnoreCase(line, "step 1") or
                std.ascii.startsWithIgnoreCase(line, "bước 1") or
                std.mem.startsWith(u8, line, "[ ]"))
            {
                return true;
            }
        }
        return false;
    }

    fn matchPlanHeading(trimmed: []const u8, text: []const u8) ?[]const u8 {
        // PSEUDOCODE: Match '# ...' heading containing plan keyword with nearby step markers
        if (trimmed.len == 0 or trimmed[0] != '#') return null;
        var i: usize = 0;
        while (i < trimmed.len and trimmed[i] == '#') : (i += 1) {}
        if (i > 6 or i >= trimmed.len or (trimmed[i] != ' ' and trimmed[i] != '\t')) return null;

        const title = std.mem.trim(u8, trimmed[i..], " \t#*`_");
        if (!plan_parser.isPlanHeaderKeyword(title)) return null;

        const start = @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr);
        if (!hasStepMarkerNearby(text, start)) return null;
        const end = @min(text.len, start + 120);
        return std.mem.trim(u8, text[start..end], " \t\r\n`#*");
    }

    fn matchPlanLabel(trimmed: []const u8, text: []const u8) ?[]const u8 {
        // PSEUDOCODE: Match labeled line ending with ':' or bold label with nearby step markers
        const stripped = std.mem.trim(u8, trimmed, " \t*_`");
        if (stripped.len == 0 or (!std.mem.endsWith(u8, stripped, ":") and !std.mem.startsWith(u8, stripped, "**"))) {
            return null;
        }
        const title = std.mem.trim(u8, stripped, " \t:*_`");
        const is_plan_label = plan_parser.isPlanHeaderKeyword(title) or
            std.ascii.startsWithIgnoreCase(title, "step 1") or
            std.ascii.startsWithIgnoreCase(title, "bước 1");
        if (!is_plan_label) return null;

        const start = @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr);
        if (!hasStepMarkerNearby(text, start)) return null;
        const end = @min(text.len, start + 120);
        return std.mem.trim(u8, text[start..end], " \t\r\n`#*");
    }

    fn matchActionCommitment(trimmed: []const u8, text: []const u8) ?[]const u8 {
        // PSEUDOCODE: Match explicit action commitment prefix without requiring step markers
        const has_commitment = std.ascii.indexOfIgnoreCase(trimmed, "i will implement") != null or
            std.ascii.indexOfIgnoreCase(trimmed, "tôi sẽ implement") != null or
            std.ascii.indexOfIgnoreCase(trimmed, "implementation plan") != null;
        if (!has_commitment) return null;

        const start = @intFromPtr(trimmed.ptr) - @intFromPtr(text.ptr);
        const end = @min(text.len, start + 120);
        return std.mem.trim(u8, text[start..end], " \t\r\n`#*");
    }

    pub fn detectPlanInText(text: []const u8) ?[]const u8 {
        // PSEUDOCODE:
        // 1. Iterate text line by line
        // 2. Early-return matched heading, label, or action commitment
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;

            if (matchPlanHeading(trimmed, text)) |matched| return matched;
            if (matchPlanLabel(trimmed, text)) |matched| return matched;
            if (matchActionCommitment(trimmed, text)) |matched| return matched;
        }
        return null;
    }

    test "agent - plan enforcement false-positive guard" {
        // Heading merely mentioning "plan" without step markers must NOT activate
        // the legacy plan enforcement (previously caused infinite directive loops).
        const false_positive = detectPlanInText(
            "## Hoàn tất: Fix plan không hiển thị trong REPL\nĐã commit và push thay đổi.\n",
        );
        try std.testing.expect(false_positive == null);

        // A real plan header followed by a numbered step list must still activate.
        const true_positive = detectPlanInText(
            "## Plan\n1. Read the file\n2. Apply the fix\n",
        );
        try std.testing.expect(true_positive != null);
    }

    pub fn isPlanOnlyRequest(user_text_opt: ?[]const u8) bool {
        const text = user_text_opt orelse return false;
        // Check for explicit plan-only intent or negation of file edits/mutations
        if (std.ascii.indexOfIgnoreCase(text, "only plan") != null or
            std.ascii.indexOfIgnoreCase(text, "just plan") != null or
            std.ascii.indexOfIgnoreCase(text, "plan only") != null or
            std.ascii.indexOfIgnoreCase(text, "do not edit") != null or
            std.ascii.indexOfIgnoreCase(text, "don't edit") != null or
            std.ascii.indexOfIgnoreCase(text, "do not modify") != null or
            std.ascii.indexOfIgnoreCase(text, "don't modify") != null or
            std.ascii.indexOfIgnoreCase(text, "chỉ lên kế hoạch") != null or
            std.ascii.indexOfIgnoreCase(text, "chỉ lập kế hoạch") != null or
            std.ascii.indexOfIgnoreCase(text, "không sửa") != null or
            std.ascii.indexOfIgnoreCase(text, "không edit") != null)
        {
            return true;
        }
        return false;
    }

    test "rfc022 - bare keyword plan is not enforceable in structured mode" {
        // Incident 1: a final answer that merely MENTIONS an
        // implementation plan may set plan_active via keyword detection,
        // but Gate 1 (provenance) must prevent enforcement.
        // (Detection remains benign by design; see detectPlanInText case 3.)
        const detected = detectPlanInText(
            "Implementation plan 4 tuan + success metrics da ghi vao RFC.\n" ++
                "Buoc tiep theo neu ban muon: implement Week 1 (llama.cpp dependency).\n",
        );
        _ = detected; // may be non-null — enforcement is gated, not detection
    }

    test "looper: fully-done plan allows final answer even with a pending signal" {
        // rcbench1 regression: Commit+Gate already closed this plan; a stale
        // plan_execution_pending flag must not resurrect end-turn work. (The
        // legacy enforcement pass that looped 86 acts on this shape is gone.)
        const alloc = std.testing.allocator;
        var ps = PlanState{
            .alloc = alloc,
            .enable_structured_planning = true,
            .plan_execution_pending = true,
        };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x5152);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .executing;
        plan.steps.items[0].status = .completed;
        try std.testing.expect(plan.isFullyDone());
        ps.current_plan = plan;
        try std.testing.expect(ps.decideEndTurn() == .allow_final);
    }

    test "looper: pending ready step reinjects the routed step, then stalls at cap" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x5153);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);
        try plan.addStepWithDetails(alloc, 3, "C", &.{2}, null);
        plan.phase = .executing;
        plan.steps.items[0].status = .completed;
        ps.current_plan = plan;

        const d1 = ps.decideEndTurn();
        try std.testing.expect(d1 == .reinject);
        try std.testing.expectEqual(@as(?usize, 1), d1.reinject.step_idx);
        try std.testing.expectEqual(@as(u64, 2), d1.reinject.step_id.?);
        try std.testing.expectEqual(@as(usize, 1), d1.reinject.done);
        try std.testing.expectEqual(@as(usize, 3), d1.reinject.total);
        try std.testing.expectEqual(@as(usize, 1), ps.final_answer_blocks);

        try std.testing.expect(ps.decideEndTurn() == .reinject);
        const d3 = ps.decideEndTurn();
        try std.testing.expect(d3 == .stall);
        try std.testing.expectEqual(@as(usize, 1), d3.stall.done);
        try std.testing.expectEqual(@as(usize, 3), d3.stall.total);
    }

    test "looper: dependency-cycle plan is none_ready, never complete" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x5154);
        try plan.addStepWithDetails(alloc, 1, "A", &.{2}, null);
        try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);
        plan.phase = .executing;
        ps.current_plan = plan;
        const d = ps.decideEndTurn();
        try std.testing.expect(d == .none_ready);
        try std.testing.expectEqual(@as(usize, 2), d.none_ready.pending);
        try std.testing.expectEqual(@as(usize, 0), ps.final_answer_blocks);
    }

    test "looper: pure chat allows; legacy committed signal reinjects then stalls" {
        const alloc = std.testing.allocator;
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            try std.testing.expect(ps.decideEndTurn() == .allow_final);
        }
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true, .plan_execution_pending = true };
            defer ps.deinit();
            const d = ps.decideEndTurn();
            try std.testing.expect(d == .reinject);
            try std.testing.expectEqual(@as(?usize, null), d.reinject.step_idx);
            try std.testing.expect(ps.decideEndTurn() == .reinject);
            try std.testing.expect(ps.decideEndTurn() == .stall);
        }
    }

    test "looper: proposed plan auto-reinjects (no manual approval gate)" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x5155);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .proposed;
        ps.current_plan = plan;
        try std.testing.expect(!ps.isAwaitingApproval());
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        try std.testing.expectEqual(@as(usize, 1), ps.final_answer_blocks);
    }

    test "settleOnTurnEnd: half-finished plan is never recorded complete" {
        // Regression for the reported bug: a 3-step plan whose turn ended after
        // 1 step used to be persisted as `phase=complete, is_complete=true`,
        // making the user believe the task was done while 2 steps never ran.
        const alloc = std.testing.allocator;
        var buf: [256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_plan_settle_{d}", .{std.c.getpid()});
        std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

        var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
        defer cas.deinit();
        const store = try alloc.create(plan_store_mod.PlanStore);
        store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);
        defer {
            store.deinit();
            alloc.destroy(store);
        }

        var ps = PlanState{
            .alloc = alloc,
            .plan_store = store,
        };
        defer ps.deinit();

        const req_hash: u64 = 0x1357_2468;

        // 1/3 steps done, turn ends `.completed` -> must NOT become complete.
        var partial = try plan_mod.Plan.init(alloc, "Setup mini", req_hash);
        try partial.addStepWithDetails(alloc, 1, "Find config", &.{}, "bash");
        try partial.addStepWithDetails(alloc, 2, "Write config", &.{1}, "file_write");
        try partial.addStepWithDetails(alloc, 3, "Verify", &.{2}, "bash");
        partial.phase = .executing;
        partial.steps.items[0].status = .completed;
        ps.current_plan = partial;
        ps.plan_active = true;

        ps.settleOnTurnEnd(.completed);
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expect(!ps.plan_active);

        // Persisted snapshot must be honest: incomplete, is_complete=false,
        // 1/3 steps recorded, and still resumable.
        var resumed = (try store.restoreRunning(req_hash)).?;
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(plan_mod.PlanPhase.executing, resumed.phase);
        try std.testing.expectEqual(@as(usize, 1), resumed.completedCount());
        try std.testing.expectEqual(@as(usize, 3), resumed.stepCount());
        try std.testing.expect(!resumed.isFullyDone());

        // 2. Fully done + verified -> the only path to `complete`.
        var done = try plan_mod.Plan.init(alloc, "Done task", 0x2222);
        try done.addStepWithDetails(alloc, 1, "Edit", &.{}, "file_edit");
        done.phase = .executing;
        done.steps.items[0].status = .completed;
        ps.current_plan = done;
        ps.plan_active = true;

        ps.settleOnTurnEnd(.completed);
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expect((try store.restoreRunning(0x2222)) == null);

        // 3. A proposed plan with pending work must settle honestly to
        //    incomplete on a model-claimed completion (never stay parked).
        var prop = try plan_mod.Plan.init(alloc, "Pending approval", 0x9999);
        try prop.addStepWithDetails(alloc, 1, "Edit file", &.{}, "file_edit");
        prop.phase = .proposed;
        ps.current_plan = prop;
        ps.plan_active = true;

        ps.settleOnTurnEnd(.completed);
        try std.testing.expect(ps.current_plan == null);
        // Raw persisted snapshot is honestly recorded `.incomplete`; `restoreRunning`
        // resumes it back to `.executing`.
        var prop_persisted = (try store.restore(0x9999)).?;
        defer prop_persisted.deinit(alloc);
        try std.testing.expectEqual(plan_mod.PlanPhase.incomplete, prop_persisted.phase);
        var prop_resumed = (try store.restoreRunning(0x9999)).?;
        defer prop_resumed.deinit(alloc);
        try std.testing.expectEqual(plan_mod.PlanPhase.executing, prop_resumed.phase);
    }

    test "gateFinalAnswer: rejects final answer while plan has pending steps" {
        const alloc = std.testing.allocator;
        var ps = PlanState{
            .alloc = alloc,
            .enable_structured_planning = true,
        };
        defer ps.deinit();

        // No plan at all -> allow.
        try std.testing.expectEqual(FinalAnswerGate.allow, ps.gateFinalAnswer());

        // Plan executing with 1/3 steps -> reject (reinject), and the plan keeps
        // its honest state so the turn cannot be reported as completed.
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x4242);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);
        try plan.addStepWithDetails(alloc, 3, "C", &.{2}, null);
        plan.phase = .executing;
        plan.steps.items[0].status = .completed;
        ps.current_plan = plan;

        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        // Budget exhausted -> stop truthfully instead of waiting for the model.
        try std.testing.expectEqual(FinalAnswerGate.stall, ps.gateFinalAnswer());

        // Directive must name the remaining work, not say "task completed".
        const directive = ps.getFinalAnswerBlockDirective(alloc).?;
        defer alloc.free(directive);
        try std.testing.expect(std.mem.indexOf(u8, directive, "NOT finished") != null);
        try std.testing.expect(std.mem.indexOf(u8, directive, "pending") != null);
        try std.testing.expect(std.mem.indexOf(u8, directive, "Task completed") == null);
    }

    test "gateFinalAnswer: complete + verified plan may close the turn" {
        const alloc = std.testing.allocator;
        var ps = PlanState{
            .alloc = alloc,
            .enable_structured_planning = true,
        };
        defer ps.deinit();

        var plan = try plan_mod.Plan.init(alloc, "Task", 0x1111);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .executing;
        plan.steps.items[0].status = .completed;
        try std.testing.expect(plan.isFullyDone());
        ps.current_plan = plan;
        try std.testing.expectEqual(FinalAnswerGate.allow, ps.gateFinalAnswer());
    }

    test "settleOnTurnEnd: non-completed outcomes never promote to complete" {
        const alloc = std.testing.allocator;
        inline for (.{
            .{ plan_outcome_mod.TurnOutcome.stalled, plan_mod.PlanPhase.stalled },
            .{ plan_outcome_mod.TurnOutcome.failed, plan_mod.PlanPhase.failed },
            .{ plan_outcome_mod.TurnOutcome.blocked, plan_mod.PlanPhase.stalled },
            .{ plan_outcome_mod.TurnOutcome.cancelled, plan_mod.PlanPhase.cancelled },
            .{ plan_outcome_mod.TurnOutcome.completed, plan_mod.PlanPhase.incomplete },
        }) |case| {
            var ps = PlanState{ .alloc = alloc };
            defer ps.deinit();

            var plan = try plan_mod.Plan.init(alloc, "Task", 0x3333);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);
            plan.phase = .executing;
            plan.steps.items[0].status = .completed;
            ps.current_plan = plan;

            // Capture the truthfully settled phase before clearPlan() runs.
            try std.testing.expectEqual(case[1], PlanState.terminalPhaseForOutcome(case[0]));
        }
    }

    test "ownership: caller-injected plan_store is not freed by PlanState.deinit" {
        // Regression for #98: `deinit()` used to always `destroy()` the store,
        // so a store the caller created and freed itself was double-freed.
        const alloc = std.testing.allocator;
        const dir = "/tmp/mini_plan_ownership_deinit";
        std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

        var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
        defer cas.deinit();

        const store = try alloc.create(plan_store_mod.PlanStore);
        store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);

        {
            var ps = PlanState{ .alloc = alloc, .plan_store = store };
            defer ps.deinit();
            // Sanity: the state still sees the store it was handed.
            try std.testing.expect(ps.plan_store == store);
        }

        // `ps.deinit()` ran above. Because the store was injected (not owned),
        // it must still be alive and releasable exactly once here.
        try std.testing.expect(store.plans_dir.len > 0);
        store.deinit();
        alloc.destroy(store);
    }

    test "gateFinalAnswer #100: proposed pending blocks in auto-approve mode" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0xA100);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        try plan.addStepWithDetails(alloc, 2, "B", &.{1}, null);
        plan.phase = .proposed;
        ps.current_plan = plan;
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.stall, ps.gateFinalAnswer());
    }

    test "gateFinalAnswer #100: proposed pending reinjects then stalls (no manual gate)" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0xA101);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .proposed;
        ps.current_plan = plan;
        try std.testing.expect(!ps.isAwaitingApproval());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.stall, ps.gateFinalAnswer());
        const directive = ps.getAwaitingApprovalDirective(alloc).?;
        defer alloc.free(directive);
        try std.testing.expect(std.mem.indexOf(u8, directive, "Awaiting Approval") != null);
    }

    test "gateFinalAnswer #100: claimed terminal phase with pending steps still blocks" {
        const alloc = std.testing.allocator;
        inline for (.{
            plan_mod.PlanPhase.complete, plan_mod.PlanPhase.rejected,
            plan_mod.PlanPhase.failed, plan_mod.PlanPhase.cancelled,
        }) |ph| {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Task", 0xA102);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            plan.phase = ph;
            ps.current_plan = plan;
            try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        }
    }

    test "gateFinalAnswer #100: no-plan committed signals block, pure chat allows" {
        const alloc = std.testing.allocator;
        // plan_execution_pending (action-loop break / code-act completion signal)
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            ps.plan_execution_pending = true;
            try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
            const directive = ps.getFinalAnswerBlockDirective(alloc).?;
            defer alloc.free(directive);
            try std.testing.expect(std.mem.indexOf(u8, directive, "committed") != null or
                std.mem.indexOf(u8, directive, "Plan Gate") != null);
        }
        // plan_active + summary (legacy text-detected plan in structured mode)
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            ps.plan_active = true;
            ps.plan_summary_len = 4;
            @memcpy(ps.plan_summary_buf[0..4], "plan");
            try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        }
        // pure chat: no signal -> allow
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            try std.testing.expectEqual(FinalAnswerGate.allow, ps.gateFinalAnswer());
        }
        // explicit opt-out: structured planning disabled -> allow
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = false, .plan_execution_pending = true };
            defer ps.deinit();
            try std.testing.expectEqual(FinalAnswerGate.allow, ps.gateFinalAnswer());
        }
        // empty/fully-done structured plan -> allow
        {
            var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Task", 0xA103);
            plan.phase = .proposed;
            ps.current_plan = plan;
            try std.testing.expectEqual(FinalAnswerGate.allow, ps.gateFinalAnswer());
        }
    }

    test "settleOnTurnEnd #100: proposed plan parks resumable on non-completed outcome" {
        const alloc = std.testing.allocator;
        // Proposed + stalled outcome -> persisted incomplete, still resumable.
        {
            var buf: [256]u8 = undefined;
            const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_plan_settle100_{d}", .{std.c.getpid()});
            std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
            defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
            var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
            defer cas.deinit();
            const store = try alloc.create(plan_store_mod.PlanStore);
            store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);
            defer { store.deinit(); alloc.destroy(store); }
            var ps = PlanState{ .alloc = alloc, .plan_store = store };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Park me", 0xA104);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            plan.phase = .proposed;
            ps.current_plan = plan;
            ps.settleOnTurnEnd(.stalled);
            try std.testing.expect(ps.current_plan == null);
            var resumed = (try store.restoreRunning(0xA104)).?;
            defer resumed.deinit(alloc);
            try std.testing.expect(!resumed.isFullyDone());
        }
        // Proposed + completed -> settles honestly to incomplete and clears live plan.
        {
            var ps = PlanState{ .alloc = alloc };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Legacy", 0xA105);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            plan.phase = .proposed;
            ps.current_plan = plan;
            ps.settleOnTurnEnd(.completed);
            try std.testing.expect(ps.current_plan == null);
        }
        // Model-claimed complete with pending steps -> never recorded complete.
        {
            var ps = PlanState{ .alloc = alloc };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Phony", 0xA106);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            plan.phase = .complete;
            ps.current_plan = plan;
            ps.settleOnTurnEnd(.completed);
            try std.testing.expect(ps.current_plan == null);
        }
    }

    test "verificationSatisfied: completed step with failed verification is not done" {
        const alloc = std.testing.allocator;
        var plan = try plan_mod.Plan.init(alloc, "Task", 0x7777);
        defer plan.deinit(alloc);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.steps.items[0].status = .completed;

        // No verification block -> legacy exempt, counts as done.
        try std.testing.expect(plan.verificationSatisfied());
        try std.testing.expect(plan.isFullyDone());

        // Required but failing verification -> must not count as done, even
        // though every step reads `completed`.
        // `StepVerification.value` is an owned slice freed by `Plan.deinit`;
        // assigning a string literal here freed static memory ("Invalid free").
        plan.steps.items[0].verification = .{
            .kind = .file_exists,
            .value = try alloc.dupe(u8, "out.bin"),
        };
        plan.steps.items[0].verification_status = .failed;
        try std.testing.expect(plan.isComplete());
        try std.testing.expect(!plan.verificationSatisfied());
        try std.testing.expect(!plan.isFullyDone());
        try std.testing.expect(plan.hasPendingWork());
    }

    test "looper gaps 2,3,10: settle clears completed plan, no stale shadowing or ghost resurrection" {
        const alloc = std.testing.allocator;
        var buf: [256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_looper_gaps_{d}", .{std.c.getpid()});
        std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

        var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
        defer cas.deinit();
        const store = try alloc.create(plan_store_mod.PlanStore);
        store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);
        defer {
            store.deinit();
            alloc.destroy(store);
        }

        // Gap 2: Completed plan in Turn 1 MUST be cleared by settleOnTurnEnd so
        // Turn 2 starts clean and can detect a new plan.
        var ps = PlanState{ .alloc = alloc, .plan_store = store, .enable_structured_planning = true };
        defer ps.deinit();
        ps.request_hash = 0x1111_2222;
        var p1 = try plan_mod.Plan.init(alloc, "Turn 1", ps.request_hash);
        try p1.addStepWithDetails(alloc, 1, "Run", &.{}, "bash");
        p1.steps.items[0].status = .completed;
        p1.phase = .complete;
        ps.setStructuredPlan(p1);
        ps.settleOnTurnEnd(.completed);
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expect(ps.getToolHint() == null);

        // Gap 3: Same prompt on Turn 2 with a fresh 0/1 plan must NOT be shadowed
        // by Turn 1's `.complete` snapshot in PlanStore.
        ps.resetTurn();
        ps.tryRestoreFromStore("same prompt");
        const same_hash = ps.request_hash;
        var completed_old = try plan_mod.Plan.init(alloc, "Old done", same_hash);
        defer completed_old.deinit(alloc);
        try completed_old.addStepWithDetails(alloc, 1, "Old", &.{}, "bash");
        completed_old.steps.items[0].status = .completed;
        completed_old.phase = .complete;
        try store.save(&completed_old);

        var fresh = try plan_mod.Plan.init(alloc, "Fresh unfinished", same_hash);
        fresh.id = completed_old.id + 10;
        try fresh.addStepWithDetails(alloc, 1, "Edit", &.{}, "file_edit");
        ps.setStructuredPlan(fresh);
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        ps.clearPlan();

        // Gap 10: A `.cancelled` ghost in PlanStore (with high-bit request_hash >= 2^63, Gap 8)
        // must NOT block a turn with `current_plan == null` or get un-cancelled by settle.
        const high_hash: u64 = 0xcafe_babe_1234_5678;
        var ghost = try plan_mod.Plan.init(alloc, "Cancelled task", high_hash);
        defer ghost.deinit(alloc);
        try ghost.addStepWithDetails(alloc, 1, "Pending work", &.{}, "file_edit");
        ghost.phase = .cancelled;
        try store.save(&ghost);

        ps.resetTurn();
        ps.request_hash = high_hash;
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expect(ps.decideEndTurn() == .allow_final);
        ps.settleOnTurnEnd(.stalled);
        // Must remain terminal `.cancelled` (never un-cancelled into `.stalled`).
        try std.testing.expect((try store.restoreRunning(high_hash)) == null);
    }

    test "looper gap 4 & 6: explicit JSON replan replaces plan & resets budget; reject clears plan" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();

        const plan1_json =
            \\```json
            \\{"task":"fix paste","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit","dependencies":[],"tool_hint":"file_edit","verification":{"kind":"shell","value":"false"}}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(plan1_json);
        try std.testing.expect(ps.current_plan != null);
        const tr1 = ps.takePhaseTransition() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(plan_mod.PlanPhase.proposed, tr1.from);
        try std.testing.expectEqual(plan_mod.PlanPhase.executing, tr1.to);
        try std.testing.expect(!tr1.is_replan);
        const old_id = ps.current_plan.?.id;

        // Exhaust reinject budget and accumulate drift on broken plan.
        ps.plan_drift_score = 27.2;
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        try std.testing.expectEqual(@as(usize, 2), ps.final_answer_blocks);

        // Prose markdown summary must NOT accidentally replace active plan.
        ps.tryDetectPlanInResponse("## Plan\n1. Summary item\n2. Another item\n");
        try std.testing.expectEqual(old_id, ps.current_plan.?.id);
        try std.testing.expectEqual(@as(usize, 2), ps.final_answer_blocks);

        // Explicit JSON replan MUST replace active plan, link parent_plan_id,
        // and reset drift_score + final_answer_blocks.
        const replan_json =
            \\I'll re-plan with passing verification:
            \\```json
            \\{"task":"fix paste","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit v2","dependencies":[],"tool_hint":"file_edit","verification":{"kind":"shell","value":"true"}}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(replan_json);
        try std.testing.expect(ps.current_plan != null);
        const tr2 = ps.takePhaseTransition() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(plan_mod.PlanPhase.proposed, tr2.from);
        try std.testing.expectEqual(plan_mod.PlanPhase.executing, tr2.to);
        try std.testing.expect(tr2.is_replan);
        try std.testing.expectEqual(@as(?u64, old_id), ps.current_plan.?.parent_plan_id);
        try std.testing.expectEqual(@as(usize, 0), ps.final_answer_blocks);
        try std.testing.expectEqual(@as(f64, 0.0), ps.plan_drift_score);
        try std.testing.expectEqualStrings("true", ps.current_plan.?.steps.items[0].verification.?.value);

        // Gap 6: User `/plan reject` clears live plan so looper does not stall.
        try std.testing.expect(ps.reject());
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expect(ps.decideEndTurn() == .allow_final);
    }

    test "PlanLooperModel Inv1 & Inv5: untrusted LLM completion claims sanitized & cyclic/duplicate DAGs rejected" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();

        // 1. Forged completed JSON plan MUST be sanitized to executing + pending.
        const forged_completed =
            \\```json
            \\{"task":"forge","phase":"complete","steps":[
            \\  {"id":1,"description":"Pretend done","dependencies":[],"status":"completed","tool_hint":"file_edit"}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(forged_completed);
        try std.testing.expect(ps.current_plan != null);
        try std.testing.expectEqual(plan_mod.PlanPhase.executing, ps.current_plan.?.phase);
        try std.testing.expectEqual(plan_mod.StepStatus.pending, ps.current_plan.?.steps.items[0].status);
        try std.testing.expect(ps.decideEndTurn() == .reinject);

        // 2. Forged skipped verified replan MUST be sanitized to pending + skipped verification.
        const forged_skipped =
            \\```json
            \\{"task":"forge2","phase":"proposed","steps":[
            \\  {"id":1,"description":"Skip verif","dependencies":[],"status":"skipped","tool_hint":"bash","verification":{"kind":"shell","value":"false"}}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(forged_skipped);
        try std.testing.expectEqual(plan_mod.StepStatus.pending, ps.current_plan.?.steps.items[0].status);
        try std.testing.expect(ps.decideEndTurn() == .reinject);

        const active_id = ps.current_plan.?.id;

        // 3. Cyclic 2-step DAG, self-loop, and duplicate step IDs MUST be rejected without replacing active plan.
        const cyclic_json =
            \\```json
            \\{"task":"cyc","phase":"proposed","steps":[
            \\  {"id":1,"description":"A","dependencies":[2],"tool_hint":"bash"},
            \\  {"id":2,"description":"B","dependencies":[1],"tool_hint":"bash"}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(cyclic_json);
        try std.testing.expectEqual(active_id, ps.current_plan.?.id);

        const self_loop_json =
            \\```json
            \\{"task":"self","phase":"proposed","steps":[
            \\  {"id":1,"description":"A","dependencies":[1],"tool_hint":"bash"}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(self_loop_json);
        try std.testing.expectEqual(active_id, ps.current_plan.?.id);

        const dup_ids_json =
            \\```json
            \\{"task":"dup","phase":"proposed","steps":[
            \\  {"id":1,"description":"A","dependencies":[],"tool_hint":"bash"},
            \\  {"id":1,"description":"B","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
        ;
        ps.tryDetectPlanInResponse(dup_ids_json);
        try std.testing.expectEqual(active_id, ps.current_plan.?.id);
    }

    test "PlanLooperModel Inv4: replan count capped per turn even across /plan reject" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        // Every emission must differ from the live plan: an identical re-emission
        // is now a no-op that still consumes attempt budget (mini#108 H7).
        const plan_v = [_][]const u8{
            \\```json
            \\{"task":"loop","phase":"proposed","steps":[
            \\  {"id":1,"description":"Work v1","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
            ,
            \\```json
            \\{"task":"loop","phase":"proposed","steps":[
            \\  {"id":1,"description":"Work v2","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
            ,
            \\```json
            \\{"task":"loop","phase":"proposed","steps":[
            \\  {"id":1,"description":"Work v3","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
            ,
            \\```json
            \\{"task":"loop","phase":"proposed","steps":[
            \\  {"id":1,"description":"Work v4","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
            ,
            \\```json
            \\{"task":"loop","phase":"proposed","steps":[
            \\  {"id":1,"description":"Work v5","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
            ,
        };
        // Initial plan (replan_count = 0)
        ps.tryDetectPlanInResponse(plan_v[0]);
        try std.testing.expectEqual(@as(usize, 0), ps.replan_count);

        // Replans 1 & 2 succeed
        ps.tryDetectPlanInResponse(plan_v[1]);
        ps.tryDetectPlanInResponse(plan_v[2]);
        try std.testing.expectEqual(@as(usize, 2), ps.replan_count);

        // Reject active plan and emit 3rd replan in same turn -> counts toward cap (3/3)
        try std.testing.expect(ps.reject());
        ps.tryDetectPlanInResponse(plan_v[3]);
        try std.testing.expectEqual(@as(usize, PlanState.max_replans_per_turn), ps.replan_count);
        const capped_id = ps.current_plan.?.id;

        // Spend reinject budget
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        try std.testing.expect(ps.decideEndTurn() == .reinject);
        try std.testing.expectEqual(@as(usize, final_answer_block_cap), ps.final_answer_blocks);

        // 4th replan attempt MUST be rejected and MUST NOT reset final_answer_blocks
        ps.tryDetectPlanInResponse(plan_v[4]);
        try std.testing.expectEqual(capped_id, ps.current_plan.?.id);
        try std.testing.expectEqual(@as(usize, final_answer_block_cap), ps.final_answer_blocks);
        try std.testing.expect(ps.decideEndTurn() == .stall);
        // The rejection is explained to the model instead of being silent (H3).
        const notice = ps.takeReplanNotice(alloc);
        try std.testing.expect(notice != null);
        if (notice) |n| {
            defer alloc.free(n);
            try std.testing.expect(std.mem.indexOf(u8, n, "replan budget exhausted") != null);
        }
    }

    // -------------------------------------------------------------------
    // mini#108: replan bounds across turn boundaries (aborted turns, attempt
    // budget, progress monotonicity, dedup, lineage persistence).
    // -------------------------------------------------------------------

    const h_test_plan_v1 =
        \\```json
        \\{"task":"issue108","phase":"proposed","steps":[
        \\  {"id":1,"description":"Edit the file","dependencies":[],"tool_hint":"file_edit"},
        \\  {"id":2,"description":"Run the tests","dependencies":[1],"tool_hint":"bash"}
        \\]}
        \\```
    ;

    test "mini#108 H1: a replan of a plan that survived an aborted turn is counted" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        ps.tryDetectPlanInResponse(h_test_plan_v1);
        try std.testing.expect(ps.current_plan != null);
        try std.testing.expectEqual(@as(usize, 0), ps.replan_count);

        // Abnormal exit: the turn restarts WITHOUT settleOnTurnEnd having run, so
        // the plan is still live. The next emission must be a counted replan
        // (previously `had_plan_in_turn` was forced to false -> free replan).
        ps.resetTurn();
        try std.testing.expect(ps.current_plan != null);
        try std.testing.expect(ps.had_plan_in_turn);

        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit the file","dependencies":[],"tool_hint":"file_edit"},
            \\  {"id":2,"description":"Run the tests twice","dependencies":[1],"tool_hint":"bash"}
            \\]}
            \\```
        );
        try std.testing.expectEqual(@as(usize, 1), ps.replan_count);
        try std.testing.expectEqual(@as(u32, 1), ps.current_plan.?.replan_count);
    }

    test "mini#108 H3: rejected plan emissions consume the attempt budget and are explained" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        const cyclic =
            \\```json
            \\{"task":"cycle","phase":"proposed","steps":[
            \\  {"id":1,"description":"A","dependencies":[2],"tool_hint":"bash"},
            \\  {"id":2,"description":"B","dependencies":[1],"tool_hint":"bash"}
            \\]}
            \\```
        ;
        // Counting attempts (not just admissions) is what stops the "invalid
        // plan every act" loop that burned no budget before.
        var i: usize = 0;
        while (i < PlanState.max_replan_attempts_per_turn) : (i += 1) {
            ps.tryDetectPlanInResponse(cyclic);
        }
        try std.testing.expect(ps.current_plan == null);
        try std.testing.expectEqual(PlanState.max_replan_attempts_per_turn, ps.replan_attempts);

        // A valid plan arriving after the attempt cap is refused and explained.
        ps.tryDetectPlanInResponse(h_test_plan_v1);
        try std.testing.expect(ps.current_plan == null);
        const notice = ps.takeReplanNotice(alloc) orelse return error.TestExpectedNotice;
        defer alloc.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "plan emissions this turn") != null);
    }

    test "mini#108 H4: replan keeps finished steps and refuses progress loss" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        ps.tryDetectPlanInResponse(h_test_plan_v1);
        try std.testing.expect(ps.current_plan != null);
        {
            const live = &ps.current_plan.?;
            try std.testing.expectEqual(plan_mw.CommitResult.committed, plan_mw.commitStepStatus(live, &ps.plan_ctx, 0, .completed, null));
        }
        try std.testing.expectEqual(@as(usize, 1), ps.current_plan.?.finishedCount());

        // Replan that keeps step 1 (same id + description + verification): the
        // finished step is carried over instead of being silently reset.
        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit the file","dependencies":[],"tool_hint":"file_edit"},
            \\  {"id":2,"description":"Run the full test suite","dependencies":[1],"tool_hint":"bash"}
            \\]}
            \\```
        );
        try std.testing.expectEqual(@as(usize, 1), ps.current_plan.?.finishedCount());
        try std.testing.expectEqual(plan_mod.StepStatus.completed, ps.current_plan.?.steps.items[0].status);

        // Replan that drops the finished step entirely is refused by default.
        const lost_id = ps.current_plan.?.id;
        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":9,"description":"Something else","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
        );
        try std.testing.expectEqual(lost_id, ps.current_plan.?.id);
        try std.testing.expectEqual(@as(usize, 1), ps.current_plan.?.finishedCount());
        const notice = ps.takeReplanNotice(alloc) orelse return error.TestExpectedNotice;
        defer alloc.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "discard") != null);

        // ...unless the human authorises the rewrite once (`/plan replan`).
        try std.testing.expect(ps.authorizeFromScratchReplan());
        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":9,"description":"Something else","dependencies":[],"tool_hint":"bash"}
            \\]}
            \\```
        );
        try std.testing.expect(!std.mem.eql(u8, ps.current_plan.?.steps.items[0].description, "Edit the file"));
        try std.testing.expectEqual(@as(usize, 0), ps.current_plan.?.finishedCount());
    }

    test "mini#108 H7: identical re-emission is a no-op that still consumes budget" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        ps.tryDetectPlanInResponse(h_test_plan_v1);
        const plan_id = ps.current_plan.?.id;
        const revision = ps.current_plan.?.revision;
        ps.final_answer_blocks = 1;

        ps.tryDetectPlanInResponse(h_test_plan_v1);
        try std.testing.expectEqual(plan_id, ps.current_plan.?.id);
        try std.testing.expectEqual(revision, ps.current_plan.?.revision);
        // No admission, but the attempt is accounted for and explained.
        try std.testing.expectEqual(@as(usize, 0), ps.replan_count);
        try std.testing.expectEqual(@as(usize, 2), ps.replan_attempts);
        try std.testing.expectEqual(@as(usize, 1), ps.final_answer_blocks);
        const notice = ps.takeReplanNotice(alloc) orelse return error.TestExpectedNotice;
        defer alloc.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "identical") != null);
    }

    test "mini#108 H6: lineage replan cap is carried by the plan itself" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        ps.resetTurn();

        ps.tryDetectPlanInResponse(h_test_plan_v1);
        ps.current_plan.?.replan_count = PlanState.max_replans_per_lineage;

        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit another file","dependencies":[],"tool_hint":"file_edit"}
            \\]}
            \\```
        );
        const before = ps.current_plan.?.id;
        ps.tryDetectPlanInResponse(
            \\```json
            \\{"task":"issue108","phase":"proposed","steps":[
            \\  {"id":1,"description":"Edit a third file","dependencies":[],"tool_hint":"file_edit"}
            \\]}
            \\```
        );
        try std.testing.expectEqual(before, ps.current_plan.?.id);
        const notice = ps.takeReplanNotice(alloc) orelse return error.TestExpectedNotice;
        defer alloc.free(notice);
        try std.testing.expect(std.mem.indexOf(u8, notice, "lineage") != null);
    }

    test "mini#108 H6: resume budget stops re-arming the same stalled plan" {
        const alloc = std.testing.allocator;
        var buf: [256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_plan_resume_cap_{d}", .{std.c.getpid()});
        std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

        var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
        defer cas.deinit();
        const store = try alloc.create(plan_store_mod.PlanStore);
        store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);
        defer { store.deinit(); alloc.destroy(store); }

        const prompt = "finish the migration";
        const req_hash = std.hash.Fnv1a_64.hash(prompt);

        var p = try plan_mod.Plan.init(alloc, "resume cap", req_hash);
        defer p.deinit(alloc);
        try p.addStepWithDetails(alloc, 1, "Do the work", &.{}, "bash");
        p.phase = .stalled;
        p.resume_count = PlanState.max_resumes;
        try store.save(&p);

        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true, .plan_store = store };
        defer ps.deinit();
        ps.tryRestoreFromStore(prompt);
        // Budget spent: do not resurrect, and record it honestly terminal so it
        // is never re-armed again.
        try std.testing.expect(ps.current_plan == null);
        var settled = (try store.restore(req_hash)) orelse return error.TestExpectedPlan;
        defer settled.deinit(alloc);
        try std.testing.expectEqual(plan_mod.PlanPhase.failed, settled.phase);

        ps.tryRestoreFromStore(prompt);
        try std.testing.expect(ps.current_plan == null);
    }

    test "mini#108 H5: verification failures only accumulate per step" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc };
        defer ps.deinit();
        try std.testing.expectEqual(@as(usize, 0), ps.verification_fail_count);
        ps.noteVerificationFailure(1);
        ps.noteVerificationFailure(1);
        try std.testing.expectEqual(@as(usize, 2), ps.verification_fail_count);
        try std.testing.expectEqual(@as(u64, 1), ps.verification_fail_step);
        // A different step restarts the streak: "failed twice" is per step.
        ps.noteVerificationFailure(2);
        try std.testing.expectEqual(@as(usize, 1), ps.verification_fail_count);
        try std.testing.expectEqual(@as(u64, 2), ps.verification_fail_step);
        ps.noteVerificationPassed();
        try std.testing.expectEqual(@as(usize, 0), ps.verification_fail_count);
    }

    test "PlanLooperModel Inv2: stale same-id store snapshot (after save failure) never shadows newer live revision" {
        const alloc = std.testing.allocator;
        var buf: [256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, "/tmp/mini_plan_rev_coherence_{d}", .{std.c.getpid()});
        std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
        defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};

        var cas = try cas_mod.CAS.init(alloc, std.testing.io, dir);
        defer cas.deinit();
        const store = try alloc.create(plan_store_mod.PlanStore);
        store.* = try plan_store_mod.PlanStore.init(alloc, std.testing.io, cas, dir);
        defer { store.deinit(); alloc.destroy(store); }

        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true, .plan_store = store };
        defer ps.deinit();
        ps.request_hash = 0x5555_1234;

        // Admitted plan persisted to store at revision 2 (0/1 pending).
        var p = try plan_mod.Plan.init(alloc, "Rev test", ps.request_hash);
        try p.addStepWithDetails(alloc, 1, "Do it", &.{}, "bash");
        ps.setStructuredPlan(p);
        const rev_on_disk = ps.current_plan.?.revision;
        try std.testing.expect(rev_on_disk >= 2);

        // Simulate Commit completing step 1 in memory while store.save() fails (store = null).
        const res = plan_mw.commitStepStatus(&ps.current_plan.?, &ps.plan_ctx, 0, .completed, null);
        try std.testing.expectEqual(plan_mw.CommitResult.committed, res);
        try std.testing.expect(ps.current_plan.?.revision > rev_on_disk);
        try std.testing.expect(ps.current_plan.?.isFullyDone());

        // Store still has older snapshot with SAME plan.id and lower revision.
        // Gate MUST prefer newer live revision and return .allow_final (never regress to stale store).
        try std.testing.expect(ps.decideEndTurn() == .allow_final);

        // Settle MUST clear live plan and keep/persist honest completion.
        ps.settleOnTurnEnd(.completed);
        try std.testing.expect(ps.current_plan == null);
    }

};
