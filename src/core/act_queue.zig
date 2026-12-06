//! act_queue.zig — 3-Thread Act Coordinator & State Monitor.
//!
//! Provides thread-safe coordination and state observation between:
//! - Thread 1: REPL Chat (Main Thread)
//! - Thread 2: Watchdog Monitor (Timeout Guardian & 3-Act Trajectory Recap)
//! - Thread 3: Act Executor (Worker Thread)
//!
//! Replaces legacy multi-worker/priority queue bloat with a lean,
//! thread-safe coordinator tailored for single-turn code-centric execution.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("utils.zig");
// Interrupt flag is process-global; resetTurn must be able to drain it.
const signals = @import("signals.zig");

// ---------------------------------------------------------------------------
// Act Status & Monitor State
// ---------------------------------------------------------------------------

/// Execution phase of the current act.
pub const ActStatus = enum {
    idle,
    preparing,
    calling_llm,
    executing_codeact,
    executing_tool,
    recap,
    completed,
    failed,

    pub fn asString(self: ActStatus) []const u8 {
        return switch (self) {
            .idle => "idle",
            .preparing => "preparing",
            .calling_llm => "calling_llm",
            .executing_codeact => "executing_codeact",
            .executing_tool => "executing_tool",
            .recap => "recap",
            .completed => "completed",
            .failed => "failed",
        };
    }
};

/// Snapshot of the running act's status, inspected by Thread 2 (Watchdog).
pub const ActMonitorState = struct {
    act_id: usize = 0,
    status: ActStatus = .idle,
    action_desc_buf: [128]u8 = [_]u8{0} ** 128,
    action_desc_len: usize = 0,
    act_start_ms: i64 = 0,
    last_heartbeat_ms: i64 = 0,
    last_reported_10s: u32 = 0,
    completed_acts: usize = 0,
    is_timed_out: bool = false,
    /// Monotonic byte counter of execution output appended this act.
    /// Used by Watchdog to detect whether the act is still producing output.
    act_log_total: usize = 0,

    pub fn getActionDesc(self: *const ActMonitorState) []const u8 {
        return self.action_desc_buf[0..self.action_desc_len];
    }
};

/// Kind of LLM stream delta observed (ISSUE-04).
pub const StreamKind = enum { think, text, tool };

/// Snapshot of LLM streaming progress for the current act (ISSUE-04).
pub const StreamProgress = struct {
    last_chunk_ms: i64 = 0,
    think_bytes: u64 = 0,
    text_bytes: u64 = 0,
    tool_bytes: u64 = 0,
};

/// Record of a tool execution for trajectory recap analysis.
pub const ToolRecord = struct {
    tool_name_buf: [48]u8 = [_]u8{0} ** 48,
    tool_name_len: usize = 0,
    args_hash: u64 = 0,
    is_read_only: bool = false,
    timestamp_ms: i64 = 0,

    pub fn toolName(self: *const ToolRecord) []const u8 {
        return self.tool_name_buf[0..self.tool_name_len];
    }
};

// ---------------------------------------------------------------------------
// Act Coordinator
// ---------------------------------------------------------------------------

/// Who decided to terminate an act on the watchdog timeout path (#73).
pub const WatchdogKillCause = enum {
    /// Hard infrastructure/wall-clock timeout with no supervisor LLM consultation.
    hard_timeout,
    /// Supervisor LLM explicitly evaluated the act and returned KILL.
    supervisor_kill,
    /// Supervisor LLM requested WAIT, but the per-act extension cap was exhausted.
    extension_limit,
};

