//! tools/batch_subagent.zig — Run multiple subagents in parallel.

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("../core/utils.zig");
const subagent = @import("subagent.zig");
const main = @import("../main.zig");
const process_manager = @import("../runtime/process_manager.zig");
const tool_timeout = @import("../core/tool_timeout.zig");

// Thread worker context
const WorkerContext = struct {
    alloc: Allocator,
    io: std.Io,
    task: []const u8,
    result: ?[]const u8,
    error_msg: ?[]const u8,
    index: usize,
    /// Shared deadline of the enclosing batch call (thread-local Ctx of the
    /// dispatching thread is invisible to worker threads).
    deadline: ?tool_timeout.Deadline = null,
    token: ?*tool_timeout.CancelToken = null,

    fn expired(self: *const WorkerContext) bool {
        if (self.token) |t| {
            if (t.isCancelled()) return true;
        }
        if (self.deadline) |d| {
            if (d.expired()) return true;
        }
        return false;
    }
};

fn workerStop(c: *const WorkerContext) bool {
    return c.expired();
}

fn drainPipe(io: std.Io, alloc: Allocator, pipe_opt: ?std.Io.File, buf: *std.ArrayListUnmanaged(u8)) void {
    // PSEUDOCODE: Read streaming chunks from pipe into unmanaged buffer.
    const pipe = pipe_opt orelse return;
    subagent.drainInto(io, alloc, pipe, buf, 0);
}

fn drainPipeCtx(ctx: *WorkerContext, pipe_opt: ?std.Io.File, buf: *std.ArrayListUnmanaged(u8)) void {
    const pipe = pipe_opt orelse return;
    while (true) {
        if (ctx.expired()) break;
        var chunk: [4096]u8 = undefined;
        // Bounded poll-wait (shared with subagent) so a silent worker child
        // cannot block past the batch deadline: the kill after drain only
        // helps if drain can actually exit while the child stays silent.
        const n = subagent.readChunkBounded(pipe, ctx.io, &chunk, ctx, &workerStop);
        if (n == 0) break;
        buf.appendSlice(ctx.alloc, chunk[0..n]) catch break;
    }
}

fn evaluateChildTerm(ctx: *WorkerContext, term: std.process.Child.Term, stdout_buf: []const u8, stderr_buf: []const u8) void {
    // PSEUDOCODE: Assign ctx.result on zero exit code, or format ctx.error_msg.
    const rendered = subagent.formatChildResult(
        ctx.alloc,
        term,
        stdout_buf,
        stderr_buf,
        "Batch subagent",
    ) catch {
        ctx.error_msg = null;
        return;
    };
    switch (term) {
        .exited => |code| {
            if (code == 0) {
                ctx.result = rendered;
                return;
            }
        },
        else => {},
    }
    ctx.error_msg = rendered;
}

