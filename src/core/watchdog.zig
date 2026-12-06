//! watchdog.zig — Thread 2 Watchdog Supervisor.
//!
//! Dedicated supervisor thread monitoring the active act on Thread 3:
//! 1. Act Observation: inspects what the active act is doing in real-time.
//! 2. 10s Act Tracking: emits progress tracking notifications every 10 seconds of active execution.
//! 3. Timeout Intervention: detects unresponsive or hung acts (> act_timeout_secs) and interrupts them.
//! 4. 10-Act Trajectory Recap: every 10 completed acts (configurable via
//!    recap_interval_acts), analyzes tool trajectory for loops and hallucinations,
//!    generating a structured checkpoint advisory injected into the next act.
//!    (Loop detection only warns via advisory — it never force-terminates the turn.)

const std = @import("std");
const Allocator = std.mem.Allocator;
const act_queue = @import("act_queue.zig");
const utils = @import("utils.zig");
const signals = @import("signals.zig");
const prompts_mod = @import("prompts.zig");
const process_manager = @import("../runtime/process_manager.zig");
fn printStderr(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    w.interface.print(fmt, args) catch return;
    w.flush() catch {};
}

/// Terminal-safe notice sink: watchdog notifications are routed through this
/// hook so the REPL/ACP front-end can serialize them with its in-place renderer
/// (terminal writer queue) instead of racing a direct stderr write.
pub const NoticeFn = *const fn (io: std.Io, msg: []const u8) void;

fn emitNotice(self: *const Watchdog, io: std.Io, comptime fmt: []const u8, args: anytype) void {
    if (self.notice_fn) |sink| {
        var buf: [1024]u8 = undefined;
        const out = std.fmt.bufPrint(&buf, fmt, args) catch "";
        sink(io, out);
        return;
    }
    printStderr(io, fmt, args);
}

pub const WatchdogConfig = struct {
    /// Seconds between act progress tracking notifications (default: 10s).
    tracking_interval_s: u32 = 10,
    /// Seconds before an act is declared hung/timed out (default: 120s).
    act_timeout_secs: u32 = 120,
    /// Number of completed acts between trajectory recap evaluations (default: 10).
    recap_interval_acts: usize = 10,
    /// Watchdog polling interval in milliseconds (default: 200ms).
    poll_interval_ms: u32 = 200,
    /// If true, print notifications to stderr (default: true).
    verbose_stderr: bool = false,
    /// If true, inject trajectory recap advisories into the next act.
    prompt_enforcement_enabled: bool = false,
    /// Cooldown in seconds between force-kill escalations to prevent log spam (default: 10s).
    escalation_cooldown_s: u32 = 10,
};

/// Decision returned by the 1-call LLM decision handler on timeout.
pub const TimeoutDecision = struct {
    should_kill: bool,
    extend_seconds: u32 = 60,
    reason_buf: [256]u8 = [_]u8{0} ** 256,
    reason_len: usize = 0,

    pub fn reason(self: *const TimeoutDecision) []const u8 {
        return self.reason_buf[0..self.reason_len];
    }
};

/// Context passed to the timeout decision handler.
pub const DecisionContext = struct {
    act_id: usize,
    elapsed_s: u32,
    timeout_s: u32,
    action_desc: []const u8,
    log_tail: []const u8,
    /// ISSUE-04: LLM stream awareness so the supervisor can distinguish an
    /// actively streaming LLM from a silent hang. Defaulted so existing
    /// struct initializers keep compiling.
    streaming_active: bool = false,
    last_chunk_age_ms: i64 = -1,
    stream_think_bytes: u64 = 0,
    stream_text_bytes: u64 = 0,
    stream_tool_bytes: u64 = 0,
};

pub const DecisionFn = *const fn (ctx: DecisionContext) TimeoutDecision;

