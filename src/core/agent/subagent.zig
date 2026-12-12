//! subagent.zig — Subagent runner for AgentLoop.
//!
//! Provides child-process subagent invocation via `invoke_subagent` and parallel
//! batch dispatch via `batch_invoke_subagents` according to

const std = @import("std");
const proto = @import("../protocol.zig");
const json_mod = @import("../json.zig");
const utils = @import("../utils.zig");
const tools_mod = @import("../../tooling/registry.zig");
const main = @import("../../main.zig");
const loop_mod = @import("loop.zig");
const AgentLoop = loop_mod.AgentLoop;

/// Real subagent runner — wraps the `invoke_subagent` tool. Module-level so
/// callers can pass it as a function pointer.
pub fn subagentRunner(io: std.Io, alloc: std.mem.Allocator, task: []const u8) anyerror![]u8 {
    const esc = try json_mod.escape(alloc, task);
    defer alloc.free(esc);
    const input = try std.fmt.allocPrint(alloc, "{{\"task\":\"{s}\"}}", .{esc});
    defer alloc.free(input);
    return tools_mod.executeTool(alloc, io, "invoke_subagent", input);
}

/// Batch subagent runner — wraps `batch_invoke_subagents` so several
/// independent tasks run in one parallel dispatch.
/// Builds `{"tasks":[t1,t2,...]}` JSON, escaped.
pub fn batchSubagentRunner(
    io: std.Io,
    alloc: std.mem.Allocator,
    tasks: []const []const u8,
) anyerror![]u8 {
    // PSEUDOCODE:
    // 1. Build a JSON array of escaped task strings.
    // 2. Wrap in {"tasks":[...]} and call batch_invoke_subagents.
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    try buf.writeAll("{\"tasks\":[");
    for (tasks, 0..) |task, i| {
        if (i > 0) try buf.writeByte(',');
        const esc = try json_mod.escape(alloc, task);
        defer alloc.free(esc);
        try buf.writeAll(esc);
    }
    try buf.writeAll("]}");
    const input = try buf.toOwnedSlice();
    defer alloc.free(input);
    return tools_mod.executeTool(alloc, io, "batch_invoke_subagents", input);
}
