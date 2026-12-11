//! test_tool_call_timeout.zig — Per-tool-call timeouts (replaces Thread-2 watchdog).
//!
//! Validates:
//!   1. Kind classification + resolution order (per-call JSON > env > kind default).
//!   2. bash over budget returns a timed_out tool error quickly (no hang).
//!   3. bash within budget returns normal output.
//!   4. Coordinator still tracks act lifecycle (observation only, no timeout state).

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");

const tool_timeout = mini.tool_timeout_mod;
const tool_timeout_now = mini.utils.milliTimestamp;
const registry = mini.tools_mod;
const act_queue = mini.act_queue_mod;

test "classify + resolve: per-call override wins, kinds differ" {
    try testing.expectEqual(tool_timeout.Kind.bash, tool_timeout.classifyTool("bash"));
    try testing.expectEqual(tool_timeout.Kind.mcp, tool_timeout.classifyTool("ocypode__save_news_markdown"));
    try testing.expectEqual(@as(u64, 2222), tool_timeout.resolveTimeoutMs("bash", "{\"timeout_ms\":2222}"));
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
    const start = tool_timeout_now();
    // timeout_ms=1000 (minimum) vs a 30s sleep: must return ~1s, not 30s.
    const res = try registry.executeToolDetailed(alloc, io, "bash", "{\"command\":\"sleep 30\",\"timeout_ms\":1000}");
    defer alloc.free(res.output);
    const elapsed = tool_timeout_now() - start;
    try testing.expect(res.is_error);
    try testing.expect(res.timed_out);
    try testing.expect(std.mem.indexOf(u8, res.output, "timed out") != null);
    try testing.expect(elapsed < 15000);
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