pub const Watchdog = struct {
    alloc: Allocator,
    io: std.Io,
    coordinator: *act_queue.ActCoordinator,
    config: WatchdogConfig,

    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    last_evaluated_act_count: usize = 0,

    /// Optional external interrupt hook (e.g. QuickJS requestInterrupt).
    interrupt_fn: ?*const fn () void = null,

    /// Optional external force kill hook (e.g. SIGKILL active processes).
    force_kill_fn: ?*const fn () void = null,

    /// Optional terminal-safe notice sink (see NoticeFn). Defaults to stderr.
    notice_fn: ?NoticeFn = null,

    /// Optional 1-call LLM timeout decision handler.
    decision_fn: ?DecisionFn = null,

    current_act_id: usize = 0,
    current_act_timeout_s: u32 = 0,
    extension_count: usize = 0,
    is_consulting_decision: bool = false,

    /// Track last force-kill escalation timestamp to prevent log spam.
    last_escalation_ms: i64 = 0,

    pub fn init(alloc: Allocator, io: std.Io, coordinator: *act_queue.ActCoordinator, config: WatchdogConfig) *Watchdog {
        const self = alloc.create(Watchdog) catch @panic("OOM init Watchdog");
        self.* = Watchdog{
            .alloc = alloc,
            .io = io,
            .coordinator = coordinator,
            .config = config,
            .current_act_timeout_s = config.act_timeout_secs,
        };
        return self;
    }

    pub fn deinit(self: *Watchdog) void {
        self.stop();
        self.alloc.destroy(self);
    }

    /// Spawn Thread 2 (Watchdog monitor loop).
    pub fn start(self: *Watchdog) !void {
        if (self.running.load(.seq_cst)) return;
        self.running.store(true, .seq_cst);
        self.thread = try std.Thread.spawn(.{}, threadEntry, .{self});
    }

    /// Stop and join Thread 2.
    pub fn stop(self: *Watchdog) void {
        if (!self.running.load(.seq_cst)) return;
        self.running.store(false, .seq_cst);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn threadEntry(self: *Watchdog) void {
        while (self.running.load(.seq_cst)) {
            self.tick();
            // Sleep poll interval (200ms default)
            const ms: i64 = @intCast(self.config.poll_interval_ms);
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(ms), .awake) catch {
                // Fallback spin delay if Io.sleep interrupted
                var i: usize = 0;
                while (i < 100_000) : (i += 1) {
                    std.atomic.spinLoopHint();
                }
            };
        }
    }

    fn trackActMilestones(self: *Watchdog, state: act_queue.ActMonitorState, elapsed_s: u32) void {
        // PSEUDOCODE: If tracking interval elapsed, update last reported milestone and log.
        if (self.config.tracking_interval_s == 0) return;
        const bucket = @divFloor(elapsed_s, self.config.tracking_interval_s);
        if (bucket <= state.last_reported_10s or bucket == 0) return;

        self.coordinator.updateLastReported10s(bucket);
        // if (self.config.verbose_stderr) {
        //     emitNotice(self, 
        //         self.io,
        //         "\x1b[36m[watchdog]\x1b[0m Act {d} in progress ({d}s): {s}\n",
        //         .{ state.act_id, bucket * self.config.tracking_interval_s, state.getActionDesc() },
        //     );
        // }
    }

    fn consultAndApplyTimeoutDecision(self: *Watchdog, state: act_queue.ActMonitorState, elapsed_s: u32, effective_timeout: u32) void {
        // PSEUDOCODE:
        // 1. Consult LLM supervisor (if configured) on timeout.
        // 2. Extend deadline when supervisor chooses WAIT and extensions remain.
        // 3. Classify the exact kill cause (.hard_timeout | .supervisor_kill | .extension_limit)
        //    so downstream journal telemetry distinguishes model decisions from real hangs (#73).
        var decision = TimeoutDecision{ .should_kill = true };
        const consulted_supervisor = self.decision_fn != null;

        // ISSUE-04: read LLM stream progress before consulting the supervisor.
        // An actively streaming LLM (recent chunk < 10s ago) is never a hang.
        const sp = self.coordinator.getStreamProgress();
        const age_ms: i64 = if (sp.last_chunk_ms > 0)
            @max(@as(i64, 0), utils.milliTimestamp() - sp.last_chunk_ms)
        else
            -1;
        const streaming_active = (age_ms >= 0 and age_ms < 10_000);

        if (state.status == .calling_llm and streaming_active and self.extension_count < 3) {
            self.extension_count += 1;
            self.current_act_timeout_s = elapsed_s + 60;
            if (self.config.verbose_stderr) {
                emitNotice(self, self.io, "\x1b[36m[watchdog]\x1b[0m 🌊 LLM stream active (last chunk {d}ms ago), extending +60s (new limit: {d}s)\n", .{ age_ms, self.current_act_timeout_s });
            }
            return;
        }

        if (self.decision_fn) |dec_fn| {
            self.is_consulting_decision = true;
            defer self.is_consulting_decision = false;

            if (self.config.verbose_stderr) {
                emitNotice(self, 
                    self.io,
                    "\n\x1b[33m[watchdog] ⚠️ Act {d} elapsed {d}s (limit {d}s, action: {s}). Consulting LLM for decision...\x1b[0m\n",
                    .{ state.act_id, elapsed_s, effective_timeout, state.getActionDesc() },
                );
            }
            var log_buf: [act_queue.ActCoordinator.ACT_LOG_CAP]u8 = undefined;
            const tail_res = self.coordinator.getActLogTail(&log_buf);
            decision = dec_fn(.{
                .act_id = state.act_id,
                .elapsed_s = elapsed_s,
                .timeout_s = effective_timeout,
                .action_desc = state.getActionDesc(),
                .log_tail = tail_res.data,
                .streaming_active = streaming_active,
                .last_chunk_age_ms = age_ms,
                .stream_think_bytes = sp.think_bytes,
                .stream_text_bytes = sp.text_bytes,
                .stream_tool_bytes = sp.tool_bytes,
            });
        }

        if (!decision.should_kill and self.extension_count < 5) {
            self.extension_count += 1;
            const ext = if (decision.extend_seconds > 0) decision.extend_seconds else 60;
            self.current_act_timeout_s = elapsed_s + ext;
            if (self.config.verbose_stderr) {
                emitNotice(self, self.io, "\x1b[36m[watchdog]\x1b[0m ⏳ LLM decided to WAIT (+{d}s, new limit: {d}s): {s}\n", .{ ext, self.current_act_timeout_s, decision.reason() });
            }
            return;
        }

        const kill_cause: act_queue.WatchdogKillCause = if (!consulted_supervisor)
            .hard_timeout
        else if (decision.should_kill)
            .supervisor_kill
        else
            .extension_limit;

        self.coordinator.setTimedOut(true);
        self.coordinator.setPendingTimeoutCause(kill_cause);
        signals.setInterrupted(true);
        const reason_str = if (decision.reason_len > 0) decision.reason() else "Timed out";
        self.coordinator.setPendingTimeoutContext(reason_str) catch {};
        if (self.interrupt_fn) |int_fn| int_fn();
        if (self.config.verbose_stderr) {
            const label: []const u8 = switch (kill_cause) {
                .supervisor_kill => "LLM decided to KILL",
                .extension_limit => "Max extensions reached, stopping",
                .hard_timeout => "Hard timeout reached, stopping",
            };
            emitNotice(self, self.io, "\n\x1b[31m[watchdog] 🛑 {s} Act {d} action: {s}. Triggering interrupt.\x1b[0m\n", .{ label, state.act_id, reason_str });
        }
    }

    fn escalateForceKill(self: *Watchdog, act_id: usize, elapsed_s: u32) void {
        // PSEUDOCODE: Deliver SIGKILL to running process group past timeout deadline.
        // Rate-limit: only escalate once per escalation_cooldown_s to prevent log spam.
        const now = utils.milliTimestamp();
        const cooldown_ms: i64 = @intCast(self.config.escalation_cooldown_s * 1000);
        // Guard against timestamp wraparound
        if (now >= self.last_escalation_ms and now - self.last_escalation_ms < cooldown_ms) return;
        self.last_escalation_ms = now;

        signals.setInterrupted(true);
        if (self.force_kill_fn) |fk_fn| {
            fk_fn();
        } else if (self.interrupt_fn) |int_fn| {
            int_fn();
        }
        if (self.config.verbose_stderr) {
            emitNotice(self, 
                self.io,
                "\x1b[31m[watchdog] 🛑 Act {d} still running past timeout ({d}s). Escalating to force kill (SIGKILL).\x1b[0m\n",
                .{ act_id, elapsed_s },
            );
        }
    }

    fn checkActTimeout(self: *Watchdog, state: act_queue.ActMonitorState, elapsed_s: u32) void {
        // PSEUDOCODE: Check if act has exceeded timeout deadline and dispatch decision or escalation.
        const effective_timeout = if (self.current_act_timeout_s > 0) self.current_act_timeout_s else self.config.act_timeout_secs;
        if (effective_timeout == 0 or elapsed_s < effective_timeout or self.is_consulting_decision) return;

        if (!state.is_timed_out) {
            self.consultAndApplyTimeoutDecision(state, elapsed_s, effective_timeout);
        } else {
            self.escalateForceKill(state.act_id, elapsed_s);
        }
    }

    /// Execute a single evaluation tick (callable by thread or tests).
    pub fn tick(self: *Watchdog) void {
        // PSEUDOCODE:
        // 1. Opportunistically reap any orphaned descendants re-parented via subreaper (#37).
        // 2. Check active act progress and timeout.
        // 3. Evaluate periodic trajectory recap.
        _ = process_manager.reapOrphanZombies();
        const state = self.coordinator.getMonitorState();

        if (state.status != .idle and state.status != .completed and state.status != .failed) {
            if (state.act_id != self.current_act_id) {
                self.current_act_id = state.act_id;
                self.current_act_timeout_s = self.config.act_timeout_secs;
                self.extension_count = 0;
            }

            const now = utils.milliTimestamp();
            const elapsed_ms = if (now >= state.act_start_ms) now - state.act_start_ms else 0;
            const elapsed_s: u32 = @intCast(@divFloor(elapsed_ms, 1000));

            self.trackActMilestones(state, elapsed_s);
            self.checkActTimeout(state, elapsed_s);
        }

        const completed = state.completed_acts;
        if (self.config.prompt_enforcement_enabled and
            completed >= self.config.recap_interval_acts and
            completed % self.config.recap_interval_acts == 0 and
            completed != self.last_evaluated_act_count)
        {
            self.last_evaluated_act_count = completed;
            self.evaluateAndInjectRecap(completed) catch {};
        }
    }

    fn detectTrajectoryPattern(records: []const act_queue.ToolRecord, recap_interval: usize) struct { has_dup: bool, has_cycle: bool } {
        // PSEUDOCODE: Scan recent trajectory window for consecutive identical tool calls or A->B->A cycles.
        var has_dup = false;
        var has_cycle = false;
        const count = records.len;
        const window = @min(count, recap_interval + 1);
        const start_idx = if (count > window) count - window else 0;

        for (records[start_idx..], 0..) |rec, rel_i| {
            const abs_i = start_idx + rel_i;
            if (abs_i > 0 and rec.args_hash != 0 and rec.args_hash == records[abs_i - 1].args_hash and
                std.mem.eql(u8, rec.toolName(), records[abs_i - 1].toolName()))
            {
                has_dup = true;
            }
            if (abs_i >= 2 and rec.args_hash != 0 and rec.args_hash == records[abs_i - 2].args_hash and
                std.mem.eql(u8, rec.toolName(), records[abs_i - 2].toolName()) and
                rec.args_hash != records[abs_i - 1].args_hash)
            {
                has_cycle = true;
            }
        }
        return .{ .has_dup = has_dup, .has_cycle = has_cycle };
    }

    fn getRecapDiagnosis(has_dup: bool, has_cycle: bool, count: usize, read_only_count: usize) struct { diagnosis: []const u8, advisory: []const u8 } {
        // PSEUDOCODE: Determine diagnostic assessment and guidance message based on detected pattern.
        if (has_dup) {
            return .{
                .diagnosis = prompts_mod.watchdog_diag_dup,
                .advisory = prompts_mod.watchdog_adv_repeat,
            };
        }
        if (has_cycle) {
            return .{
                .diagnosis = prompts_mod.watchdog_diag_cycle,
                .advisory = prompts_mod.watchdog_adv_repeat,
            };
        }
        if (count >= 3 and read_only_count == count) {
            return .{
                .diagnosis = prompts_mod.watchdog_diag_readonly,
                .advisory = prompts_mod.watchdog_adv_explore,
            };
        }
        return .{
            .diagnosis = prompts_mod.watchdog_diag_normal,
            .advisory = prompts_mod.watchdog_adv_normal,
        };
    }

    /// Evaluates recent trajectory and stores recap advisory for the next act.
    fn evaluateAndInjectRecap(self: *Watchdog, completed_acts: usize) !void {
        // PSEUDOCODE:
        // 1. Get recent tool records and format trajectory string.
        // 2. Detect pattern and evaluate diagnosis and advisory.
        // 3. Inject pending recap advisory into coordinator.
        var records: [16]act_queue.ToolRecord = undefined;
        const count = self.coordinator.getRecentToolRecords(&records);
        const eval_slice = if (count > 0) records[0..count] else &[_]act_queue.ToolRecord{};

        var traj_writer = utils.BufWriter.init(self.alloc);
        defer traj_writer.deinit();

        var read_only_count: usize = 0;
        for (eval_slice, 0..) |rec, i| {
            if (i > 0) try traj_writer.writeAll(" → ");
            try traj_writer.writeAll(rec.toolName());
            if (rec.is_read_only) read_only_count += 1;
        }

        const pattern = detectTrajectoryPattern(eval_slice, self.config.recap_interval_acts);
        const diag = getRecapDiagnosis(pattern.has_dup, pattern.has_cycle, count, read_only_count);
        const display_traj = if (traj_writer.list.items.len > 0) traj_writer.list.items else prompts_mod.watchdog_no_tools_traj;

        const full_message = try std.fmt.allocPrint(
            self.alloc,
            prompts_mod.watchdog_recap_fmt,
            .{ completed_acts, self.config.recap_interval_acts, display_traj, diag.diagnosis, diag.advisory },
        );
        defer self.alloc.free(full_message);

        try self.coordinator.setPendingRecapAdvisory(full_message);
        if (self.config.verbose_stderr) {
            emitNotice(self, self.io, "\n\x1b[33m[watchdog] 📍 Checkpoint & Recap (Act {d}): Trajectory: {s} | {s}\x1b[0m\n", .{ completed_acts, display_traj, diag.diagnosis });
        }
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "Watchdog: 10s tracking milestone" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var coord = act_queue.ActCoordinator.init(alloc);
    defer coord.deinit();

    var dog = Watchdog.init(alloc, io, coord, .{
        .tracking_interval_s = 10,
        .act_timeout_secs = 120,
        .verbose_stderr = false,
    });
    defer dog.deinit();

    coord.resetTurn();
    coord.updateStatus(1, .executing_tool, "bash: sleep 15");

    // Artificially backdate act_start_ms to 12s ago
    coord.lock();
    coord.state.act_start_ms -= 12_000;
    coord.unlock();

    dog.tick();

    const state = coord.getMonitorState();
    try std.testing.expectEqual(@as(u32, 1), state.last_reported_10s);
}

test "Watchdog: timeout intervention" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var coord = act_queue.ActCoordinator.init(alloc);
    defer coord.deinit();

    var dog = Watchdog.init(alloc, io, coord, .{
        .tracking_interval_s = 10,
        .act_timeout_secs = 5,
        .verbose_stderr = false,
    });
    defer dog.deinit();

    coord.resetTurn();
    coord.updateStatus(1, .calling_llm, "Calling API");

    // Artificially backdate act_start_ms to 8s ago (exceeding 5s timeout)
    coord.lock();
    coord.state.act_start_ms -= 8_000;
    coord.unlock();

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);
    dog.tick();

    try std.testing.expect(coord.isTimedOut());
    try std.testing.expect(signals.isInterrupted());
}

