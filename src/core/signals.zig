//! signals.zig — OS signal handling (SIGINT/Ctrl+C) and interrupt coordination for mini-agent.
//!
//! Ensures that when the user presses Ctrl+C:
//! - Marks the atomic `interrupted` flag
//! - Interrupts HTTP streaming (SSE)
//! - Interrupts CodeAct Engine execution
//! - Preserves REPL process and returns to prompt instead of crashing/exiting abruptly.

const std = @import("std");
const builtin = @import("builtin");
const quickjs_engine = @import("../runtime/quickjs_engine.zig");
const process_manager = @import("../runtime/process_manager.zig");

pub var interrupted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var active_engine: ?*quickjs_engine.Engine = null;

/// Set by SIGTERM/SIGHUP. Distinguished from `interrupted` because the two mean
/// different things downstream: Ctrl+C asks for the current act to stop, SIGTERM
/// asks for the whole process to stop *cleanly*, which requires closing the
/// durable task record before exit.
pub var terminating: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// When the termination request arrived (ms since epoch), used by
/// `escalateIfOverdue()`. Zero means "no request".
pub var term_request_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);
/// Budget for the graceful path before `escalateIfOverdue()` hard-exits.
/// Below docker's 10s SIGTERM grace so the container never has to SIGKILL us.
pub const TERM_GRACE_MS: i64 = 6_000;

/// Check whether the current task was interrupted by Ctrl+C.
pub fn isInterrupted() bool {
    return interrupted.load(.acquire);
}

/// Set the interrupted flag state.
pub fn setInterrupted(val: bool) void {
    interrupted.store(val, .release);
}

/// Check and reset the interrupted flag to false (atomic swap).
pub fn checkAndResetInterrupted() bool {
    return interrupted.swap(false, .acq_rel);
}

/// Register currently running CodeAct Engine to interrupt upon receiving SIGINT.
pub fn registerActiveEngine(engine: ?*quickjs_engine.Engine) void {
    active_engine = engine;
}

fn handleSigInt(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    interrupted.store(true, .release);
    if (active_engine) |eng| {
        eng.requestInterrupt();
    }
}

/// SIGTERM/SIGHUP: cooperative shutdown request.
///
/// This used to call `std.c._exit()` directly, which meant a deploy (docker
/// `compose up -d`, i.e. SIGTERM) killed the process with **no cleanup at all**:
/// the durable task stayed `status: "running"` forever in tasks.jsonl, the act
/// journal never got its terminal event, and no buffered output was flushed.
/// Observed: 27 tasks stuck at "running" across 3 workspaces whose processes had
/// long since exited, with no way to tell them apart from tasks that were
/// genuinely still executing.
///
/// Now the handler only *asks* for shutdown: it sets the same interrupt flag
/// Ctrl+C uses (so the act loop unwinds through its normal path) and marks the
/// process as terminating. The main thread observes `isTerminating()` and runs
/// the ordinary `defer` chain, which closes the task as `interrupted` and lets
/// `--continue`/`--resume` pick it up afterwards.
///
/// The escape hatch is deliberate: if the graceful path does not finish within
/// `TERM_GRACE_MS`, `escalateIfOverdue()` hard-exits, so a wedged act can never
/// make a container restart hang until docker's SIGKILL.
fn handleTermination(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    terminating.store(true, .release);
    term_request_ms.store(nowMs(), .release);
    // Reuse the interrupt path so the act loop stops at its next checkpoint
    // instead of running to completion while the supervisor waits.
    interrupted.store(true, .release);
    if (active_engine) |eng| {
        eng.requestInterrupt();
    }
}

/// True once SIGTERM/SIGHUP asked the process to stop.
pub fn isTerminating() bool {
    return terminating.load(.acquire);
}

/// Hard-exit the process if a graceful SIGTERM shutdown has overrun its budget.
/// Called from long-running loops; a no-op when no SIGTERM is pending.
pub fn escalateIfOverdue() void {
    if (!terminating.load(.acquire)) return;
    const req = term_request_ms.load(.acquire);
    if (req == 0) return;
    if (nowMs() - req < TERM_GRACE_MS) return;
    _ = process_manager.killAllTrackedProcesses(9);
    std.c._exit(128 + 15);
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(ts.nsec, 1000000);
}

/// Initialize and register OS signal handlers.
pub fn initSignalHandlers() void {
    if (comptime builtin.os.tag != .windows) {
        const act = std.posix.Sigaction{
            .handler = .{ .handler = handleSigInt },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &act, null);
        const term_act = std.posix.Sigaction{
            .handler = .{ .handler = handleTermination },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.TERM, &term_act, null);
        std.posix.sigaction(std.posix.SIG.HUP, &term_act, null);
    }
}

test "signals: atomic set and check" {
    setInterrupted(false);
    try std.testing.expect(!isInterrupted());

    setInterrupted(true);
    try std.testing.expect(isInterrupted());

    try std.testing.expect(checkAndResetInterrupted());
    try std.testing.expect(!isInterrupted());
}

test "termination request is separate from the interrupt flag" {
    // Ctrl+C and SIGTERM both set `interrupted`, but only SIGTERM sets
    // `terminating`. The distinction matters: the agent must close its durable
    // task record on SIGTERM, and must NOT do so on Ctrl+C (where the REPL keeps
    // running and the user can carry on).
    terminating.store(false, .release);
    term_request_ms.store(0, .release);
    setInterrupted(false);
    defer {
        terminating.store(false, .release);
        term_request_ms.store(0, .release);
        setInterrupted(false);
    }

    try std.testing.expect(!isTerminating());

    // Simulate Ctrl+C: interrupt only.
    setInterrupted(true);
    try std.testing.expect(isInterrupted());
    try std.testing.expect(!isTerminating());

    // Simulate SIGTERM: both flags.
    handleTermination(std.posix.SIG.TERM);
    try std.testing.expect(isTerminating());
    try std.testing.expect(isInterrupted());
    try std.testing.expect(term_request_ms.load(.acquire) > 0);
}

test "escalateIfOverdue only fires after the grace budget" {
    terminating.store(false, .release);
    term_request_ms.store(0, .release);
    defer {
        terminating.store(false, .release);
        term_request_ms.store(0, .release);
    }

    // No request pending: must never exit (this is the common path, called from
    // hot loops, so a false positive would kill healthy processes).
    escalateIfOverdue();

    // Request just arrived: still inside the budget, must not exit.
    terminating.store(true, .release);
    term_request_ms.store(nowMs(), .release);
    escalateIfOverdue();

    // Request long past the budget: escalate. Not exercised here because it
    // calls _exit(); the two assertions above are what guard the loop.
    try std.testing.expect(nowMs() - term_request_ms.load(.acquire) < TERM_GRACE_MS);
}
