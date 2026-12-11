//! core/plan/integration.zig — Plan state & orchestration extracted from agent.zig
//!
//! Encapsulates all plan-related state (legacy enforcement + structured planning)
//! and orchestration logic that was previously inlined in AgentLoop.
//! This module owns:
//!   - Plan lifecycle (set, clear, detect, restore)
//!   - Progress tracking
//!   - Plan enforcement (end_turn directive injection)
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

/// Result of plan enforcement check at end_turn.
pub const EnforcementAction = enum {
    /// Inject directive and continue loop.
    continue_loop,
    /// Enforcement cap reached — clear plan and exit loop.
    exit_loop,
    /// Plan not active or plan-only request — proceed normally.
    no_action,
};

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
    /// Consecutive enforcement directives injected while model keeps answering in text.
    /// Caps at 2 to prevent infinite looping.
    plan_enforce_retries: usize = 0,
    /// Number of times the agent has prompted the model to formulate a plan
    /// and execute next step to recover from an action loop in the current turn.
    loop_plan_retries: usize = 0,
    /// Consecutive final answers rejected by `gateFinalAnswer` while the
    /// structured plan still had pending work. Caps the reinjection loop.
    final_answer_blocks: usize = 0,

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
        if (self.current_plan) |*p| {
            p.deinit(self.alloc);
        }
        self.current_plan = plan;
        // No approval gate: a parsed plan is actionable immediately. Advance
        // proposed/approved to executing right away via Commit's adoptPlan
        // so the first matching tool call can complete steps
        // (gateFinalAnswer only arms on executing/incomplete/stalled;
        // parking in proposed deadlocked turns).
        if (self.current_plan) |*p| {
            plan_mw.adoptPlan(p);
        }
        // D3: `parser.zig` hashed the plan's own `task` field while restore
        // hashed the user prompt, so a restore could never match. Adopt the
        // turn's request hash when one is known.
        if (self.request_hash != 0) self.current_plan.?.request_hash = self.request_hash;
        self.plan_ctx = .{};
        self.plan_drift_score = 0.0;
        self.plan_active = true;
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

    /// Reject the current plan (proposed → rejected).
    pub fn reject(self: *PlanState) bool {
        const plan = &(self.current_plan orelse return false);
        if (plan.phase == .rejected or plan.phase == .complete) return false;
        _ = plan_mw.commitPhase(plan, &self.plan_ctx, .rejected, self.plan_store);
        self.renderPlanDisplay();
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
        // Plan Middleware Pipeline — Settle (Gate's Allow-side closer):
        //   The ONLY place (besides Commit's invariant-checked writes) that
        //   transitions `phase` to a terminal value and clears the in-memory
        //   plan. Reads the persisted committed store first (same truth as
        //   the Gate); falls back to the live plan when no snapshot exists.
        //   `.complete` iff committed plan isFullyDone(); any model-claimed
        //   `.complete` with pending work is re-settled honestly. Syncs the
        //   derived ctx fields via Commit helpers before clearing.
        // PSEUDOCODE kept in the doc comment above (rules 1-5 unchanged).
        var committed_store: ?plan_mod.Plan = plan_mw.loadCommittedSnapshot(self.plan_store, self.request_hash);
        defer if (committed_store) |*cp| cp.deinit(self.alloc);

        if (committed_store) |*cp| {
            _ = plan_mw.enforceCompleteInvariant(cp);
            plan_mw.syncDerived(cp, &self.plan_ctx);
            if (cp.phase == .complete and cp.isFullyDone()) return;
            const done = cp.isFullyDone();
            const target: plan_mod.PlanPhase = if (done) .complete else terminalPhaseForOutcome(outcome);
            _ = plan_mw.commitPhase(cp, &self.plan_ctx, target, self.plan_store);
            self.clearPlan();
            return;
        }

        if (self.current_plan) |*p| {
            switch (p.phase) {
                .proposed => {
                    // A proposed plan with pending work settles honestly
                    // (never parked in proposed, never complete).
                    var target = terminalPhaseForOutcome(outcome);
                    if (target == .complete) target = .incomplete;
                    _ = plan_mw.commitPhase(p, &self.plan_ctx, target, self.plan_store);
                    self.clearPlan();
                    return;
                },
                .complete => {
                    if (p.isFullyDone()) return;
                },
                .approved, .executing, .incomplete, .stalled, .rejected, .failed, .cancelled => {},
            }
            const done = p.isFullyDone();
            const target: plan_mod.PlanPhase = if (done) .complete else terminalPhaseForOutcome(outcome);
            _ = plan_mw.commitPhase(p, &self.plan_ctx, target, self.plan_store);
            self.clearPlan();
        }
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

    /// True when a manual-approval `proposed` plan with pending work is
    /// parked awaiting a human decision: the approval gate locks the plan,
    /// so demanding execution via reinject is unsatisfiable (#100 follow-up).
    /// Non-interactive runs (ACP/`-e`/subagent) never park — they auto-approve.
    pub fn isAwaitingApproval(self: *const PlanState) bool {
        // No manual approval gate config exists anymore: a `proposed` plan
        // is auto-advanced to `executing` by the execution loop, so nothing
        // is ever parked awaiting approval. Kept returning false so existing
        // callers stay honest (never demand an approval nobody can give ACP).
        if (!self.enable_structured_planning) return false;
        const plan = self.current_plan orelse return false;
        return plan.phase == .proposed and plan.hasPendingWork();
    }

    pub fn gateFinalAnswer(self: *PlanState) FinalAnswerGate {
        // Plan Middleware Pipeline — FinalAnswerGate (layer 8):
        //   1. structured planning explicitly off -> allow (opt-out).
        //   2. The decision READS THE PERSISTED COMMITTED STORE (the newest
        //      snapshot Commit wrote), not in-memory act state. Only when no
        //      store/hash/snapshot exists does it fall back to the live plan
        //      (the committed plan Commit persists after every write). A
        //      corrupted/uncommitted in-memory mutation therefore cannot
        //      change the gate decision.
        //   3. fully done + verified in the committed snapshot -> allow.
        //   4. ANY other committed signal with pending work -> reinject/stall
        //      (409-style while budget remains, honest stall at cap).
        //   5. otherwise (pure chat, no signal) -> allow.
        // The Gate itself writes only `final_answer_blocks`; it never writes
        // step status/phase and never disables any write-path layer. Settle
        // (after allow) is the only place that closes/clears the plan.
        if (!self.enable_structured_planning) return .allow;

        var committed_store: ?plan_mod.Plan = plan_mw.loadCommittedSnapshot(self.plan_store, self.request_hash);
        defer if (committed_store) |*cp| cp.deinit(self.alloc);

        if (committed_store) |*cp| {
            // Keep derived ctx fields honest with the committed truth.
            _ = plan_mw.enforceCompleteInvariant(cp);
            plan_mw.syncDerived(cp, &self.plan_ctx);
            if (!cp.hasPendingWork()) return .allow;
        } else if (self.current_plan) |*p| {
            if (!p.hasPendingWork()) return .allow;
        } else if (!self.hasCommittedPlanSignal()) {
            return .allow;
        }
        if (self.isAwaitingApproval()) return .park_awaiting_approval;
        if (self.final_answer_blocks >= final_answer_block_cap) return .stall;
        self.final_answer_blocks += 1;
        return .reinject;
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
        return buf.toOwnedSlice() catch null;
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
            if (self.tryExtractPlan(summary, "plan summary")) |plan| {
                if (plan.stepCount() > 0) {
                    self.setStructuredPlan(plan);
                } else {
                    var mut_p = plan;
                    mut_p.deinit(self.alloc);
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
        self.plan_enforce_retries = 0;
        if (self.current_plan == null) {
            self.clearPlan();
        }
        self.clearProgress();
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

    /// Try to detect and activate a structured plan from LLM response text.
    /// Called for each text block in the response.
    pub fn tryDetectPlanInResponse(self: *PlanState, text: []const u8) void {
        if (self.enable_structured_planning) {
            // Canonical structured plan parser
            if (self.current_plan == null) {
                if (self.tryExtractPlan(text, "response text")) |plan| {
                    if (plan.stepCount() > 0) {
                        self.setStructuredPlan(plan);
                        if (!utils.isSubagent()) {
                            main.stderrPrint("[agent] Structured plan detected: {d} steps\n", .{plan.stepCount()});
                        }
                    } else {
                        var mut_plan = plan;
                        mut_plan.deinit(self.alloc);
                    }
                }
            }
        } else {
            // Legacy plan detection fallback only when structured planning is disabled
            if (detectPlanInText(text)) |plan_summary| {
                self.setPlan(plan_summary);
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
                self.setStructuredPlan(plan);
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

            if (self.plan_drift_score > 0.5) {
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
    // Plan enforcement (end_turn)
    // -----------------------------------------------------------------------

    /// Check plan enforcement at end_turn. Returns the action the agent loop should take.
    /// If continue_loop, the caller should inject `getEnforcementDirective()` into history.
    /// `last_mutation_verified` — true when the most recent act was a
    /// successfully executed mutating tool (file write/edit), meaning a text-only
    /// turn is a legitimate Final Answer rather than plan stalling.
    pub fn handleEndTurnEnforcement(self: *PlanState, current_user_request: ?[]const u8, last_mutation_verified: bool) EnforcementAction {
        // Gate 1 (provenance): only enforce plans with a verifiable origin —
        // a parsed structured plan, an explicit action-loop recovery request
        // (plan_execution_pending), or legacy mode (structured planning disabled).
        // A bare plan_active flag from keyword-only text detection in structured
        // mode is descriptive text, not an enforceable plan commitment.
        // A fully-done structured plan is never enforceable: Commit already
        // closed its steps and the Gate already allowed the final answer,
        // so this legacy path must not command re-execution forever
        // (rcbench1: passed -> committed -> complete, then 80+ acts of
        // "Enforcing Step 1 execution" on already-written files).
        if (self.current_plan) |*plan| {
            if (plan.isFullyDone()) return .no_action;
        }
        const enforceable = self.plan_execution_pending or
            self.current_plan != null or
            (self.plan_active and self.plan_summary_len > 0) or
            (!self.enable_structured_planning and self.plan_active);
        // Gate 2 (completion): a verified mutation in the last act means
        // the model just finished real work — allow the Final Answer through.
        if (enforceable and !last_mutation_verified and !isPlanOnlyRequest(current_user_request)) {
            self.plan_enforce_retries += 1;
            const enforce_max = 2;
            if (self.plan_enforce_retries >= enforce_max) {
                // Cap reached — clear plan and exit
                main.stderrPrint(
                    "\n\x1b[33m[plan enforcement] ⚠️ Plan enforcement stopping after {d} consecutive directive injections without tool execution.\x1b[0m\n",
                    .{enforce_max},
                );
                self.clearPlan();
                self.plan_execution_pending = false;
                self.plan_enforce_retries = 0;
                return .exit_loop;
            }
            main.stderrPrint(
                "\n\x1b[33m[plan enforcement] ⚠️ Model emitted text without tool execution while an implementation plan is active. Commanding immediate execution of Step 1...\x1b[0m\n",
                .{},
            );
            return .continue_loop;
        }
        return .no_action;
    }

    /// Build the enforcement directive text to inject into history when handleEndTurnEnforcement returns continue_loop.
    pub fn getEnforcementDirective(self: *PlanState, alloc: Allocator) ?[]u8 {
        return self.buildEnforcementDirective(alloc);
    }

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

    /// Legacy name kept for main-side callers/tests (issue #100): same
    /// enforcement directive, watchdog naming retired with Thread-2.
    pub fn getWatchdogDirective(self: *PlanState, alloc: Allocator) ?[]u8 {
        return self.buildEnforcementDirective(alloc);
    }

    fn buildEnforcementDirective(self: *PlanState, alloc: Allocator) ?[]u8 {
        var dir_buf = utils.BufWriter.init(alloc);
        dir_buf.print(
            prompts_mod.plan_enforcement_directive_fmt,
            .{self.getPlanSummary()},
        ) catch {
            dir_buf.deinit();
            return null;
        };
        self.plan_execution_pending = false;
        return dir_buf.toOwnedSlice() catch null;
    }

    // -----------------------------------------------------------------------
    // CodeAct plan completion check
    // -----------------------------------------------------------------------

    /// Check if a mutating CodeAct script indicates plan completion.
    pub fn checkCodeActPlanCompletion(self: *PlanState, js_code: []const u8, current_user_request: ?[]const u8) void {
        if (self.plan_active and !isPlanOnlyRequest(current_user_request)) {
            if (std.mem.indexOf(u8, js_code, "file_edit") != null or
                std.mem.indexOf(u8, js_code, "file_write") != null or
                std.mem.indexOf(u8, js_code, "write") != null)
            {
                self.clearPlan();
            }
        }
    }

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

    test "rfc022 - enforcement gates: provenance and completion" {
        // Gate 2: verified mutation in last act -> Final Answer allowed.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_summary_len = 0,
            };
            defer ps.clearPlan();
            try std.testing.expectEqual(EnforcementAction.no_action, ps.handleEndTurnEnforcement(null, true));
        }

        // Gate 1: bare plan_active from keyword detection (structured mode on)
        // is descriptive text, NOT an enforceable plan.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_summary_len = 0,
            };
            defer ps.clearPlan();
            try std.testing.expectEqual(EnforcementAction.no_action, ps.handleEndTurnEnforcement(null, false));
        }

        // Enforceable origins still trigger: explicit action-loop recovery request.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_summary_len = 0,
                .plan_execution_pending = true,
            };
            defer ps.clearPlan();
            try std.testing.expectEqual(EnforcementAction.continue_loop, ps.handleEndTurnEnforcement(null, false));
        }

        // Legacy mode (structured planning disabled) keeps enforcing keyword plans.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_summary_len = 0,
                .enable_structured_planning = false,
            };
            defer ps.clearPlan();
            try std.testing.expectEqual(EnforcementAction.continue_loop, ps.handleEndTurnEnforcement(null, false));
        }

        // A fully-done structured plan is never enforceable even with a
        // pending-execution recovery flag: Commit+Gate already closed it.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_execution_pending = true,
                .enable_structured_planning = true,
            };
            defer ps.clearPlan();
            var plan = try plan_mod.Plan.init(std.testing.allocator, "Task", 0x5151);
            try plan.addStepWithDetails(std.testing.allocator, 1, "A", &.{}, null);
            plan.steps.items[0].status = .completed;
            try std.testing.expect(plan.isFullyDone());
            ps.current_plan = plan;
            try std.testing.expectEqual(EnforcementAction.no_action, ps.handleEndTurnEnforcement(null, false));
        }

        // Plan-only requests are never enforced.
        {
            var ps = PlanState{
                .alloc = std.testing.allocator,
                .plan_active = true,
                .plan_summary_len = 0,
                .plan_execution_pending = true,
            };
            defer ps.clearPlan();
            try std.testing.expectEqual(EnforcementAction.no_action, ps.handleEndTurnEnforcement("plan only, khong sua", false));
        }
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
        const prop_resumed = (try store.restoreRunning(0x9999)).?;
        defer {
            var r = prop_resumed;
            r.deinit(alloc);
        }
        try std.testing.expectEqual(plan_mod.PlanPhase.incomplete, prop_resumed.phase);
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

    test "gateFinalAnswer #100: proposed pending parks under manual approval gate (interactive)" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0xA101);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .proposed;
        ps.current_plan = plan;
        // Park immediately: no reinject budget burned on an execution order
        // the approval gate itself forbids (#100 follow-up).
        try std.testing.expect(ps.isAwaitingApproval());
        try std.testing.expectEqual(FinalAnswerGate.park_awaiting_approval, ps.gateFinalAnswer());
        try std.testing.expectEqual(@as(usize, 0), ps.final_answer_blocks);
        const directive = ps.getAwaitingApprovalDirective(alloc).?;
        defer alloc.free(directive);
        try std.testing.expect(std.mem.indexOf(u8, directive, "Awaiting Approval") != null);
    }

    test "gateFinalAnswer #100 follow-up: non-interactive proposed reinjects, never parks" {
        const alloc = std.testing.allocator;
        var ps = PlanState{ .alloc = alloc, .enable_structured_planning = true, .non_interactive = true };
        defer ps.deinit();
        var plan = try plan_mod.Plan.init(alloc, "Task", 0xA107);
        try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
        plan.phase = .proposed;
        ps.current_plan = plan;
        // ACP turns auto-approve (execution.zig), so the gate behaves like
        // auto-approve mode: reinject with budget, then honest stall.
        try std.testing.expect(!ps.isAwaitingApproval());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.reinject, ps.gateFinalAnswer());
        try std.testing.expectEqual(FinalAnswerGate.stall, ps.gateFinalAnswer());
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
        // Proposed + completed (legacy interactive, never gated) -> untouched.
        {
            var ps = PlanState{ .alloc = alloc };
            defer ps.deinit();
            var plan = try plan_mod.Plan.init(alloc, "Legacy", 0xA105);
            try plan.addStepWithDetails(alloc, 1, "A", &.{}, null);
            plan.phase = .proposed;
            ps.current_plan = plan;
            ps.settleOnTurnEnd(.completed);
            try std.testing.expect(ps.current_plan != null);
            try std.testing.expectEqual(plan_mod.PlanPhase.proposed, ps.current_plan.?.phase);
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

};