test "Watchdog: prompt enforcement is opt-in and does not disable timeout" {
    defer signals.setInterrupted(false);
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var coord = act_queue.ActCoordinator.init(alloc);
    defer coord.deinit();
    var dog = Watchdog.init(alloc, io, coord, .{
        .recap_interval_acts = 1,
        .act_timeout_secs = 1,
        .verbose_stderr = false,
    });
    defer dog.deinit();

    coord.resetTurn();
    coord.recordToolExecution("file_read", 111, true);
    coord.finishAct(1, true);
    dog.tick();
    try std.testing.expect(coord.popPendingRecapAdvisory() == null);

    coord.updateStatus(2, .executing_tool, "bash: sleep 10");
    coord.lock();
    coord.state.act_start_ms -= 2000;
    coord.unlock();
    dog.tick();
    try std.testing.expect(coord.isTimedOut());
}

test "Watchdog: recap analysis and advisory injection (10-act interval)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var coord = act_queue.ActCoordinator.init(alloc);
    defer coord.deinit();

    var dog = Watchdog.init(alloc, io, coord, .{
        .recap_interval_acts = 3,
        .verbose_stderr = false,
        .prompt_enforcement_enabled = true,
    });
    defer dog.deinit();

    coord.resetTurn();

    // Act 1
    coord.recordToolExecution("file_read", 111, true);
    coord.finishAct(1, true);

    // Act 2
    coord.recordToolExecution("grep", 222, true);
    coord.finishAct(2, true);

    // Act 3
    coord.recordToolExecution("file_read", 111, true); // Cycling back to file_read
    coord.finishAct(3, true);

    dog.tick();

    const adv_opt = coord.popPendingRecapAdvisory();
    try std.testing.expect(adv_opt != null);
    defer alloc.free(adv_opt.?);

    // Should detect trajectory and mention cycle or recap
    try std.testing.expect(std.mem.indexOf(u8, adv_opt.?, "[Watchdog Checkpoint & Recap (Act 3)]") != null);
    try std.testing.expect(std.mem.indexOf(u8, adv_opt.?, "file_read → grep → file_read") != null);
}

