//! Turn execution logic for AgentLoop.
//!
//! Decomposes turn execution (executeTurnWorker) into distinct lifecycle phases:
//! - prepareTurnState: initial metrics reset, user message injection, plan restore, tool definition filtering
//! - handleActError: classified error handling (interrupted/timeout, auth, rate limit/503 backoff, context window compaction)
//! - flushActProgress: delta file snapshot flushing and plan progress tracking
//! - executeTurnWorker: resilient act loop coordinating steps and recovery

const std = @import("std");
const proto = @import("../protocol.zig");
const utils = @import("../utils.zig");
const signals = @import("../signals.zig");
const main = @import("../../main.zig");
const tools_mod = @import("../../tooling/registry.zig");
const snapshot_mod = @import("../snapshot.zig");
const journal_mod = @import("../journal.zig");
const task_manager_mod = @import("../task/manager.zig");
const task_retention_mod = @import("../task/retention.zig");
const prompts_mod = @import("../prompts.zig");
const image_attach_tool = @import("../../tools/image_attach.zig");
const hooks_mod = @import("../hooks.zig");
const act_queue = @import("../act_queue.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;

pub fn nextActAttempt(current: usize) usize {
    // PSEUDOCODE:
    // 1. Start each Act at attempt one.
    // 2. Increment for every provider/recovery attempt while preserving Act identity.
    return if (current == 0) 1 else current + 1;
}

/// Maximum retries on rate limit.
pub const MAX_RATE_LIMIT_RETRIES = 12;
/// Initial delay on rate limit (seconds).
pub const RATE_LIMIT_BASE_DELAY_S: u64 = 5;
/// Maximum backoff on rate limit (seconds).
pub const RATE_LIMIT_MAX_BACKOFF_S: u64 = 120;

/// Context passed to the worker thread.
pub const TurnWorkerContext = struct {
    agent: *AgentLoop,
    user_text: []const u8,
    images: []const proto.ImageBlock,
    text_cb: ?*const fn ([]const u8) void,
    think_cb: ?*const fn ([]const u8) void,
    result: anyerror!proto.TurnResult = error.Unexpected,
};

/// Entry point function for std.Thread.spawn running the turn worker.
pub fn turnWorkerThreadEntry(ctx: *TurnWorkerContext) void {
    ctx.result = ctx.agent.executeTurnWorker(
        ctx.user_text,
        ctx.images,
        ctx.text_cb,
        ctx.think_cb,
    );
}

/// Action to take after an act error occurs.
pub const ActErrorResolution = enum {
    retry_act,
    next_act,
    fail_turn,
    fail_rate_limited,
    fail_provider_unavailable,
    stop_turn,
};

fn resetTurnMetrics(self: *AgentLoop, user_text: []const u8) void {
    self.last_turn_acts = 0;
    self.last_turn_completion_tokens = 0;
    self.last_generation_stop = .missing_terminal_event;
    self.last_response_validity = .empty;
    self.last_agent_decision = .request_continuation;
    self.last_step_outcome = .final_answer;
    self.response_recovery_budget = .{};
    self.turn_recovery_attempts = 0;
    if (self.last_agent_message) |old| {
        self.alloc.free(old);
        self.last_agent_message = null;
    }
    self.last_turn_outcome = .completed;
    self.current_act_attempt = 0;
    self.last_recovery_class = null;
    self.last_failure_reason = null;
    self.role_fix_attempts = 0;
    self.max_tokens_continues = 0;
    self.stop_sequence_continues = 0;
    self.last_act_failed = false;
    self.last_act_kind = .none;
    self.consecutive_mutations = 0;
    self.act_terminal = null;
    self.js_retry_count = 0;
    self.clearTurnToolRecords();
    self.consecutive_dup_tool_count = 0;
    self.consecutive_readonly_count = 0;
    self.action_loop_tripped = false;
    self.last_act_gen_ms = 0;
    self.last_act_started_ms = 0;
    self.last_act_exec_ms = 0;
    self.tool_seq_this_act = 0;
    self.plan.resetTurn();
    self.current_user_request = user_text;
    self.plan.tryRestoreFromStore(user_text);
}

test "same-Act attempt identity increments monotonically" {
    try std.testing.expectEqual(@as(usize, 1), nextActAttempt(0));
    try std.testing.expectEqual(@as(usize, 2), nextActAttempt(1));
    try std.testing.expectEqual(@as(usize, 3), nextActAttempt(2));
}

fn resolveTurnToolDefinitions(
    self: *AgentLoop,
    turn_alloc: std.mem.Allocator,
    user_text: []const u8,
) []const proto.ToolDefinition {
    return resolveTurnToolDefinitionsInner(self, turn_alloc, user_text, tools_mod.isDeferredToolsEnabled());
}

/// Resolve the tool list sent to the model for this act.
///
/// PSEUDOCODE:
/// 1. In `.codeact` mode the native tool list stays empty (mini.* API is static).
/// 2. In deferred mode send essential tools + `tool_search` + promoted tools only
///    (`.tools` still drops `codeact`; `.auto` keeps it), so the sent list is
///    cache-stable and independent of MCP tool count.
/// 3. In legacy mode fall back to the eager keyword-filtered list.
/// 4. Under a plan, promote the hinted tool instead of dropping the rest
///    (deferred mode) or keep the legacy drop-filter (legacy mode).
pub fn resolveTurnToolDefinitionsInner(
    self: *AgentLoop,
    turn_alloc: std.mem.Allocator,
    user_text: []const u8,
    deferred: bool,
) []const proto.ToolDefinition {
    var raw_tool_defs = computeRawToolDefs(self, turn_alloc, user_text, deferred);

    if (self.plan.getToolHint()) |hint| {
        if (deferred) {
            // Promote the hinted tool, then rebuild the list once. This must
            // NOT recurse into the resolver: `promoteTool` is a no-op for
            // essential tools (e.g. `bash`), so `getToolHint()` keeps returning
            // the hint and the rebuild recursed until stack overflow (the crash
            // surfaced as a fault inside `std.process.Environ.get`).
            tools_mod.promoteTool(hint);
            raw_tool_defs = computeRawToolDefs(self, turn_alloc, user_text, true);
        }
        return tools_mod.filterDefinitionsForPlan(turn_alloc, raw_tool_defs, hint);
    }
    return raw_tool_defs;
}

/// Build the unfiltered tool list for this act. Split out of
/// `resolveTurnToolDefinitionsInner` so the plan-hint path can rebuild the list
/// after promoting a tool without recursing back through the hint logic.
fn computeRawToolDefs(
    self: *AgentLoop,
    turn_alloc: std.mem.Allocator,
    user_text: []const u8,
    deferred: bool,
) []const proto.ToolDefinition {
    return switch (self.config.execution_mode) {
        .codeact => blk: {
            var list = std.ArrayListUnmanaged(proto.ToolDefinition).empty;
            for (&tools_mod.definitions) |td| {
                if (std.mem.eql(u8, td.name, "codeact") and tools_mod.isPermitted(td.name)) {
                    list.append(turn_alloc, td) catch {};
                    break;
                }
            }
            break :blk list.items;
        },
        .tools => blk: {
            const src: []const proto.ToolDefinition = if (deferred)
                tools_mod.resolveDeferredTools(turn_alloc)
            else
                tools_mod.getRelevantDefinitions(turn_alloc, user_text);
            var list = std.ArrayListUnmanaged(proto.ToolDefinition).empty;
            for (src) |td| {
                if (!std.mem.eql(u8, td.name, "codeact")) {
                    list.append(turn_alloc, td) catch {};
                }
            }
            break :blk list.items;
        },
        .auto => if (deferred)
            tools_mod.resolveDeferredTools(turn_alloc)
        else
            tools_mod.getRelevantDefinitions(turn_alloc, user_text),
    };
}

/// Collects the session-level identity for `session_started` (RFC 002 G3).
///
/// `cwd_buf` is a parameter, not a local, so the returned slice stays valid
/// after this function returns: `SessionInfo.cwd` is a `[]const u8` (a pointer),
/// and journalling happens in the caller's frame. A local buffer here produced
/// a slice into a dead stack frame, which `std.json` then emitted as an array of
/// numbers because the reused bytes were not valid UTF-8 (mini#62).
fn sessionInfo(self: *AgentLoop, cwd_buf: *[std.fs.max_path_bytes]u8) journal_mod.SessionInfo {
    return .{
        .cwd = journal_mod.ActJournal.processCwd(cwd_buf),
        .backend = self.backend.name(),
        .model = self.backend.model(),
        .protocol = @tagName(self.backend.client.resolveActiveProtocol()),
        // Reported from the explicit SessionMode resolved by main.zig; inferring
        // it from `isatty(0)` mislabelled `--single <file>` runs as `repl` on TTYs.
        .mode = @tagName(self.session_mode),
    };
}

fn ensureJournalAndSnapshotTracker(self: *AgentLoop) void {
    if (self.journal == null) {
        var path_buf: [512]u8 = undefined;
        const journal_path = blk: {
            if (utils.getEnvSlice("MINI_HOME")) |mh| {
                if (mh.len > 0) break :blk std.fmt.bufPrint(&path_buf, "{s}/sessions/journal_{d}.jsonl", .{ mh, std.c.getpid() }) catch "/tmp/mini_journal.jsonl";
            }
            const home_dir = utils.getEnvSlice("HOME") orelse ".";
            break :blk std.fmt.bufPrint(&path_buf, "{s}/.mini/sessions/journal_{d}.jsonl", .{ home_dir, std.c.getpid() }) catch "/tmp/mini_journal.jsonl";
        };
        self.journal = journal_mod.ActJournal.init(self.alloc, self.io, journal_path) catch null;

        // RFC 002 G3: the session identity columns (backend/model/protocol/mode)
        // had no source anywhere in the journal, so the metrics `session` table
        // would have been permanently NULL. Emitted once, right after init.
        if (self.journal) |*j| {
            // Install the sink BEFORE emitting session_started: the mirror only
            // sees events appended after setMirror, so the other order loses the
            // session row and leaves the `session` table permanently empty.
            self.metrics_sink = main.metrics_mod.sink.Sink.init(self.alloc, self.io);
            if (self.metrics_sink) |*s| {
                s.journal = j;
                j.setMirror(s.handle());
            }
            // The buffer lives in this frame, which outlives the call that
            // serialises `SessionInfo` — see sessionInfo() for why that matters.
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            j.recordSessionStarted(self.io, sessionInfo(self, &cwd_buf));
        }
    }

    if (self.snapshot_tracker == null) {
        self.snapshot_tracker = snapshot_mod.SnapshotTracker.init(self.alloc, self.io, &self.cas, if (self.journal != null) &self.journal.? else null);
        snapshot_mod.setTracker(if (self.snapshot_tracker != null) &self.snapshot_tracker.? else null);
    }
}

/// Lazily initializes the durable task manager (RFC-030).
/// Root dir: $MINI_HOME/tasks/<project_hash> (default ~/.mini/tasks/...).
fn ensureTaskManager(self: *AgentLoop) void {
    if (self.task_mgr != null) return;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cur_cwd = if (std.c.getcwd(&cwd_buf, cwd_buf.len)) |ptr| std.mem.sliceTo(ptr, 0) else ".";
    const prj_hash = std.hash.Fnv1a_64.hash(cur_cwd);
    var base_buf: [512]u8 = undefined;
    const tasks_base: []const u8 = blk: {
        if (utils.getEnvSlice("MINI_HOME")) |mh| break :blk std.fmt.bufPrint(&base_buf, "{s}/tasks", .{mh}) catch "/tmp/mini_tasks";
        const home_dir = utils.getEnvSlice("HOME") orelse ".";
        break :blk std.fmt.bufPrint(&base_buf, "{s}/.mini/tasks", .{home_dir}) catch "/tmp/mini_tasks";
    };
    const base_dir = std.fmt.allocPrint(self.alloc, "{s}/{x}", .{ tasks_base, prj_hash }) catch return;
    defer self.alloc.free(base_dir);
    self.task_mgr = task_manager_mod.TaskManager.init(self.alloc, self.io, base_dir) catch null;
    // RFC-030 §4.6: GC expired terminal task dirs (default 14 days).
    if (self.task_mgr != null) {
        task_retention_mod.applyRetention(self.alloc, self.io, base_dir, 14) catch {};
        // #86: tasks.jsonl is append-only — every status change adds a line,
        // and `TaskStore.compact()` folds it to the latest record per task_id.
        // That fold existed but had NO production caller, so the file only
        // ever grew. Retention above removes task *directories*; it never
        // touched this file.
        //
        // Measured on this agent workspace: 22,898 lines / 7.02 MB / 594
        // tasks (avg 38.5 records per task, max 1,185). Parsing all of it
        // costs ~255 ms on every turn start, and `countLines` alone 13 ms.
        // The growth is unbounded, so the cost per turn creeps upward for the
        // life of a project.
        //
        // The gate (512 KiB) keeps the amortisation sane: below it the file
        // is small enough that the surplus is harmless, and each rewrite only
        // happens once the append-only growth has paid for it many times over.
        _ = self.task_mgr.?.store.compactIfAbove(self.io, 512 * 1024) catch false;
    }
}

/// Initializes turn metrics, appends the user query, restores plans, and retrieves filtered tool definitions.
pub fn prepareTurnState(
    self: *AgentLoop,
    turn_alloc: std.mem.Allocator,
    user_text: []const u8,
    images: []const proto.ImageBlock,
) ![]const proto.ToolDefinition {
    self.history.markActiveTurnStart();
    if (images.len > 0) {
        try self.history.addUserWithImages(user_text, images);
    } else {
        try self.history.addUser(user_text);
    }

    resetTurnMetrics(self, user_text);
    const tool_defs = resolveTurnToolDefinitions(self, turn_alloc, user_text);
    ensureJournalAndSnapshotTracker(self);
    // RFC-030: start the durable task + persist the user prompt as delta 0.
    ensureTaskManager(self);
    if (self.task_mgr) |tm| {
        tm.ensureTask(self.io, user_text);
        tm.appendActDelta(self.io, &self.history);
    }
    return tool_defs;
}

/// Flushes all mini.write/patch/sh snapshots and writes completion record to journal.
fn flushSnapshotsAndJournal(self: *AgentLoop, act_id: usize) void {
    // PSEUDOCODE:
    // 1. Flush snapshot tracker if there are tracked files
    // 2. Record act completion in journal if no file delta was recorded
    var recorded_delta = false;
    if (self.snapshot_tracker) |*t| {
        if (t.tracked.items.len > 0) {
            t.flush(act_id, .{
                .stop_reason = self.last_stop_reason,
                .generation_stop = @tagName(self.last_generation_stop),
                .response_validity = @tagName(self.last_response_validity),
                .agent_decision = @tagName(self.last_agent_decision),
                .recovery_class = if (self.last_recovery_class) |class| @tagName(class) else null,
                .attempt = self.current_act_attempt,
                .usage = self.last_act_usage,
                .context_tokens = self.last_act_context_tokens,
                .gen_ms = self.last_act_gen_ms,
                .exec_ms = self.last_act_exec_ms,
                .started_ms = self.last_act_started_ms,
            });
            recorded_delta = true;
        }
        t.reset();
    }
    if (!recorded_delta) {
        if (self.journal) |*j| {
            j.recordActComplete(self.io, act_id, .{
                .act_id = act_id,
                .file_snapshots = &.{},
                .stop_reason = self.last_stop_reason,
                .generation_stop = @tagName(self.last_generation_stop),
                .response_validity = @tagName(self.last_response_validity),
                .agent_decision = @tagName(self.last_agent_decision),
                .recovery_class = if (self.last_recovery_class) |class| @tagName(class) else null,
                .attempt = self.current_act_attempt,
                .usage = self.last_act_usage,
                .context_tokens = self.last_act_context_tokens,
                .gen_ms = self.last_act_gen_ms,
                .exec_ms = self.last_act_exec_ms,
                .started_ms = self.last_act_started_ms,
            }) catch {};
        }
    }
}

/// Builds progress summary string from modified files and recent unique tool invocations.
fn buildActProgressSummary(self: *AgentLoop, alloc: std.mem.Allocator) ![]u8 {
    // PSEUDOCODE:
    // 1. Append modified files
    // 2. Deduplicate and append up to 5 most recent tool names
    // 3. Return owned slice
    var pb = std.ArrayListUnmanaged(u8).empty;
    errdefer pb.deinit(alloc);

    if (self.snapshot_tracker) |*t| {
        for (t.tracked.items) |tf| {
            if (tf.previous_content_hash) |_| {
                const line = try std.fmt.allocPrint(alloc, "Modified: {s}\n", .{tf.path});
                defer alloc.free(line);
                pb.appendSlice(alloc, line) catch {};
            }
        }
        t.reset();
    }

    if (self.turn_tool_records.items.len > 0) {
        var seen_tools: [5][]const u8 = undefined;
        var seen_count: usize = 0;
        const limit = @min(self.turn_tool_records.items.len, 5);
        for (self.turn_tool_records.items[self.turn_tool_records.items.len - limit ..]) |rec| {
            var is_dup = false;
            for (seen_tools[0..seen_count]) |st| {
                if (std.mem.eql(u8, st, rec.name)) {
                    is_dup = true;
                    break;
                }
            }
            if (is_dup) continue;
            if (seen_count < seen_tools.len) {
                seen_tools[seen_count] = rec.name;
                seen_count += 1;
            }
            const line = try std.fmt.allocPrint(alloc, "Tool: {s}\n", .{rec.name});
            defer alloc.free(line);
            pb.appendSlice(alloc, line) catch {};
        }
    }

    return pb.toOwnedSlice(alloc);
}

/// Flushes tracked file snapshots, records act completion in journal, and summarizes progress into plan state.
pub fn flushActProgress(self: *AgentLoop, act_id: usize) !void {
    // PSEUDOCODE:
    // 1. Flush snapshots and journal
    // 2. Build progress summary and forward to plan state
    flushSnapshotsAndJournal(self, act_id);
    const summary = try buildActProgressSummary(self, self.alloc);
    defer self.alloc.free(summary);
    self.plan.updateProgress(summary);
}

/// Claim the single terminal journal slot for `act_id`.
///
/// An act gets exactly one of `act_completed` / `act_failed` / `act_cancelled`,
/// but interrupt handling has three entry points and they can run in sequence:
/// `handleInterruptedActError()` (the `error.Interrupted` path) journals first,
/// then the `.cancel` transition reaches `runActRetryLoop()` and would journal
/// again. `claimed` is the last act id that already has a terminal event, so the
/// first caller wins and later callers become no-ops (issue #30).
///
/// Kept as a free function so it is unit-testable without an `AgentLoop`.
pub fn claimActTerminal(claimed: *?usize, act_id: usize) bool {
    if (claimed.*) |done| {
        if (done == act_id) return false;
    }
    claimed.* = act_id;
    return true;
}

/// Journal description for a dangling act closed on interrupt/termination (ISSUE-09).
pub fn cancelEventDescription(is_terminating: bool) []const u8 {
    // PSEUDOCODE: Return distinct reason for SIGTERM/SIGHUP vs interactive SIGINT.
    return if (is_terminating)
        "Act cancelled (terminated by SIGTERM)"
    else
        "Act cancelled (interrupted by user SIGINT)";
}

/// Close an act in the journal if it has no terminal event yet. Idempotent.
pub fn closeActIfDangling(self: *AgentLoop, act_id: usize) void {
    if (!claimActTerminal(&self.act_terminal, act_id)) return;
    const j = if (self.journal) |*jp| jp else return;
    j.recordEvent(self.io, act_id, .act_cancelled, cancelEventDescription(signals.isTerminating())) catch {};
}

fn watchdogErrorName(cause: act_queue.WatchdogKillCause) []const u8 {
    return switch (cause) {
        .hard_timeout => "WatchdogTimeout",
        .supervisor_kill => "SupervisorAbort",
        .extension_limit => "WatchdogExtensionLimit",
    };
}

fn watchdogEventDescription(cause: act_queue.WatchdogKillCause) []const u8 {
    return switch (cause) {
        .hard_timeout => "Act killed by Watchdog (timeout)",
        .supervisor_kill => "Act killed by Watchdog supervisor decision",
        .extension_limit => "Act killed by Watchdog (max extensions reached)",
    };
}

/// Notice printed when an act is interrupted. SIGTERM/SIGHUP is a termination
/// request, not an interactive cancel, so it must not say "Ctrl+C" (ISSUE-09).
pub fn interruptNoticeMessage(is_terminating: bool) []const u8 {
    // PSEUDOCODE: Distinguish termination signal from interactive Ctrl+C.
    return if (is_terminating) "[Stopped by SIGTERM]" else "[Stopped by user (Ctrl+C)]";
}

fn handleInterruptedActError(self: *AgentLoop, act_id: usize) !ActErrorResolution {
    // PSEUDOCODE:
    // 1. Both interrupt flavours (watchdog KILL, user Ctrl+C) must close the
    //    act in the journal — otherwise `act_started` is left dangling (#30).
    // 2. Watchdog path: distinguish hard timeout vs supervisor LLM KILL vs
    //    extension cap in journal `error_name` (#73), feed reason to next act.
    // 3. User path: stop the turn, printing a notice that reflects whether the
    //    stop came from SIGTERM/SIGHUP or from an interactive Ctrl+C (ISSUE-09).
    if (self.coordinator.isTimedOut()) {
        const kill_cause = self.coordinator.popPendingTimeoutCause();
        const timeout_ctx = self.coordinator.popPendingTimeoutContext();
        defer if (timeout_ctx) |ctx| self.alloc.free(ctx);
        const reason = if (timeout_ctx) |ctx| ctx else "Action timed out and was killed by Watchdog";

        if (main.ui_repl.current_renderer) |r| {
            r.stopWaiting();
            if (r.is_thinking) r.endThinking();
            r.clearInplaceLine();
            r.ensureNewline();
            r.write(switch (kill_cause) {
                .supervisor_kill => " \x1b[31m[Watchdog: Action terminated by supervisor decision]\x1b[0m\n",
                .extension_limit => " \x1b[31m[Watchdog Timeout: Max extensions reached]\x1b[0m\n",
                .hard_timeout => " \x1b[31m[Watchdog Timeout: Action terminated]\x1b[0m\n",
            });
        } else {
            main.stderrPrint("\n\x1b[31m[{s}: {s}]\x1b[0m\n", .{ watchdogEventDescription(kill_cause), reason });
        }
        signals.setInterrupted(false);
        self.coordinator.setTimedOut(false);
        self.last_act_failed = true;

        // Close the act before the reason is consumed by the next act. Marked
        // via `act_terminal` so the `.cancel` transition that follows
        // does not write a second terminal event for the same act.
        if (claimActTerminal(&self.act_terminal, act_id)) {
            if (self.journal) |*j| {
                j.recordError(self.io, act_id, .act_cancelled, watchdogEventDescription(kill_cause), .{
                    .backend = self.backend.name(),
                    .model = self.backend.model(),
                    .error_name = watchdogErrorName(kill_cause),
                    .attempt = self.current_act_attempt,
                    .raw_snippet = reason,
                }) catch {};
            }
        }

        const err_msg = try std.fmt.allocPrint(self.alloc, prompts_mod.watchdog_timeout_fmt, .{reason});
        defer self.alloc.free(err_msg);
        try self.history.addSystemEventObservation(err_msg);
        self.coordinator.finishAct(act_id, false);
        return .next_act;
    }

    const notice = interruptNoticeMessage(signals.isTerminating());
    if (main.ui_repl.current_renderer) |r| {
        r.stopWaiting();
        if (r.is_thinking) r.endThinking();
        r.clearInplaceLine();
        r.ensureNewline();
        var notice_buf: [64]u8 = undefined;
        const formatted = std.fmt.bufPrint(&notice_buf, " \x1b[33m{s}\x1b[0m\n", .{notice}) catch " [Stopped]\n";
        r.write(formatted);
    } else {
        main.stderrPrint("\n\x1b[33m{s}\x1b[0m\n", .{notice});
    }
    self.last_act_failed = true;
    closeActIfDangling(self, act_id);
    self.coordinator.finishAct(act_id, false);
    return .stop_turn;
}

fn handleAuthActError(self: *AgentLoop, act_id: usize, e: anyerror) ActErrorResolution {
    if (main.ui_repl.current_renderer) |r| {
        r.showBackendError(self.last_backend_http_code, self.last_backend_raw_error);
    } else {
        AgentLoop.printRawBackendResponse(self.last_backend_raw_error, self.last_backend_http_code);
    }
    main.stderrPrint("\n\x1b[31m[agent] ⛔ Backend authentication/permission error (HTTP {d})! Please check API key or account.\x1b[0m\n", .{self.last_backend_http_code});
    if (self.journal) |*j| j.recordError(self.io, act_id, .act_failed, "Backend authentication/permission error — abort", .{
        .backend = self.backend.name(),
        .model = self.backend.model(),
        .error_name = @errorName(e),
        .http_code = self.last_backend_http_code,
        .attempt = self.current_act_attempt,
        .raw_snippet = self.last_backend_raw_error,
    }) catch {};
    self.last_generation_stop = .provider_error;
    self.last_step_outcome = .provider_failure;
    self.last_turn_outcome = .failed;
    return .fail_turn;
}

fn recordThrottledJournal(self: *AgentLoop, act_id: usize, e: anyerror) void {
    if (self.journal) |*j| {
        const is_rate_limit = (e == error.LLMRateLimitExceeded);
        const ev_type: journal_mod.ActEventType = if (is_rate_limit) .llm_call_throttled else .llm_provider_error;
        const desc = if (is_rate_limit) "Rate limit (429) from backend" else "Backend error (5xx / provider unavailable)";
        j.recordError(self.io, act_id, ev_type, desc, .{
            .backend = self.backend.name(),
            .model = self.backend.model(),
            .error_name = @errorName(e),
            .http_code = self.last_backend_http_code,
            .attempt = self.current_act_attempt,
            .raw_snippet = self.last_backend_raw_error,
        }) catch {};
    }
}

fn exhaustedActErrorResolution(e: anyerror) ActErrorResolution {
    // PSEUDOCODE:
    // 1. Preserve the exhausted backend category for ACP mapping.
    // 2. Do not collapse rate limiting into generic provider failure.
    return if (e == error.LLMRateLimitExceeded) .fail_rate_limited else .fail_provider_unavailable;
}

fn handleThrottledActError(
    self: *AgentLoop,
    act_id: usize,
    e: anyerror,
    try_count: *usize,
    rate_limit_retries: *usize,
    history_len: usize,
) !ActErrorResolution {
    if (main.ui_repl.current_renderer) |r| {
        r.showBackendThrottled(self.last_backend_http_code, self.last_backend_raw_error);
    } else {
        AgentLoop.printRawBackendResponse(self.last_backend_raw_error, self.last_backend_http_code);
    }
    recordThrottledJournal(self, act_id, e);

    rate_limit_retries.* += 1;
    if (rate_limit_retries.* > MAX_RATE_LIMIT_RETRIES) {
        if (main.ui_repl.current_renderer) |r| r.clearInplaceLine();
        main.stderrPrint("\n\x1b[31m[agent] ⛔ Retried {d} times but backend still reported rate limit / 503 error. Terminating task.\x1b[0m\n", .{MAX_RATE_LIMIT_RETRIES});
        self.last_generation_stop = .provider_error;
        self.last_step_outcome = .provider_failure;
        self.last_turn_outcome = .failed;
        return exhaustedActErrorResolution(e);
    }

    const raw_backoff: u64 = (@as(u64, 1) << @as(u6, @intCast(rate_limit_retries.*))) * 2;
    const backoff_s: u64 = @min(raw_backoff, RATE_LIMIT_MAX_BACKOFF_S);

    if (main.ui_repl.current_renderer) |r| {
        try r.waitRetryCountdown(self.io, backoff_s, rate_limit_retries.*, MAX_RATE_LIMIT_RETRIES);
    } else {
        main.stderrPrint("[agent] ⚠ Rate limit / 503 (attempt {d}/{d})! Retrying in {d}s...\n", .{ rate_limit_retries.*, MAX_RATE_LIMIT_RETRIES, backoff_s });
        std.Io.sleep(self.io, std.Io.Duration.fromSeconds(@intCast(backoff_s)), .awake) catch {};
    }

    if (self.history.last_compaction_act_id < act_id) {
        self.history.truncate(history_len);
    }
    if (try_count.* > 0) try_count.* -= 1;
    return .retry_act;
}

fn handleContextExceededActError(
    self: *AgentLoop,
    act_id: usize,
    e: anyerror,
    try_count: *usize,
    max_retries: usize,
    history_len: usize,
) !ActErrorResolution {
    if (main.ui_repl.current_renderer) |r| {
        r.showBackendError(self.last_backend_http_code, self.last_backend_raw_error);
    } else {
        AgentLoop.printRawBackendResponse(self.last_backend_raw_error, self.last_backend_http_code);
    }
    if (try_count.* >= max_retries) {
        main.stderrPrint("\n\x1b[31m[agent] ⛔ Cannot compact context further after {d} attempts. Terminating process: {s}\x1b[0m\n", .{ max_retries + 1, @errorName(e) });
        if (self.journal) |*j| j.recordError(self.io, act_id, .act_failed, "Context overflow cannot be compacted further — abort", .{
            .backend = self.backend.name(),
            .model = self.backend.model(),
            .error_name = @errorName(e),
            .http_code = self.last_backend_http_code,
            .attempt = try_count.* + 1,
            .raw_snippet = self.last_backend_raw_error,
        }) catch {};
        self.last_generation_stop = .provider_error;
        self.last_step_outcome = .provider_failure;
        self.last_turn_outcome = .failed;
        return .fail_turn;
    }

    main.stderrPrint("\n\x1b[33m[agent] ⚠️ Model reported exceeding context limit (HTTP 400)! Performing emergency MemAct compaction (attempt {d}/{d})...\x1b[0m\n", .{ try_count.* + 1, max_retries + 1 });
    if (self.journal) |*j| j.recordError(self.io, act_id, .llm_context_overflow, "Model reported context overflow — emergency MemAct compaction", .{
        .backend = self.backend.name(),
        .model = self.backend.model(),
        .error_name = @errorName(e),
        .http_code = self.last_backend_http_code,
        .attempt = try_count.* + 1,
        .raw_snippet = self.last_backend_raw_error,
    }) catch {};

    self.compactContext(act_id) catch {
        self.history.compact();
    };

    if (self.history.last_compaction_act_id < act_id) {
        self.history.truncate(history_len);
    }
    return .retry_act;
}

fn renderActErrorUI(self: *AgentLoop) void {
    if (self.last_backend_raw_error != null and self.last_backend_http_code >= 400) {
        if (main.ui_repl.current_renderer) |r| {
            r.showBackendError(self.last_backend_http_code, self.last_backend_raw_error);
        } else {
            AgentLoop.printRawBackendResponse(self.last_backend_raw_error, self.last_backend_http_code);
        }
    } else if (main.ui_repl.current_renderer) |r| {
        r.stopWaiting();
        if (r.is_thinking) r.endThinking();
        r.ensureNewline();
    }
}

fn handleTerminalActError(self: *AgentLoop, act_id: usize, e: anyerror, max_retries: usize, history_len: usize) ActErrorResolution {
    main.stderrPrint("\n[agent] Act {d} failed {d} consecutive times. Terminating process: {s}\n", .{ act_id, max_retries + 1, @errorName(e) });
    if (self.journal) |*j| j.recordError(self.io, act_id, .act_failed, "Act terminal error — abort", .{
        .backend = self.backend.name(),
        .model = self.backend.model(),
        .error_name = @errorName(e),
        .http_code = self.last_backend_http_code,
        .attempt = max_retries + 1,
        .raw_snippet = self.last_backend_raw_error,
    }) catch {};
    if (self.history.last_compaction_act_id < act_id) {
        self.history.truncate(history_len);
        if (self.journal) |*j| j.recordEvent(self.io, act_id, .rollback_completed, "Rollback state due to terminal error") catch {};
    }
    self.last_generation_stop = .provider_error;
    self.last_step_outcome = .provider_failure;
    self.last_turn_outcome = .failed;
    return .fail_turn;
}

fn handleGenericActError(
    self: *AgentLoop,
    act_id: usize,
    e: anyerror,
    try_count: *usize,
    max_retries: usize,
    history_len: usize,
) !ActErrorResolution {
    renderActErrorUI(self);

    if (try_count.* == max_retries) {
        return handleTerminalActError(self, act_id, e, max_retries, history_len);
    }

    main.stderrPrint("\n[agent] Act {d} encountered an issue ({s}). Rolling back (attempt {d}/{d})...\n", .{ act_id, @errorName(e), try_count.* + 1, max_retries });

    if (self.journal) |*j| j.recordError(self.io, act_id, .act_failed, "Act error — rollback & retry", .{
        .backend = self.backend.name(),
        .model = self.backend.model(),
        .error_name = @errorName(e),
        .http_code = self.last_backend_http_code,
        .attempt = try_count.* + 1,
        .raw_snippet = self.last_backend_raw_error,
    }) catch {};

    if (self.history.last_compaction_act_id < act_id) {
        self.history.truncate(history_len);
        try self.history.addSystemErrorObservation(@errorName(e));
        if (self.journal) |*j| j.recordEvent(self.io, act_id, .rollback_completed, "Rollback state due to error") catch {};
    } else {
        main.stderrPrint("[agent] Cannot rollback because memory compaction checkpoint has passed.\n", .{});
        self.last_generation_stop = .provider_error;
        self.last_step_outcome = .provider_failure;
        self.last_turn_outcome = .failed;
        return .fail_turn;
    }
    return .retry_act;
}

/// True for errors that are transient transport failures: the LLM proxy or
/// provider is temporarily unreachable. Such errors must share the rate-limit
/// backoff budget instead of the generic immediate-retry budget — retrying them
/// in a tight loop almost never helps (the peer is still down) and produced
/// retry storms (4 acts failing within the same second, seen in session
/// journals; PR #23).
///
/// `ConnectTimeout` belongs here too: it is the connect probe's own budget
/// expiry (lib/http_request.zig::probeIpv4Reachable) — the peer did not answer
/// within the connect budget — but it used to fall through to the generic
/// handler, which rolls back and retries *immediately* with no backoff (#26).
pub fn isTransientTransportError(e: anyerror) bool {
    return switch (e) {
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.EndOfStream,
        error.ConnectTimeout,
        => true,
        else => false,
    };
}

/// Dispatches classified error handling during act loop execution.
pub fn handleActError(
    self: *AgentLoop,
    act_id: usize,
    e: anyerror,
    try_count: *usize,
    max_retries: usize,
    rate_limit_retries: *usize,
    history_len: usize,
) !ActErrorResolution {
    switch (e) {
        error.Interrupted => return handleInterruptedActError(self, act_id),
        error.LLMAuthenticationError => return handleAuthActError(self, act_id, e),
        error.LLMRateLimitExceeded, error.LLMProviderUnavailable => return handleThrottledActError(self, act_id, e, try_count, rate_limit_retries, history_len),
        error.LLMContextWindowExceeded => return handleContextExceededActError(self, act_id, e, try_count, max_retries, history_len),
        // Transport-level failures are transient by nature: the LLM proxy or
        // provider is temporarily unreachable. Route them through the throttled
        // handler so they get exponential backoff (2s → 4s → 8s … capped at
        // RATE_LIMIT_MAX_BACKOFF_S) and share the rate-limit retry budget
        // instead of burning the generic act-retry budget.
        else => if (isTransientTransportError(e))
            return handleThrottledActError(self, act_id, e, try_count, rate_limit_retries, history_len)
        else
            return handleGenericActError(self, act_id, e, try_count, max_retries, history_len),
    }
}

pub fn actErrorTransition(resolution: ActErrorResolution) proto.ActTransition {
    // PSEUDOCODE:
    // 1. Preserve retry/next/cancel control flow.
    // 2. Represent terminal workflow errors as typed failed turns.
    return switch (resolution) {
        .retry_act => .{ .retry_same_act = {} },
        .next_act => .{ .next_act = {} },
        .fail_turn => .{ .fail = .provider_error },
        .fail_rate_limited => .{ .fail = .rate_limit_exhausted },
        .fail_provider_unavailable => .{ .fail = .provider_unavailable },
        .stop_turn => .{ .cancel = {} },
    };
}

test "terminal Act errors become failed turns" {
    try std.testing.expect(actErrorTransition(.fail_turn) == .fail);
    try std.testing.expectEqual(proto.FailureReason.provider_error, actErrorTransition(.fail_turn).fail);
    try std.testing.expect(actErrorTransition(.stop_turn) == .cancel);
}

test "exhausted backend error keeps rate-limit versus provider cause" {
    try std.testing.expectEqual(
        ActErrorResolution.fail_rate_limited,
        exhaustedActErrorResolution(error.LLMRateLimitExceeded),
    );
    try std.testing.expectEqual(
        ActErrorResolution.fail_provider_unavailable,
        exhaustedActErrorResolution(error.LLMProviderUnavailable),
    );
}

test "terminal Act errors preserve ACP exhaustion reason" {
    try std.testing.expectEqual(
        proto.FailureReason.rate_limit_exhausted,
        actErrorTransition(.fail_rate_limited).fail,
    );
    try std.testing.expectEqual(
        proto.FailureReason.provider_unavailable,
        actErrorTransition(.fail_provider_unavailable).fail,
    );
}

test "issue26: every transient transport error shares the throttled backoff path" {
    // Guards the classification itself: if any of these ever falls back to the
    // generic handler, the act is retried immediately with no backoff and we
    // regress to the retry storm described in PR #23.
    for ([_]anyerror{
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.EndOfStream,
        // The connect probe's own budget expiry — the half of #26 that was
        // missing: it used to land in handleGenericActError (immediate retry).
        error.ConnectTimeout,
    }) |e| {
        try std.testing.expect(isTransientTransportError(e));
    }
}

test "issue26: non-transport errors are not swallowed into the backoff path" {
    // Rate limits/providers have their own branch; these must stay generic so
    // the `else` fall-through is proven to be reachable for real errors.
    try std.testing.expect(!isTransientTransportError(error.LLMRateLimitExceeded));
    try std.testing.expect(!isTransientTransportError(error.LLMProviderUnavailable));
    try std.testing.expect(!isTransientTransportError(error.LLMAuthenticationError));
    try std.testing.expect(!isTransientTransportError(error.LLMContextWindowExceeded));
    try std.testing.expect(!isTransientTransportError(error.OutOfMemory));
    try std.testing.expect(!isTransientTransportError(error.Interrupted));
}

fn executeSingleActAttempt(
    self: *AgentLoop,
    act_id: usize,
    tool_defs: []const proto.ToolDefinition,
    text_cb: ?*const fn ([]const u8) void,
    think_cb: ?*const fn ([]const u8) void,
    try_count: *usize,
    max_retries: usize,
    rate_limit_retries: *usize,
) !proto.ActTransition {
    self.current_act_attempt = nextActAttempt(self.current_act_attempt);
    self.last_act_started_ms = utils.milliTimestamp();
    if (self.journal) |*j| j.recordEvent(self.io, act_id, .act_started, "Act started") catch {};

    const transition = self.executeStep(act_id, tool_defs, text_cb, think_cb) catch |e| {
        const resolution = try handleActError(
            self,
            act_id,
            e,
            try_count,
            max_retries,
            rate_limit_retries,
            self.act_history_checkpoint,
        );
        return actErrorTransition(resolution);
    };

    rate_limit_retries.* = 0;
    if (main.ui_repl.current_renderer) |r| {
        r.resetErrorSignature();
    }

    // RFC-030: persist history delta at the act boundary (quiescent point).
    if (self.task_mgr) |tm| tm.appendActDelta(self.io, &self.history);

    if (transition == .retry_same_act) {
        // PSEUDOCODE:
        // 1. Recovery is still a completed provider attempt.
        // 2. Persist its state before retrying the same Act.
        try flushActProgress(self, act_id);
        return transition;
    }

    try flushActProgress(self, act_id);
    return transition;
}

fn runActRetryLoop(
    self: *AgentLoop,
    act_id: usize,
    tool_defs: []const proto.ToolDefinition,
    text_cb: ?*const fn ([]const u8) void,
    think_cb: ?*const fn ([]const u8) void,
    rate_limit_retries: *usize,
    max_retries: usize,
) !proto.ActTransition {
    // PSEUDOCODE:
    // 1. Drain pending recap advisory at the start of the Act before establishing checkpoint.
    // 2. Record act_history_checkpoint as the pristine baseline before any retry attempts.
    self.current_act_attempt = 0;
    if (self.coordinator.popPendingRecapAdvisory()) |advisory| {
        defer self.alloc.free(advisory);
        try self.history.addUser(advisory);
    }
    self.act_history_checkpoint = self.history.len();

    var try_count: usize = 0;
    while (try_count <= max_retries) : (try_count += 1) {
        const transition = try executeSingleActAttempt(
            self,
            act_id,
            tool_defs,
            text_cb,
            think_cb,
            &try_count,
            max_retries,
            rate_limit_retries,
        );
        switch (transition) {
            .retry_same_act => continue,
            .next_act, .complete => return transition,
            .cancel => {
                // A `.cancel` transition reaches here from three places, and only
                // one of them goes through `handleInterruptedActError()`:
                //
                //   step.zig:1244 — interrupt/timed-out observed *after* the LLM
                //                   response arrived (before parsing it)
                //   step.zig:1299 — the decision layer chose `.cancel`
                //   turn.zig (error path) — `error.Interrupted`, which *does*
                //                   journal via handleInterruptedActError()
                //
                // The two `step.zig` paths returned `.cancel` without writing any
                // journal event, so `act_started` stayed dangling exactly as in
                // #30 — the fix there only covered the error path. Close the act
                // here instead, and stay idempotent: if the error path already
                // journalled a terminal event for this act, do not write another.
                closeActIfDangling(self, act_id);
                self.history.truncate(self.act_history_checkpoint);
                return transition;
            },
            .stall, .fail => {
                self.history.truncate(self.act_history_checkpoint);
                return transition;
            },
        }
    } else {
        main.stderrPrint("\n\x1b[31m[agent] ⛔ Act {d} failed after {d} unrecoverable attempts. Terminating task.\x1b[0m\n", .{ act_id, max_retries + 1 });
        self.history.truncate(self.act_history_checkpoint);
        self.coordinator.finishAct(act_id, false);
        return proto.ActTransition{ .fail = .provider_error };
    }
}

fn terminalTaskEvent(outcome: proto.TurnOutcome) journal_mod.ActEventType {
    // PSEUDOCODE:
    // 1. Map every terminal business outcome to exactly one journal event.
    // 2. Reserve task_completed for meaningful final-answer completion.
    return switch (outcome) {
        .completed => .task_completed,
        .stalled, .blocked => .task_stalled,
        .failed => .task_failed,
        .cancelled => .task_interrupted,
    };
}

test "terminal outcomes map to one truthful task event" {
    try std.testing.expectEqual(journal_mod.ActEventType.task_completed, terminalTaskEvent(.completed));
    try std.testing.expectEqual(journal_mod.ActEventType.task_stalled, terminalTaskEvent(.stalled));
    try std.testing.expectEqual(journal_mod.ActEventType.task_stalled, terminalTaskEvent(.blocked));
    try std.testing.expectEqual(journal_mod.ActEventType.task_failed, terminalTaskEvent(.failed));
    try std.testing.expectEqual(journal_mod.ActEventType.task_interrupted, terminalTaskEvent(.cancelled));
}

test "watchdogErrorName distinguishes supervisor KILL from genuine WatchdogTimeout (#73)" {
    try std.testing.expectEqualStrings("WatchdogTimeout", watchdogErrorName(.hard_timeout));
    try std.testing.expectEqualStrings("SupervisorAbort", watchdogErrorName(.supervisor_kill));
    try std.testing.expectEqualStrings("WatchdogExtensionLimit", watchdogErrorName(.extension_limit));
    try std.testing.expect(!std.mem.eql(u8, watchdogErrorName(.supervisor_kill), watchdogErrorName(.hard_timeout)));
}

/// Concrete act execution running on Thread 3 (Act Executor).
pub fn executeTurnWorker(
    self: *AgentLoop,
    user_text: []const u8,
    images: []const proto.ImageBlock,
    text_cb: ?*const fn ([]const u8) void,
    think_cb: ?*const fn ([]const u8) void,
) !proto.TurnResult {
    loop_mod.activateTurnHooks(self);
    defer loop_mod.deactivateTurnHooks();

    image_attach_tool.clearTurnAttachments(self.alloc);

    var turn_arena = std.heap.ArenaAllocator.init(self.alloc);
    defer turn_arena.deinit();
    const turn_alloc = turn_arena.allocator();

    hooks_mod.dispatch(turn_alloc, self.io, .{ .event = "pre-prompt", .user_prompt = user_text });
    defer hooks_mod.dispatch(turn_alloc, self.io, .{ .event = "post-response", .user_prompt = user_text });

    const tool_defs = try prepareTurnState(self, turn_alloc, user_text, images);

    // In deferred mode the tool list is re-resolved at the start of
    // every act, so tools promoted by earlier acts (tool_search hits, actual
    // invocations, plan hints) become visible. The list only ever grows, so
    // the provider prompt-cache prefix stays valid.
    const deferred_mode = tools_mod.isDeferredToolsEnabled();
    var current_tool_defs = tool_defs;

    var act_id: usize = 1;
    var rate_limit_retries: usize = 0;
    const max_retries = 3;

    // Open the turn explicitly. Turns used to be inferred by counting task_*
    // events, which does not reconcile with act_id restarts (RFC 002 T2), and
    // the user prompt had no journal source at all (G8).
    const turn_index = self.turn_index;
    self.turn_index +%= 1;
    if (self.journal) |*j| j.recordTurnStarted(self.io, turn_index, user_text);
    defer if (self.journal) |*j| j.recordTurnEnded(self.io, turn_index, self.last_turn_acts);

    var final_transition: proto.ActTransition = undefined;

    while (true) : (act_id += 1) {
        self.last_turn_acts = act_id;
        self.tool_seq_this_act = 0;
        // Per-act, not per-turn: a retry of the same act re-runs its tools and
        // overwrites this, but a *fresh* act that calls no tool must report no
        // execution time rather than inheriting the previous act's (RFC 002 D2).
        self.last_act_exec_ms = 0;
        if (deferred_mode) {
            current_tool_defs = resolveTurnToolDefinitionsInner(self, turn_alloc, user_text, true);
        }
        main.beginAct(act_id);
        const transition = try runActRetryLoop(self, act_id, current_tool_defs, text_cb, think_cb, &rate_limit_retries, max_retries);
        if (self.session_path) |spath| {
            self.history.backupToFile(self.io, spath) catch {};
        }
        switch (transition) {
            .next_act => continue,
            .retry_same_act => continue,
            .complete, .stall, .fail, .cancel => {
                final_transition = transition;
                break;
            },
        }
    }

    const outcome: proto.TurnOutcome = switch (final_transition) {
        .complete => .completed,
        .stall => .stalled,
        .fail => .failed,
        .cancel => .cancelled,
        else => .failed,
    };
    self.last_turn_outcome = outcome;
    // PSEUDOCODE:
    // 1. Preserve the business outcome independently from its failure cause.
    // 2. Publish the typed cause only for terminal failed transitions.
    self.last_failure_reason = switch (final_transition) {
        .fail => |reason| reason,
        else => null,
    };

    // Outer lifecycle is the single authority writing terminal task events:
    if (self.journal) |*j| {
        const event = terminalTaskEvent(outcome);
        const description: []const u8 = switch (outcome) {
            .completed => "Task completed",
            .stalled => "Task stalled",
            .failed => "Task failed",
            .blocked => "Task blocked",
            .cancelled => "Task interrupted",
        };
        j.recordEvent(self.io, act_id, event, description) catch {};
    }

    // Settle the open plan for *every* outcome, not just `.completed`.
    //
    // The previous code called `completeOnTurnEnd()` only when the turn ended
    // `.completed`, and that function wrote `phase = complete` +
    // `is_complete = true` unconditionally — which is exactly how a 1/3-step
    // plan was persisted as complete while the user was told "Task completed".
    // `settleOnTurnEnd` writes `.complete` only for a fully-done + verified
    // plan; everything else lands in incomplete/stalled/failed/cancelled with
    // honest `steps_completed`, and stays resumable.
    self.plan.settleOnTurnEnd(outcome);

    self.coordinator.finishAct(act_id, outcome == .completed);
    self.coordinator.notifyTurnComplete();

    // RFC-030: terminal durable-task status (also flushes any pending delta).
    if (self.task_mgr) |tm| {
        tm.appendActDelta(self.io, &self.history);
        tm.finish(self.io, switch (outcome) {
            .completed => .completed,
            .stalled, .blocked => .stalled,
            .failed => .failed,
            .cancelled => .interrupted,
        });
    }

    // End-of-turn LLM extraction of durable memories.
    // "async" (default): dispatches a detached worker and returns immediately,
    // so the turn completes without waiting for the extraction LLM call.
    // "sync": blocks inline; "off": no-op. Never alters the turn outcome.
    self.maybeExtractMemories() catch {};

    const duped_last_message = if (self.last_agent_message) |msg|
        self.alloc.dupe(u8, msg) catch null
    else
        null;

    return proto.TurnResult{
        .outcome = outcome,
        .generation_stop = self.last_generation_stop,
        .response_validity = self.last_response_validity,
        .step_outcome = self.last_step_outcome,
        .failure_reason = self.last_failure_reason,
        .last_agent_message = duped_last_message,
        .act_count = self.last_turn_acts,
        .recovery_attempts = self.turn_recovery_attempts,
    };
}

test "issue30: claimActTerminal is idempotent per act, not globally" {
    var claimed: ?usize = null;

    // First claim for act 1 wins -> caller writes the journal event.
    try std.testing.expect(claimActTerminal(&claimed, 1));
    // The `.cancel` transition reaching runActRetryLoop afterwards must not.
    try std.testing.expect(!claimActTerminal(&claimed, 1));

    // A new act is independent of the previous one.
    try std.testing.expect(claimActTerminal(&claimed, 2));
    try std.testing.expect(!claimActTerminal(&claimed, 2));

    // Going back to an older act id is also a no-op — acts are monotonic, so
    // this only guards against a caller passing a stale id.
    try std.testing.expect(claimActTerminal(&claimed, 1));
}

test "ISSUE-09: interrupt notice and cancel event distinguish SIGTERM from Ctrl+C" {
    try std.testing.expectEqualStrings("[Stopped by SIGTERM]", interruptNoticeMessage(true));
    try std.testing.expectEqualStrings("[Stopped by user (Ctrl+C)]", interruptNoticeMessage(false));
    try std.testing.expect(std.mem.indexOf(u8, cancelEventDescription(true), "SIGTERM") != null);
    try std.testing.expect(std.mem.indexOf(u8, cancelEventDescription(false), "SIGINT") != null);
}
