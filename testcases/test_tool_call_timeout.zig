//! test_tool_call_timeout.zig — Per-tool-call timeouts (replaces Thread-2 watchdog).
//!
//! Validates:
//!   1. Kind classification + resolution order (per-call JSON floored by kind >
//!      env override > kind default).
//!   2. bash over budget returns a timed_out tool error quickly (no hang) AND
//!      keeps the output it captured before the deadline (A1).
//!   3. Killed-by-budget is distinguishable from a real failure (A3).
//!   4. bash within budget returns normal output.
//!   5. Coordinator still tracks act lifecycle (observation only, no timeout state).

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");

const tool_timeout = mini.tool_timeout_mod;
const tool_timeout_now = mini.utils.milliTimestamp;
const registry = mini.tools_mod;
const act_queue = mini.act_queue_mod;

/// libc env bindings: the operator override is the only way to force a short
/// budget now that model estimates are floored per tool kind (A2).
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

/// Force `MINI_TOOL_TIMEOUT_BASH_MS` for the current test; caller must restore.
fn forceBashBudgetMs(ms: u64) void {
    var buf: [24]u8 = undefined;
    const value = std.fmt.bufPrintZ(&buf, "{d}", .{ms}) catch unreachable;
    _ = setenv("MINI_TOOL_TIMEOUT_BASH_MS", value.ptr, 1);
}

fn clearBashBudgetMs() void {
    _ = unsetenv("MINI_TOOL_TIMEOUT_BASH_MS");
}

test "classify + resolve: per-call override wins, kinds differ" {
    try testing.expectEqual(tool_timeout.Kind.bash, tool_timeout.classifyTool("bash"));
    try testing.expectEqual(tool_timeout.Kind.mcp, tool_timeout.classifyTool("ocypode__save_news_markdown"));
    // A2: a 2.2s estimate on bash is raised to the kind floor (defaultMs/2),
    // not accepted verbatim — a short estimate must not guarantee a kill.
    try testing.expectEqual(tool_timeout.minAcceptMs(.bash), tool_timeout.resolveTimeoutMs("bash", "{\"timeout_ms\":2222}"));
    try testing.expectEqual(@as(?u64, 30000), tool_timeout.inputOverrideMs("{\"timeout_s\":30}"));
    const bash_default = tool_timeout.resolveTimeoutMs("bash", "{}");
    const inline_default = tool_timeout.resolveTimeoutMs("file_read", "{}");
    try testing.expect(bash_default > inline_default);
}

test "bash within budget returns normal output" {
    const alloc = testing.allocator;
    const io = testing.io;
    const res = try registry.executeToolDetailed(alloc, io, "bash", "{\"command\":\"printf TOOLTIMEOUT_OK\"}");
    defer alloc.free(res.output);
    try testing.expect(!res.is_error);
    try testing.expect(!res.timed_out);
    try testing.expect(std.mem.indexOf(u8, res.output, "TOOLTIMEOUT_OK") != null);
}

test "bash over budget times out fast instead of hanging" {
    const alloc = testing.allocator;
    const io = testing.io;
    defer clearBashBudgetMs();
    forceBashBudgetMs(1000);
    const start = tool_timeout_now();
    // 1s budget (operator override) vs a 30s sleep: must return ~1s, not 30s.
    const res = try registry.executeToolDetailed(alloc, io, "bash", "{\"command\":\"sleep 30\"}");
    defer alloc.free(res.output);
    const elapsed = tool_timeout_now() - start;
    try testing.expect(res.is_error);
    try testing.expect(res.timed_out);
    try testing.expectEqual(tool_timeout.Termination.killed_by_budget, res.termination);
    // No output captured yet -> plain status message.
    try testing.expect(std.mem.indexOf(u8, res.output, "killed_by_budget") != null);
    try testing.expect(elapsed < 15000);
}