/// Coordinates turn lifecycle and shared state across the 3 threads.
pub const ActCoordinator = struct {
    pub const MAX_TRAJECTORY: usize = 32;
    /// Capacity of the bounded per-act execution log tail (8 KB).
    pub const ACT_LOG_CAP: usize = 8 * 1024;

    alloc: Allocator,
    mutex: std.atomic.Mutex = .unlocked,

    // Current state snapshot
    state: ActMonitorState = .{},

    // Trajectory circular buffer for 3-act recap
    trajectory: [MAX_TRAJECTORY]ToolRecord = undefined,
    trajectory_len: usize = 0,
    trajectory_head: usize = 0,

    // Watchdog recap advisory queue
    pending_recap_advisory: ?[]u8 = null,

    // Bounded per-act execution log ring buffer (Thread 3 writes, Thread 2 reads on timeout).
    act_log: [ACT_LOG_CAP]u8 = undefined,
    act_log_len: usize = 0,
    act_log_truncated: bool = false,

    // Timeout intervention context (populated by Watchdog on timeout,
    // consumed by Thread 3 to ask the model how to proceed).
    pending_timeout_context: ?[]u8 = null,
    /// Typed cause of the pending watchdog termination (#73).
    pending_timeout_cause: WatchdogKillCause = .hard_timeout,

    // LLM streaming progress (ISSUE-04). Written lock-free by the streaming
    // thread, read by Thread 2 (Watchdog) to distinguish "zero output" from
    // "actively streaming".
    last_stream_chunk_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    stream_think_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stream_text_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stream_tool_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    // Turn completion tracking
    turn_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    turn_completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(alloc: Allocator) *ActCoordinator {
        const self = alloc.create(ActCoordinator) catch @panic("OOM init ActCoordinator");
        self.* = ActCoordinator{
            .alloc = alloc,
        };
        return self;
    }

    pub fn deinit(self: *ActCoordinator) void {
        self.lock();
        if (self.pending_recap_advisory) |adv| {
            self.alloc.free(adv);
            self.pending_recap_advisory = null;
        }
        if (self.pending_timeout_context) |ctx| {
            self.alloc.free(ctx);
            self.pending_timeout_context = null;
        }
        self.pending_timeout_cause = .hard_timeout;
        self.unlock();
        self.alloc.destroy(self);
    }

    pub fn lock(self: *ActCoordinator) void {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *ActCoordinator) void {
        self.mutex.unlock();
    }

    /// Reset state at the start of a new turn (Thread 1 / Thread 3).
    pub fn resetTurn(self: *ActCoordinator) void {
        self.lock();
        defer self.unlock();

        self.state.act_id = 0;
        self.state.status = .preparing;
        self.state.action_desc_len = 0;
        self.state.act_start_ms = utils.milliTimestamp();
        self.state.last_heartbeat_ms = self.state.act_start_ms;
        self.state.last_reported_10s = 0;
        self.state.completed_acts = 0;
        self.state.is_timed_out = false;
        self.state.act_log_total = 0;

        // Reset LLM streaming progress for the new act (ISSUE-04).
        self.last_stream_chunk_ms.store(0, .seq_cst);
        self.stream_think_bytes.store(0, .seq_cst);
        self.stream_text_bytes.store(0, .seq_cst);
        self.stream_tool_bytes.store(0, .seq_cst);

        self.trajectory_len = 0;
        self.trajectory_head = 0;
        self.act_log_len = 0;
        self.act_log_truncated = false;

        if (self.pending_recap_advisory) |adv| {
            self.alloc.free(adv);
            self.pending_recap_advisory = null;
        }

        // Drain watchdog state left over from an aborted previous turn (#30).
        //
        // A watchdog KILL sets `pending_timeout_context` and `signals.interrupted`
        // and expects `handleInterruptedActError` to consume them. When the turn
        // dies *before* reaching that handler (crash, hard kill, an error path
        // that unwinds straight out of the act loop), both survive into the next
        // turn: the reason string is then injected as a `[System Event]` on top
        // of an act the new turn never took, and the stale interrupt flag aborts
        // the new act immediately (observed 26x across 5 session files).
        if (self.pending_timeout_context) |ctx| {
            self.alloc.free(ctx);
            self.pending_timeout_context = null;
        }
        self.pending_timeout_cause = .hard_timeout;
        signals.setInterrupted(false);

        self.turn_active.store(true, .seq_cst);
        self.turn_completed.store(false, .seq_cst);
    }

    /// Update status of the current act (called by Thread 3 Act Executor).
    pub fn updateStatus(self: *ActCoordinator, act_id: usize, status: ActStatus, action_desc: []const u8) void {
        self.lock();
        defer self.unlock();

        const now = utils.milliTimestamp();
        if (self.state.act_id != act_id) {
            self.state.act_id = act_id;
            self.state.act_start_ms = now;
            self.state.last_reported_10s = 0;
            // Stream progress belongs to the previous act — reset it (ISSUE-04).
            self.last_stream_chunk_ms.store(0, .seq_cst);
            self.stream_think_bytes.store(0, .seq_cst);
            self.stream_text_bytes.store(0, .seq_cst);
            self.stream_tool_bytes.store(0, .seq_cst);
        }
        self.state.status = status;
        self.state.last_heartbeat_ms = now;

        const copy_len = @min(action_desc.len, self.state.action_desc_buf.len);
        @memcpy(self.state.action_desc_buf[0..copy_len], action_desc[0..copy_len]);
        self.state.action_desc_len = copy_len;
    }

    /// Extend heartbeat during long streaming or tool execution.
    pub fn renewHeartbeat(self: *ActCoordinator) void {
        self.lock();
        defer self.unlock();
        self.state.last_heartbeat_ms = utils.milliTimestamp();
    }

    /// Append execution output (stdout/stderr/log chunks) to the bounded
    /// per-act log tail. Called by Thread 3 (Act Executor) as output streams in.
    /// Keeps only the most recent ACT_LOG_CAP bytes; older bytes are dropped
    /// and act_log_truncated is set. Also renews the heartbeat.
    pub fn appendActLog(self: *ActCoordinator, chunk: []const u8) void {
        self.lock();
        defer self.unlock();

        const now = utils.milliTimestamp();
        self.state.last_heartbeat_ms = now;
        self.state.act_log_total += chunk.len;

        for (chunk) |byte| {
            if (self.act_log_len < ACT_LOG_CAP) {
                self.act_log[self.act_log_len] = byte;
                self.act_log_len += 1;
            } else {
                // Shift-left compaction to make room, drop oldest half.
                if (!self.act_log_truncated) {
                    self.act_log_truncated = true;
                }
                const keep_from = ACT_LOG_CAP / 2;
                const keep_len = ACT_LOG_CAP - keep_from - 1;
                std.mem.copyForwards(u8, self.act_log[0..keep_len], self.act_log[keep_from..][0..keep_len]);
                self.act_log_len = keep_len;
                self.act_log[self.act_log_len] = byte;
                self.act_log_len += 1;
            }
        }
    }

    /// Record an LLM stream delta (think/text/tool_call) for the active act.
    /// Called from the streaming decode path (Thread 3 / backend) so the
    /// Watchdog can tell an actively streaming LLM apart from a silent hang.
    pub fn recordStreamProgress(self: *ActCoordinator, kind: StreamKind, bytes: usize, snippet: []const u8) void {
        // PSEUDOCODE (ISSUE-04):
        // 1. Timestamp the chunk (release-store) so the Watchdog sees a fresh
        //    last_chunk_ms as soon as the byte counter becomes visible.
        // 2. Bump the matching per-kind byte counter (monotonic add).
        // 3. Forward a bounded snippet to the act log tail (or renew the
        //    heartbeat when there is no snippet to log).
        self.last_stream_chunk_ms.store(utils.milliTimestamp(), .release);
        const field = switch (kind) {
            .think => &self.stream_think_bytes,
            .text => &self.stream_text_bytes,
            .tool => &self.stream_tool_bytes,
        };
        _ = field.fetchAdd(@intCast(bytes), .monotonic);
        if (snippet.len > 0) {
            self.appendActLog(snippet[0..@min(snippet.len, 256)]);
        } else {
            self.renewHeartbeat();
        }
    }

    /// Snapshot of the current act's LLM streaming progress (Thread 2 reader).
    pub fn getStreamProgress(self: *const ActCoordinator) StreamProgress {
        // PSEUDOCODE (ISSUE-04):
        // 1. Acquire-load each atomic counter independently.
        // 2. Return as a plain struct so the Watchdog can reason without locks.
        return .{
            .last_chunk_ms = self.last_stream_chunk_ms.load(.acquire),
            .think_bytes = self.stream_think_bytes.load(.monotonic),
            .text_bytes = self.stream_text_bytes.load(.monotonic),
            .tool_bytes = self.stream_tool_bytes.load(.monotonic),
        };
    }

    /// Copy the per-act log tail into `out` (Thread 2 Watchdog reads on timeout).
    /// Returns the copied slice and whether the log was truncated.
    pub fn getActLogTail(self: *ActCoordinator, out: []u8) struct { data: []u8, truncated: bool } {
        self.lock();
        defer self.unlock();

        const count = @min(out.len, self.act_log_len);
        @memcpy(out[0..count], self.act_log[0..count]);
        return .{ .data = out[0..count], .truncated = self.act_log_truncated };
    }

    /// Record a tool execution into the trajectory history.
    pub fn recordToolExecution(self: *ActCoordinator, tool_name: []const u8, args_hash: u64, is_read_only: bool) void {
        self.lock();
        defer self.unlock();

        var rec: ToolRecord = .{
            .args_hash = args_hash,
            .is_read_only = is_read_only,
            .timestamp_ms = utils.milliTimestamp(),
        };
        const name_len = @min(tool_name.len, rec.tool_name_buf.len);
        @memcpy(rec.tool_name_buf[0..name_len], tool_name[0..name_len]);
        rec.tool_name_len = name_len;

        const idx = (self.trajectory_head + self.trajectory_len) % MAX_TRAJECTORY;
        self.trajectory[idx] = rec;
        if (self.trajectory_len < MAX_TRAJECTORY) {
            self.trajectory_len += 1;
        } else {
            self.trajectory_head = (self.trajectory_head + 1) % MAX_TRAJECTORY;
        }
    }

    /// Mark current act finished.
    pub fn finishAct(self: *ActCoordinator, act_id: usize, is_success: bool) void {
        self.lock();
        defer self.unlock();

        _ = act_id;
        self.state.status = if (is_success) .completed else .failed;
        self.state.completed_acts += 1;
        self.state.last_heartbeat_ms = utils.milliTimestamp();
    }

    /// Mark turn completed.
    pub fn notifyTurnComplete(self: *ActCoordinator) void {
        self.lock();
        self.state.status = .idle;
        self.unlock();

        self.turn_active.store(false, .seq_cst);
        self.turn_completed.store(true, .seq_cst);
    }

    /// Flag timeout intervention by Watchdog (Thread 2).
    pub fn setTimedOut(self: *ActCoordinator, timed_out: bool) void {
        self.lock();
        defer self.unlock();
        self.state.is_timed_out = timed_out;
    }

    /// Check if current act timed out.
    pub fn isTimedOut(self: *ActCoordinator) bool {
        self.lock();
        defer self.unlock();
        return self.state.is_timed_out;
    }

    /// Thread 2 (Watchdog) updates the 10s reporting milestone.
    pub fn updateLastReported10s(self: *ActCoordinator, bucket: u32) void {
        self.lock();
        defer self.unlock();
        self.state.last_reported_10s = bucket;
    }

    /// Store a Watchdog 3-act recap advisory to be injected into the next act.
    pub fn setPendingRecapAdvisory(self: *ActCoordinator, advisory: []const u8) !void {
        self.lock();
        defer self.unlock();

        if (self.pending_recap_advisory) |old| {
            self.alloc.free(old);
        }
        self.pending_recap_advisory = try self.alloc.dupe(u8, advisory);
    }

    /// Thread 3 (Act Executor) consumes any pending recap advisory before starting an act.
    pub fn popPendingRecapAdvisory(self: *ActCoordinator) ?[]u8 {
        self.lock();
        defer self.unlock();

        const adv = self.pending_recap_advisory;
        self.pending_recap_advisory = null;
        return adv;
    }

    /// Store the timeout intervention context (Watchdog -> Thread 3).
    pub fn setPendingTimeoutContext(self: *ActCoordinator, context: []const u8) !void {
        self.lock();
        defer self.unlock();

        if (self.pending_timeout_context) |old| {
            self.alloc.free(old);
        }
        self.pending_timeout_context = try self.alloc.dupe(u8, context);
    }

    /// Thread 3 consumes the timeout context to consult the model about
    /// whether the act has finished or should be force-stopped.
    pub fn popPendingTimeoutContext(self: *ActCoordinator) ?[]u8 {
        self.lock();
        defer self.unlock();

        const ctx = self.pending_timeout_context;
        self.pending_timeout_context = null;
        return ctx;
    }

    /// Record the typed actor/cause behind a watchdog kill (#73).
    pub fn setPendingTimeoutCause(self: *ActCoordinator, cause: WatchdogKillCause) void {
        self.lock();
        defer self.unlock();
        self.pending_timeout_cause = cause;
    }

    /// Consume and reset the pending watchdog kill cause (#73).
    pub fn popPendingTimeoutCause(self: *ActCoordinator) WatchdogKillCause {
        self.lock();
        defer self.unlock();
        const cause = self.pending_timeout_cause;
        self.pending_timeout_cause = .hard_timeout;
        return cause;
    }

    /// Get current monitor state snapshot (Thread 2 Watchdog reads this).
    pub fn getMonitorState(self: *ActCoordinator) ActMonitorState {
        self.lock();
        defer self.unlock();
        return self.state;
    }

    /// Retrieve copy of recent tool records for trajectory analysis.
    pub fn getRecentToolRecords(self: *ActCoordinator, out: []ToolRecord) usize {
        self.lock();
        defer self.unlock();

        const count = @min(out.len, self.trajectory_len);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            // Read in chronological order starting from oldest in window
            const start_offset = self.trajectory_len - count;
            const ring_idx = (self.trajectory_head + start_offset + i) % MAX_TRAJECTORY;
            out[i] = self.trajectory[ring_idx];
        }
        return count;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "ActCoordinator: turn lifecycle and state updates" {
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    coord.resetTurn();
    var state = coord.getMonitorState();
    try std.testing.expectEqual(ActStatus.preparing, state.status);
    try std.testing.expectEqual(@as(usize, 0), state.completed_acts);

    coord.updateStatus(1, .calling_llm, "Calling OpenAI GPT-4o");
    state = coord.getMonitorState();
    try std.testing.expectEqual(ActStatus.calling_llm, state.status);
    try std.testing.expectEqualStrings("Calling OpenAI GPT-4o", state.getActionDesc());

    coord.recordToolExecution("file_read", 12345, true);
    coord.recordToolExecution("grep", 67890, true);
    coord.finishAct(1, true);

    state = coord.getMonitorState();
    try std.testing.expectEqual(ActStatus.completed, state.status);
    try std.testing.expectEqual(@as(usize, 1), state.completed_acts);

    var tools: [4]ToolRecord = undefined;
    const n = coord.getRecentToolRecords(&tools);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("file_read", tools[0].toolName());
    try std.testing.expectEqualStrings("grep", tools[1].toolName());
}

test "ActCoordinator: pending recap advisory queue" {
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    try coord.setPendingRecapAdvisory("[Watchdog Recap]: Checkpoint triggered");
    const adv_opt = coord.popPendingRecapAdvisory();
    try std.testing.expect(adv_opt != null);
    defer alloc.free(adv_opt.?);
    try std.testing.expectEqualStrings("[Watchdog Recap]: Checkpoint triggered", adv_opt.?);

    // Popping again should yield null
    try std.testing.expect(coord.popPendingRecapAdvisory() == null);
}

test "issue30: resetTurn drains a leftover watchdog timeout reason" {
    // A watchdog KILL stores the reason and expects handleInterruptedActError to
    // consume it. When the turn dies before reaching that handler, the stale
    // string used to survive into the next turn and get injected as a
    // `[System Event]` describing an action the new turn never took.
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    try coord.setPendingTimeoutContext("The action identifier is empty and produced zero bytes for 120s");
    // Sanity: the setter works and the value round-trips (pop returns an owned
    // slice, so it must be freed).
    const sanity = coord.popPendingTimeoutContext();
    try std.testing.expect(sanity != null);
    alloc.free(sanity.?);

    // Re-arm, then simulate the next turn starting without anyone draining it.
    try coord.setPendingTimeoutContext("stale reason from the previous turn");
    coord.resetTurn();
    try std.testing.expect(coord.popPendingTimeoutContext() == null);
}

test "issue30: resetTurn clears a stale interrupt flag" {
    // Same failure mode, other half: a watchdog KILL also sets the global
    // interrupt flag. If it survives into the next turn, `renderStepHeader()`
    // returns error.Interrupted immediately and the new act dies before doing
    // anything (observed as "the agent stops mid-turn for no reason").
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    signals.setInterrupted(false);
    defer signals.setInterrupted(false);

    signals.setInterrupted(true);
    try std.testing.expect(signals.isInterrupted());

    coord.resetTurn();
    try std.testing.expect(!signals.isInterrupted());
}

test "issue30: resetTurn still resets the monitoring state it always did" {
    // Guard against the drain logic accidentally replacing the original resets.
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    coord.setTimedOut(true);
    try coord.setPendingTimeoutContext("boom");

    coord.resetTurn();

    const state = coord.getMonitorState();
    try std.testing.expectEqual(@as(usize, 0), state.completed_acts);
    try std.testing.expectEqual(@as(usize, 0), state.act_id);
    try std.testing.expect(!state.is_timed_out);
    try std.testing.expect(coord.popPendingTimeoutContext() == null);
}

test "ActCoordinator: recordStreamProgress tracks think/text/tool bytes and resets per act" {
    // ISSUE-04: LLM stream deltas must be observable so the Watchdog never
    // kills an act that is actively streaming.
    const alloc = std.testing.allocator;
    var coord = ActCoordinator.init(alloc);
    defer coord.deinit();

    coord.resetTurn();

    const before = coord.getStreamProgress();
    try std.testing.expectEqual(@as(i64, 0), before.last_chunk_ms);
    try std.testing.expectEqual(@as(u64, 0), before.think_bytes);

    coord.recordStreamProgress(.think, 10, "thinking...");
    coord.recordStreamProgress(.text, 20, "hello");
    coord.recordStreamProgress(.tool, 30, "{\"cmd\":");

    const sp = coord.getStreamProgress();
    try std.testing.expect(sp.last_chunk_ms > 0);
    try std.testing.expectEqual(@as(u64, 10), sp.think_bytes);
    try std.testing.expectEqual(@as(u64, 20), sp.text_bytes);
    try std.testing.expectEqual(@as(u64, 30), sp.tool_bytes);

    // Snippet must land in the act log tail.
    var log_buf: [256]u8 = undefined;
    const tail = coord.getActLogTail(&log_buf);
    try std.testing.expect(std.mem.indexOf(u8, tail.data, "hello") != null);

    // Empty snippet renews the heartbeat instead of logging.
    coord.recordStreamProgress(.text, 5, "");
    try std.testing.expectEqual(@as(u64, 25), coord.getStreamProgress().text_bytes);

    // A new act resets all stream counters.
    coord.updateStatus(2, .calling_llm, "next act");
    const reset = coord.getStreamProgress();
    try std.testing.expectEqual(@as(i64, 0), reset.last_chunk_ms);
    try std.testing.expectEqual(@as(u64, 0), reset.think_bytes);
    try std.testing.expectEqual(@as(u64, 0), reset.text_bytes);
    try std.testing.expectEqual(@as(u64, 0), reset.tool_bytes);
}
