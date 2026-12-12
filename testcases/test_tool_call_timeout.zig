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
    try testing.expectEqual(@as(u64, 45000), tool_timeout.resolveTimeoutMs("bash", "{\"timeout_ms\":45000}"));

    // Missing estimate still dispatches via kind fallback (internal calls).
    const res = try registry.executeToolDetailed(alloc, testing.io, "bash", "{\"command\":\"printf ESTIMATE_FALLBACK_OK\"}");
    defer alloc.free(res.output);
    try testing.expect(!res.timed_out);
    try testing.expect(std.mem.indexOf(u8, res.output, "ESTIMATE_FALLBACK_OK") != null);
}