var test_decision_calls: usize = 0;
var test_last_decision_ctx: DecisionContext = .{
    .act_id = 0,
    .elapsed_s = 0,
    .timeout_s = 0,
    .action_desc = "",
    .log_tail = "",
};

fn testStaleDecisionFn(ctx: DecisionContext) TimeoutDecision {
    test_decision_calls += 1;
    test_last_decision_ctx = ctx;
    var dec = TimeoutDecision{ .should_kill = true };
    const msg = "stale stream";
    @memcpy(dec.reason_buf[0..msg.len], msg);
    dec.reason_len = msg.len;
    return dec;
}

test "Watchdog: active .calling_llm stream auto-extends up to 3 times; stale stream consults decision_fn" {
    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var coord = act_queue.ActCoordinator.init(alloc);
    defer coord.deinit();

    var dog = Watchdog.init(alloc, io, coord, .{
        .act_timeout_secs = 1,
        .verbose_stderr = false,
    });
    defer dog.deinit();

    test_decision_calls = 0;
    dog.decision_fn = &testStaleDecisionFn;

    coord.resetTurn();
    coord.updateStatus(1, .calling_llm, "llm call");
    coord.recordStreamProgress(.think, 128, "reasoning chunk");

    const state = coord.getMonitorState();
    // Extensions 1, 2, and 3 auto-extend without invoking decision_fn or timing out.
    dog.consultAndApplyTimeoutDecision(state, 120, 120);
    try std.testing.expect(!coord.isTimedOut());
    try std.testing.expectEqual(@as(usize, 1), dog.extension_count);
    try std.testing.expectEqual(@as(u32, 180), dog.current_act_timeout_s);
    try std.testing.expectEqual(@as(usize, 0), test_decision_calls);

    dog.consultAndApplyTimeoutDecision(state, 180, 180);
    dog.consultAndApplyTimeoutDecision(state, 240, 240);
    try std.testing.expect(!coord.isTimedOut());
    try std.testing.expectEqual(@as(usize, 3), dog.extension_count);
    try std.testing.expectEqual(@as(usize, 0), test_decision_calls);

    // 4th hit exceeds the 3-extension streaming grace and consults decision_fn with streaming metadata.
    dog.consultAndApplyTimeoutDecision(state, 300, 300);
    try std.testing.expectEqual(@as(usize, 1), test_decision_calls);
    try std.testing.expect(test_last_decision_ctx.streaming_active);
    try std.testing.expectEqual(@as(u64, 128), test_last_decision_ctx.stream_think_bytes);
    try std.testing.expect(coord.isTimedOut());

    // Stale stream (>10s old) bypasses grace immediately and reports streaming_active=false.
    signals.setInterrupted(false);
    coord.updateStatus(2, .calling_llm, "llm call 2");
    coord.recordStreamProgress(.tool, 64, "{\"cmd\":\"ls\"}");
    coord.last_stream_chunk_ms.store(utils.milliTimestamp() - 15_000, .release);
    dog.extension_count = 0;
    test_decision_calls = 0;
    dog.consultAndApplyTimeoutDecision(coord.getMonitorState(), 120, 120);
    try std.testing.expectEqual(@as(usize, 1), test_decision_calls);
    try std.testing.expect(!test_last_decision_ctx.streaming_active);
    try std.testing.expectEqual(@as(u64, 64), test_last_decision_ctx.stream_tool_bytes);
    try std.testing.expect(coord.isTimedOut());
}