test "A1: budget kill keeps the partial output instead of discarding it" {
    const alloc = testing.allocator;
    const io = testing.io;
    defer clearBashBudgetMs();
    forceBashBudgetMs(2000);

    // The command prints a marker and then hangs: the marker must survive.
    const res = try registry.executeToolDetailed(alloc, io, "bash", "{\"command\":\"printf PARTIAL_MARKER; sleep 30\"}");
    defer alloc.free(res.output);

    try testing.expect(res.is_error);
    try testing.expect(res.timed_out);
    try testing.expectEqual(tool_timeout.Termination.killed_by_budget, res.termination);
    try testing.expect(std.mem.indexOf(u8, res.output, "PARTIAL_MARKER") != null);
    try testing.expect(std.mem.indexOf(u8, res.output, "PARTIAL") != null);
    try testing.expect(std.mem.indexOf(u8, res.output, "killed_by_budget") != null);
    // The old message told the model the payload was thrown away.
    try testing.expect(std.mem.indexOf(u8, res.output, "was discarded") == null);
}

test "A3: a non-zero exit is a failure, not a budget kill" {
    const alloc = testing.allocator;
    const io = testing.io;
    const res = try registry.executeToolDetailed(alloc, io, "bash", "{\"command\":\"exit 3\"}");
    defer alloc.free(res.output);
    try testing.expect(res.is_error);
    try testing.expect(!res.timed_out);
    try testing.expectEqual(tool_timeout.Termination.failed, res.termination);
}

test "coordinator lifecycle without watchdog timeout state" {
    const alloc = testing.allocator;
    var coordinator = act_queue.ActCoordinator.init(alloc);
    defer coordinator.deinit();

    coordinator.resetTurn();
    coordinator.updateStatus(1, .executing_tool, "bash: sleep");
    const snap = coordinator.getMonitorState();
    try testing.expectEqual(act_queue.ActStatus.executing_tool, snap.status);
    try testing.expectEqual(@as(usize, 1), snap.act_id);
    coordinator.finishAct(1, true);
    coordinator.notifyTurnComplete();
    const done = coordinator.getMonitorState();
    try testing.expectEqual(act_queue.ActStatus.idle, done.status);
    try testing.expectEqual(@as(usize, 1), done.completed_acts);
}

test "every advertised schema carries timeout_ms and model estimate wins" {
    const alloc = testing.allocator;

    // Built-ins after one-time injection: every schema must advertise it.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    registry.initSchemaInjection(arena.allocator());
    defer registry.deinitSchemaInjection(arena.allocator());
    const defs = registry.getDefinitions();
    try testing.expect(defs.len > 0);
    for (defs) |d| {
        try testing.expect(std.mem.indexOf(u8, d.input_schema_json, "\"timeout_ms\"") != null);
    }

    // Injection is idempotent and handles empty-object schemas.
    const inj = try registry.withModelTimeoutSchema(alloc, "{}");
    defer alloc.free(inj);
    try testing.expect(std.mem.indexOf(u8, inj, "\"timeout_ms\"") != null);
    const again = try registry.withModelTimeoutSchema(alloc, inj);
    defer alloc.free(again);
    try testing.expectEqual(inj.len, again.len);

    // The model estimate is the primary resolution path.
    try testing.expect(tool_timeout.hasModelEstimate("{\"command\":\"x\",\"timeout_ms\":45000}"));
    try testing.expect(!tool_timeout.hasModelEstimate("{\"command\":\"x\"}"));
    // A2: the estimate is respected once it is at/above the kind floor.
    try testing.expectEqual(tool_timeout.minAcceptMs(.bash), tool_timeout.resolveTimeoutMs("bash", "{\"timeout_ms\":45000}"));

    // Missing estimate still dispatches via kind fallback (internal calls).
    const res = try registry.executeToolDetailed(alloc, testing.io, "bash", "{\"command\":\"printf ESTIMATE_FALLBACK_OK\"}");
    defer alloc.free(res.output);
    try testing.expect(!res.timed_out);
    try testing.expect(std.mem.indexOf(u8, res.output, "ESTIMATE_FALLBACK_OK") != null);
}