fn runSubAgentThread(ctx: *WorkerContext) void {
    // PSEUDOCODE:
    // 1. Spawn each worker in its own parent-death-protected process group.
    // 2. Drain stdout and stderr pipes via drainPipe.
    // 3. Await process exit and evaluate termination status.
    const argv = [_][]const u8{ "/proc/self/exe", "-e", ctx.task };
    var child = process_manager.spawnManaged(
        ctx.io,
        &argv,
        main.getEnvironMap(),
        .ignore,
        .pipe,
        .pipe,
    ) catch |e| {
        ctx.error_msg = std.fmt.allocPrint(ctx.alloc, "Spawn error: {s}", .{@errorName(e)}) catch null;
        return;
    };

    var child_reaped = false;
    defer if (!child_reaped) process_manager.abortManaged(ctx.io, &child);

    var stdout_buf = std.ArrayListUnmanaged(u8).empty;
    defer stdout_buf.deinit(ctx.alloc);
    var stderr_buf = std.ArrayListUnmanaged(u8).empty;
    defer stderr_buf.deinit(ctx.alloc);

    const managed_pid = if (child.id) |pid| @as(i32, @intCast(pid)) else 0;

    drainPipeCtx(ctx, child.stdout, &stdout_buf);
    drainPipeCtx(ctx, child.stderr, &stderr_buf);
    if (ctx.expired() and managed_pid > 0) {
        _ = process_manager.signalProcessGroup(managed_pid, .TERM);
        std.Io.sleep(ctx.io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
        _ = process_manager.signalProcessGroup(managed_pid, .KILL);
    }

    // Close the child's owned pipe fds on the owning thread BEFORE child.wait,
    // so the stdlib's childCleanupPosix will not re-close an already-released
    // fd (a double close trips std.Io.Threaded's use-after-free detector and
    // panics with BADF).
    process_manager.closeOwnedPipes(&child);
    const term = child.wait(ctx.io) catch |e| {
        ctx.error_msg = std.fmt.allocPrint(ctx.alloc, "Wait error: {s}", .{@errorName(e)}) catch null;
        return;
    };
    child_reaped = true;
    process_manager.unregisterProcessGroup(managed_pid);
    if (ctx.expired()) {
        const budget_ms: u64 = if (ctx.deadline) |d| d.budget_ms else tool_timeout.Kind.subagent.defaultMs();
        ctx.error_msg = tool_timeout.formatTimeoutError(ctx.alloc, "batch_subagent", budget_ms) catch null;
        return;
    }
    evaluateChildTerm(ctx, term, stdout_buf.items, stderr_buf.items);
}

fn spawnWorkerThreads(alloc: Allocator, io: std.Io, tasks: []const std.json.Value, contexts: []WorkerContext, threads: []?std.Thread) !void {
    // PSEUDOCODE: Spawn worker threads for string tasks; mark invalid elements directly.
    for (tasks, 0..) |task_val, i| {
        if (task_val != .string) {
            contexts[i] = .{
                .alloc = alloc,
                .io = io,
                .task = "",
                .result = null,
                .error_msg = std.fmt.allocPrint(alloc, "Element tasks[{d}] must be a string (schema: items.string) — skipped, not executed.", .{i}) catch null,
                .index = i,
            };
            threads[i] = null;
            continue;
        }

        contexts[i] = .{
            .alloc = alloc,
            .io = io,
            .task = task_val.string,
            .result = null,
            .error_msg = null,
            .index = i,
            .deadline = tool_timeout.currentDeadline(),
            .token = tool_timeout.currentToken(),
        };
        threads[i] = try std.Thread.spawn(.{}, runSubAgentThread, .{&contexts[i]});
    }
}

fn aggregateWorkerResults(alloc: Allocator, contexts: []WorkerContext) ![]u8 {
    // PSEUDOCODE: Format result summary across all parallel worker contexts.
    var result_buf = utils.BufWriter.init(alloc);
    defer result_buf.deinit();

    try result_buf.print("Executed {d} parallel tasks:\n", .{contexts.len});
    for (contexts) |*ctx| {
        try result_buf.print("\n--- [Task {d}] ---\n", .{ctx.index + 1});
        if (ctx.error_msg) |err| {
            try result_buf.print("ERROR:\n{s}\n", .{err});
            alloc.free(err);
        } else if (ctx.result) |res| {
            try result_buf.print("RESULT:\n{s}\n", .{res});
            alloc.free(res);
        } else {
            try result_buf.print("NO OUTPUT RECORDED.\n", .{});
        }
    }
    return result_buf.toOwnedSlice();
}

pub fn executeTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Guard against depth limit.
    // 2. Parse input JSON tasks array.
    // 3. Set depth environment variable.
    // 4. Launch workers via spawnWorkerThreads and join.
    // 5. Aggregate results via aggregateWorkerResults.
    if (try subagent.depthGuardMessage(alloc, "batch")) |guard| return guard;

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, input_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    if (parsed.value != .object or !parsed.value.object.contains("tasks") or parsed.value.object.get("tasks").? != .array) {
        return std.fmt.allocPrint(alloc, "Error: input must contain 'tasks' as an array of strings.", .{});
    }

    const tasks_arr = parsed.value.object.get("tasks").?.array;
    if (tasks_arr.items.len == 0) {
        return std.fmt.allocPrint(alloc, "Error: 'tasks' array is empty.", .{});
    }

    const depth = subagent.bumpDepth();
    defer subagent.restoreDepth(depth);

    const contexts = try alloc.alloc(WorkerContext, tasks_arr.items.len);
    const threads = try alloc.alloc(?std.Thread, tasks_arr.items.len);
    defer alloc.free(contexts);
    defer alloc.free(threads);

    try spawnWorkerThreads(alloc, io, tasks_arr.items, contexts, threads);
    for (threads) |maybe_t| {
        if (maybe_t) |t| t.join();
    }
    return aggregateWorkerResults(alloc, contexts);
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "batch_subagent: depth check logic" {
    const testing = std.testing;

    const env_map = main.getEnvironMap();
    if (env_map == null) return error.SkipZigTest;

    const em = env_map.?;
    var prev_depth_buf: [24]u8 = undefined;
    var prev_max_buf: [24]u8 = undefined;
    const prev_depth = subagent.copyEnvVal(em.get("MINI_SUBAGENT_DEPTH"), &prev_depth_buf);
    const prev_max = subagent.copyEnvVal(em.get("MINI_MAX_SUBAGENT_DEPTH"), &prev_max_buf);

    em.put("MINI_SUBAGENT_DEPTH", "2") catch {};
    em.put("MINI_MAX_SUBAGENT_DEPTH", "2") catch {};
    defer {
        em.put("MINI_SUBAGENT_DEPTH", prev_depth orelse "0") catch {};
        em.put("MINI_MAX_SUBAGENT_DEPTH", prev_max orelse "0") catch {};
    }

    const res = try executeTool(testing.allocator, main.getIo(), "{\"tasks\":[\"task1\",\"task2\"]}");
    defer testing.allocator.free(res);

    try testing.expect(std.mem.indexOf(u8, res, "Maximum subagent depth limit reached") != null);
}

test "batch_subagent: invalid tasks element skipped without spawning process" {
    const testing = std.testing;

    const env_map = main.getEnvironMap();
    if (env_map == null) return error.SkipZigTest;

    const em = env_map.?;
    var prev_depth_buf: [24]u8 = undefined;
    var prev_max_buf: [24]u8 = undefined;
    const prev_depth = subagent.copyEnvVal(em.get("MINI_SUBAGENT_DEPTH"), &prev_depth_buf);
    const prev_max = subagent.copyEnvVal(em.get("MINI_MAX_SUBAGENT_DEPTH"), &prev_max_buf);

    em.put("MINI_SUBAGENT_DEPTH", "0") catch {};
    em.put("MINI_MAX_SUBAGENT_DEPTH", "2") catch {};
    defer {
        em.put("MINI_SUBAGENT_DEPTH", prev_depth orelse "0") catch {};
        em.put("MINI_MAX_SUBAGENT_DEPTH", prev_max orelse "0") catch {};
    }

    const res = try executeTool(testing.allocator, main.getIo(), "{\"tasks\":[123, {\"x\":1}]}");
    defer testing.allocator.free(res);

    try testing.expect(std.mem.indexOf(u8, res, "tasks[0] must be a string") != null);
    try testing.expect(std.mem.indexOf(u8, res, "tasks[1] must be a string") != null);
    try testing.expect(std.mem.indexOf(u8, res, "RESULT") == null);
}
