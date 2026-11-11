//! test_hook_tool_id.zig — The hook dispatcher must assign a unique `tool_id`
//! to every tool call and pair `pre-tool-use` with its own `post-tool-use`.
//!
//! Context: ACP clients (Zed, ocypode agent fleet) pair `tool_call` with
//! `tool_call_update` via `toolCallId`. `HookPayload.tool_id` used to be always
//! null, so `src/acp/server.zig` fell back to `"tool_call"` for every tool
//! call: all results overwrote the first act and the remaining acts stayed
//! stuck in the "started" state.
//!
//! Run via `zig build test` — imports "mini" module (rooted at src/main.zig).

const std = @import("std");
const mini = @import("mini");
const hooks = mini.hooks_mod;

/// Records every payload emitted by the dispatcher so tests can assert on it.
const Capture = struct {
    var ids: [32][24]u8 = undefined;
    var id_lens: [32]usize = undefined;
    var names: [32][32]u8 = undefined;
    var name_lens: [32]usize = undefined;
    var events: [32][16]u8 = undefined;
    var event_lens: [32]usize = undefined;
    var count: usize = 0;

    fn reset() void {
        count = 0;
    }

    fn listener(payload: hooks.HookPayload) void {
        if (count >= ids.len) return;
        const is_tool_event = std.mem.eql(u8, payload.event, "pre-tool-use") or
            std.mem.eql(u8, payload.event, "post-tool-use");
        if (!is_tool_event) return;

        const id = payload.tool_id orelse "";
        @memcpy(ids[count][0..id.len], id);
        id_lens[count] = id.len;

        const name = payload.tool_name orelse "";
        @memcpy(names[count][0..name.len], name);
        name_lens[count] = name.len;

        @memcpy(events[count][0..payload.event.len], payload.event);
        event_lens[count] = payload.event.len;
        count += 1;
    }

    fn idAt(i: usize) []const u8 {
        return ids[i][0..id_lens[i]];
    }

    fn nameAt(i: usize) []const u8 {
        return names[i][0..name_lens[i]];
    }

    fn eventAt(i: usize) []const u8 {
        return events[i][0..event_lens[i]];
    }
};

test "hooks: pre-tool-use gets a unique tool_id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "bash", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "bash", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "file_read", .input_json = "{}" });

    try std.testing.expectEqual(@as(usize, 3), Capture.count);
    for (0..Capture.count) |i| {
        try std.testing.expect(Capture.idAt(i).len > 0);
        try std.testing.expect(std.mem.startsWith(u8, Capture.idAt(i), "call_"));
    }
    try std.testing.expect(!std.mem.eql(u8, Capture.idAt(0), Capture.idAt(1)));
    try std.testing.expect(!std.mem.eql(u8, Capture.idAt(1), Capture.idAt(2)));
}

test "hooks: post-tool-use reuses the tool_id of its pre-tool-use" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "bash", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "bash", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "post-tool-use", .tool_name = "bash", .tool_result = "first" });
    hooks.dispatch(alloc, io, .{ .event = "post-tool-use", .tool_name = "bash", .tool_result = "second" });

    try std.testing.expectEqual(@as(usize, 4), Capture.count);

    // LIFO: the "second" result belongs to the second pre-tool-use.
    try std.testing.expectEqualSlices(u8, Capture.idAt(1), Capture.idAt(2));
    try std.testing.expectEqualSlices(u8, Capture.idAt(0), Capture.idAt(3));
    try std.testing.expect(!std.mem.eql(u8, Capture.idAt(0), Capture.idAt(1)));
}

test "hooks: interleaved tools keep their own ids" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "file_read", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "pre-tool-use", .tool_name = "http_request", .input_json = "{}" });
    hooks.dispatch(alloc, io, .{ .event = "post-tool-use", .tool_name = "http_request", .tool_result = "200" });
    hooks.dispatch(alloc, io, .{ .event = "post-tool-use", .tool_name = "file_read", .tool_result = "content" });

    try std.testing.expectEqual(@as(usize, 4), Capture.count);
    try std.testing.expectEqualSlices(u8, Capture.idAt(0), Capture.idAt(3)); // file_read pair
    try std.testing.expectEqualSlices(u8, Capture.idAt(1), Capture.idAt(2)); // http_request pair
}

test "hooks: post-tool-use without pre (policy-blocked tool) still gets an id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{
        .event = "post-tool-use",
        .tool_name = "bash",
        .tool_result = "blocked by policy",
        .is_error = true,
    });

    try std.testing.expectEqual(@as(usize, 1), Capture.count);
    try std.testing.expect(std.mem.startsWith(u8, Capture.idAt(0), "call_"));
    try std.testing.expect(std.mem.eql(u8, Capture.eventAt(0), "post-tool-use"));
}

test "hooks: explicit tool_id from the caller wins" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{
        .event = "pre-tool-use",
        .tool_name = "bash",
        .tool_id = "call_from_caller",
        .input_json = "{}",
    });

    try std.testing.expectEqual(@as(usize, 1), Capture.count);
    try std.testing.expectEqualSlices(u8, "call_from_caller", Capture.idAt(0));
}

test "hooks: tool events do not leak ids into unrelated events" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    Capture.reset();
    hooks.setHookListener(&Capture.listener);
    defer hooks.setHookListener(null);

    hooks.dispatch(alloc, io, .{ .event = "pre-prompt", .user_prompt = "hi" });
    hooks.dispatch(alloc, io, .{ .event = "post-response", .response_text = "hello" });

    try std.testing.expectEqual(@as(usize, 0), Capture.count);
}
