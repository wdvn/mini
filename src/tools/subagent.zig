//! tools/subagent.zig — Subagent invocation tool.
//!
//! Spawns `mini -e <task>` with stdout/stderr pipes, reads both streams concurrently
//! (avoiding pipe deadlocks if child writes extensively) and STREAMS each line
//! to the parent's stderr prefixed with `[subagent]` so the user observes inner progress
//! rather than suspecting a hang.
//! The full output is buffered and returned as the tool result for the LLM.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const main = @import("../main.zig");
const signals_mod = @import("../core/signals.zig");
const process_manager = @import("../runtime/process_manager.zig");
const builtin = @import("builtin");
const tool_timeout = @import("../core/tool_timeout.zig");

/// Maximum default subagent depth allowed to prevent infinite recursion.
pub const DEFAULT_MAX_SUBAGENT_DEPTH: usize = 2;

/// Maximum output buffer limit (bytes) retained for tool results.
const MAX_OUTPUT = 128 * 1024;

/// Retrieve current subagent recursion depth from environment.
pub fn getCurrentDepth() usize {
    return getCurrentDepthIn(main.getEnvironMap());
}

/// Retrieve maximum allowed subagent depth from configuration or default.
pub fn getMaxDepth() usize {
    if (main.getEnvironMap()) |em| {
        if (em.get("MINI_MAX_SUBAGENT_DEPTH")) |v| {
            return std.fmt.parseInt(usize, v, 10) catch DEFAULT_MAX_SUBAGENT_DEPTH;
        }
    }
    return DEFAULT_MAX_SUBAGENT_DEPTH;
}

/// Depth-limit guard shared by single and batch subagent tools.
/// Returns an error message when the depth budget is exhausted.
pub fn depthGuardMessage(alloc: Allocator, noun: []const u8) !?[]u8 {
    const current = getCurrentDepth();
    const max = getMaxDepth();
    if (current < max) return null;
    return @as(?[]u8, try std.fmt.allocPrint(
        alloc,
        "Error: Maximum subagent depth limit reached (depth={d}/{d}). Cannot spawn further {s} subagents.",
        .{ current, max, noun },
    ));
}

/// RAII-ish bump of MINI_SUBAGENT_DEPTH+1; the returned value must be passed to
/// `restoreDepth` once the child process has been spawned.
///
/// The previous value is copied into `prev_buf` instead of borrowing the
/// slice returned by `Environ.Map.get()`: `Environ.Map.put()` frees the
/// map-owned value buffer, so a borrowed slice would dangle and make the
/// later `put()` copy from freed memory (seen as `@memcpy arguments alias`).
pub const DepthBump = struct {
    env_map: ?*std.process.Environ.Map,
    prev_buf: [24]u8 = undefined,
    prev_len: usize = 0,
    had_prev: bool = false,

    fn prev(self: *const DepthBump) ?[]const u8 {
        if (!self.had_prev) return null;
        return self.prev_buf[0..self.prev_len];
    }
};

pub fn bumpDepth() DepthBump {
    return bumpDepthIn(main.getEnvironMap());
}

pub fn bumpDepthIn(env_map: ?*std.process.Environ.Map) DepthBump {
    var bump = DepthBump{ .env_map = env_map };
    var buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{getCurrentDepthIn(env_map) + 1}) catch "1";
    if (bump.env_map) |em| {
        if (em.get("MINI_SUBAGENT_DEPTH")) |old| {
            if (old.len <= bump.prev_buf.len) {
                @memcpy(bump.prev_buf[0..old.len], old);
                bump.prev_len = old.len;
                bump.had_prev = true;
            }
        }
        em.put("MINI_SUBAGENT_DEPTH", text) catch {};
    }
    return bump;
}

pub fn restoreDepth(bump: DepthBump) void {
    if (bump.env_map) |em| {
        em.put("MINI_SUBAGENT_DEPTH", bump.prev() orelse "0") catch {};
    }
}

pub fn getCurrentDepthIn(env_map: ?*std.process.Environ.Map) usize {
    if (env_map) |em| {
        if (em.get("MINI_SUBAGENT_DEPTH")) |v| {
            return std.fmt.parseInt(usize, v, 10) catch 0;
        }
    }
    return 0;
}

/// Turn a child termination status into a tool-result string. Failures are
/// prefixed with `failure_noun`; a successful empty stdout yields an explicit
/// "no content" message so the caller never returns an empty tool result.
pub fn formatChildResult(
    alloc: Allocator,
    term: std.process.Child.Term,
    stdout_buf: []const u8,
    stderr_buf: []const u8,
    failure_noun: []const u8,
) ![]u8 {
    const detail = if (stderr_buf.len > 0) stderr_buf else stdout_buf;
    switch (term) {
        .exited => |code| {
            if (code != 0) {
                return std.fmt.allocPrint(
                    alloc,
                    "{s} terminated with error code: {d}. Details: {s}",
                    .{ failure_noun, code, detail },
                );
            }
        },
        else => return std.fmt.allocPrint(
            alloc,
            "{s} crashed or was killed. Details: {s}",
            .{ failure_noun, detail },
        ),
    }
    if (stdout_buf.len == 0) {
        return alloc.dupe(u8, "Subagent completed successfully but returned no content.");
    }
    return alloc.dupe(u8, stdout_buf);
}

fn resolveSubagentTask(alloc: Allocator, input_json: []const u8) !?[]u8 {
    // PSEUDOCODE: Extract task description from task, prompt, instruction, or description field.
    return (try json.findStringOwned(alloc, input_json, "task")) orelse
        (try json.findStringOwned(alloc, input_json, "prompt")) orelse
        (try json.findStringOwned(alloc, input_json, "instruction")) orelse
        (try json.findStringOwned(alloc, input_json, "description"));
}

/// Read one chunk from `file` with a short bounded wait so a silent child
/// cannot block the caller forever past the tool deadline. Unlike
/// `File.readStreaming` (uncancellable on std.Io.Threaded), this polls
/// the fd in short slices then reads only when ready: returns 0 on timeout
/// slice expiry (caller re-checks cancel at loop top), `n>0` on data, and
/// 0 on EOF/error only when the reader finished. `should_stop` is polled
/// every slice so deadline/user-interrupt breaks the loop promptly.
pub fn pollSlice(pipe: std.Io.File, timeout_ms: i32) !usize {
    if (builtin.os.tag == .windows) return error.Unsupported;
    var fds = [_]std.posix.pollfd{.{
        .fd = pipe.handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const n = try std.posix.poll(&fds, timeout_ms);
    if (n == 0) return 0;
    if ((fds[0].revents & std.posix.POLL.IN) != 0) return 1;
    if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0) return 1;
    return 0;
}

/// Bounded-wait chunk read: polls `pipe` in 100ms slices until data is
/// ready, EOF/error, or `should_stop()` reports true. `should_stop` is a
/// comptime-known predicate type so callers can pass either the thread-local
/// budget check (subagent) or the worker-context expiry check (batch).
pub fn readChunkBounded(
    pipe: std.Io.File,
    io: std.Io,
    buf: []u8,
    ctx: anytype,
    comptime shouldStop: *const fn (@TypeOf(ctx)) bool,
) usize {
    if (builtin.os.tag == .windows) {
        // Windows: poll is unsupported; fall back to blocking read (deadline
        // still enforced by the registry envelope after return).
        return pipe.readStreaming(io, &.{buf}) catch 0;
    }
    while (!shouldStop(ctx)) {
        const ready = pollSlice(pipe, 100) catch return 0;
        if (ready == 0) continue;
        return pipe.readStreaming(io, &.{buf}) catch 0;
    }
    return 0;
}

/// Thread-local budget predicate for the subagent drains (parent thread
/// shares the registry-installed Ctx with the handler).
pub const NoCtx = struct {};
pub fn subagentStop(_: NoCtx) bool {
    return tool_timeout.isCancelled() or signals_mod.isInterrupted();
}

fn drainChildPipes(io: std.Io, alloc: Allocator, child: *std.process.Child, stdout_buf: *std.ArrayListUnmanaged(u8), stderr_buf: *std.ArrayListUnmanaged(u8)) void {
    // PSEUDOCODE: Concurrently drain stderr in background thread while reading stdout in main thread.
    const stderr_thread = if (child.stderr) |err_pipe|
        std.Thread.spawn(.{}, drainAndStreamStderr, .{ io, err_pipe, stderr_buf, alloc }) catch null
    else
        null;

    if (child.stdout) |out_pipe| {
        _ = drainAndStream(io, out_pipe, stdout_buf, alloc, "subagent");
    }

    if (stderr_thread) |t| {
        t.join();
    } else if (child.stderr) |err_pipe| {
        _ = drainAndStream(io, err_pipe, stderr_buf, alloc, "subagent:err");
    }
}

fn formatSubagentResult(alloc: Allocator, term: std.process.Child.Term, stdout_buf: []const u8, stderr_buf: []const u8) ![]u8 {
    return formatChildResult(alloc, term, stdout_buf, stderr_buf, "Subagent");
}

pub fn executeTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Guard against exceeding maximum subagent depth.
    // 2. Extract task string and propagate depth in environment.
    // 3. Spawn child mini process and drain pipes concurrently.
    // 4. Format and return outcome.
    if (try depthGuardMessage(alloc, "")) |guard| return guard;

    const task = (try resolveSubagentTask(alloc, input_json)) orelse
        return std.fmt.allocPrint(alloc, "Error: missing 'task' parameter", .{});
    defer alloc.free(task);

    const depth = bumpDepth();
    defer restoreDepth(depth);
    const env_map = main.getEnvironMap();

    // PSEUDOCODE: Spawn the subagent in a dedicated managed process group.
    const argv = [_][]const u8{ "/proc/self/exe", "-e", task };
    var child = try process_manager.spawnManaged(
        io,
        &argv,
        env_map,
        .ignore,
        .pipe,
        .pipe,
    );
    const managed_pid = if (child.id) |pid| @as(i32, @intCast(pid)) else 0;
    errdefer process_manager.abortManaged(io, &child);

    var stdout_buf = std.ArrayListUnmanaged(u8).empty;
    defer stdout_buf.deinit(alloc);
    var stderr_buf = std.ArrayListUnmanaged(u8).empty;
    defer stderr_buf.deinit(alloc);

    drainChildPipes(io, alloc, &child, &stdout_buf, &stderr_buf);
    const timed_out = tool_timeout.isCancelled() and !signals_mod.isInterrupted();
    if (timed_out and managed_pid > 0) {
        _ = process_manager.signalProcessGroup(managed_pid, .TERM);
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
        _ = process_manager.signalProcessGroup(managed_pid, .KILL);
    }
    // Close the child's owned pipe fds on the owning thread BEFORE child.wait,
    // so the stdlib's childCleanupPosix will not re-close an already-released
    // fd (a double close trips std.Io.Threaded's use-after-free detector and
    // panics with BADF when a cross-thread drain read the pipe to EOF).
    process_manager.closeOwnedPipes(&child);
    const term = child.wait(io) catch |e| {
        if (signals_mod.isInterrupted()) return error.Interrupted;
        return e;
    };
    process_manager.unregisterProcessGroup(managed_pid);
    if (timed_out) {
        const budget_ms: u64 = if (tool_timeout.currentDeadline()) |d| d.budget_ms else tool_timeout.Kind.subagent.defaultMs();
        return tool_timeout.formatTimeoutError(alloc, "invoke_subagent", budget_ms);
    }
    return formatSubagentResult(alloc, term, stdout_buf.items, stderr_buf.items);
}

// ---------------------------------------------------------------------------
// Concurrent pipe I/O + real-time streaming
// ---------------------------------------------------------------------------

/// Drain `pipe` into `buf`, capping stored bytes at `cap` (0 = unlimited).
/// Excess is still read so the child never blocks on a full pipe.
pub fn drainInto(io: std.Io, alloc: Allocator, pipe: std.Io.File, buf: *std.ArrayListUnmanaged(u8), cap: usize) void {
    var stored: usize = 0;
    while (true) {
        if (tool_timeout.isCancelled() or signals_mod.isInterrupted()) break;
        var chunk: [4096]u8 = undefined;
        const n = readChunkBounded(pipe, io, &chunk, NoCtx{}, &subagentStop);
        if (n == 0) break;
        const take = if (cap == 0) n else @min(cap - stored, n);
        if (take > 0) {
            buf.appendSlice(alloc, chunk[0..take]) catch break;
            stored += take;
        }
    }
}

/// Reads pipe concurrently, appends into buffer (capped at MAX_OUTPUT, excess drained)
/// and streams completed lines to parent's stderr prefixed with `tag`.
fn drainAndStream(io: std.Io, pipe: std.Io.File, buf: *std.ArrayListUnmanaged(u8), alloc: Allocator, tag: []const u8) void {
    var line_buf: [4096]u8 = undefined;
    var line_len: usize = 0;
    var stored: usize = 0;

    while (true) {
        if (tool_timeout.isCancelled() or signals_mod.isInterrupted()) break;
        var chunk: [4096]u8 = undefined;
        const n = readChunkBounded(pipe, io, &chunk, NoCtx{}, &subagentStop);
        if (n == 0) break;

        // Keep buffer bounded up to MAX_OUTPUT; remainder still drained so child doesn't block.
        if (stored < MAX_OUTPUT) {
            const room = MAX_OUTPUT - stored;
            const take = @min(room, n);
            buf.appendSlice(alloc, chunk[0..take]) catch break;
            stored += take;
        }

        // Real-time stream: aggregate chunks into lines, print completed lines with prefix.
        for (chunk[0..n]) |c| {
            if (c == '\n') {
                emitLine(tag, line_buf[0..line_len]);
                line_len = 0;
            } else if (line_len < line_buf.len) {
                line_buf[line_len] = c;
                line_len += 1;
            }
        }
    }

    // Flush last line if no trailing newline.
    if (line_len > 0) {
        emitLine(tag, line_buf[0..line_len]);
    }
}

/// Wrapper for stderr reader thread — matching Thread.spawn signature.
fn drainAndStreamStderr(io: std.Io, pipe: std.Io.File, buf: *std.ArrayListUnmanaged(u8), alloc: Allocator) void {
    drainAndStream(io, pipe, buf, alloc, "subagent:err");
}

/// Print one subagent output line to parent's stderr with dim prefix.
fn emitLine(tag: []const u8, line: []const u8) void {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0) return;

    var truncated_buf: [512]u8 = undefined;
    const display = if (trimmed.len > 500) blk: {
        const n = std.fmt.bufPrint(&truncated_buf, "{s}...", .{trimmed[0..500]}) catch trimmed;
        break :blk n;
    } else trimmed;

    if (std.mem.eql(u8, tag, "subagent:err")) {
        main.stderrPrint("\x1b[2;90m[subagent:err]\x1b[0m {s}\n", .{display});
    } else {
        main.stderrPrint("\x1b[2;90m[subagent]\x1b[0m {s}\n", .{display});
    }
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

/// Copy an environ-map value into `buf` so it survives later `put()` calls
/// (which free the map-owned value buffer). Returns null if absent/too long.
pub fn copyEnvVal(value: ?[]const u8, buf: []u8) ?[]const u8 {
    const v = value orelse return null;
    if (v.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

test "subagent: bumpDepth/restoreDepth does not dangle the map value slice" {
    const testing = std.testing;

    // Use a local map with the testing allocator so the check always runs
    // (no dependency on the process-global environ map) and so a dangling
    // read is caught deterministically (freed memory is poisoned).
    var em = std.process.Environ.Map.init(testing.allocator);
    defer em.deinit();

    try em.put("MINI_SUBAGENT_DEPTH", "1");
    try em.put("MINI_MAX_SUBAGENT_DEPTH", "4");

    const bump = bumpDepthIn(&em);
    // The value is owned by the map and freed by put(); with the old
    // slice-borrowing code this returned poisoned bytes / aliased @memcpy.
    try testing.expectEqualStrings("2", em.get("MINI_SUBAGENT_DEPTH").?);
    restoreDepth(bump);
    try testing.expectEqualStrings("1", em.get("MINI_SUBAGENT_DEPTH").?);

    // Repeated bump/restore cycles must keep working.
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        const b = bumpDepthIn(&em);
        try testing.expectEqualStrings("2", em.get("MINI_SUBAGENT_DEPTH").?);
        restoreDepth(b);
        try testing.expectEqualStrings("1", em.get("MINI_SUBAGENT_DEPTH").?);
    }
}

test "subagent: depth check logic" {
    const testing = std.testing;

    const env_map = main.getEnvironMap();
    if (env_map == null) return error.SkipZigTest;

    const em = env_map.?;
    var prev_depth_buf: [24]u8 = undefined;
    var prev_max_buf: [24]u8 = undefined;
    const prev_depth = copyEnvVal(em.get("MINI_SUBAGENT_DEPTH"), &prev_depth_buf);
    const prev_max = copyEnvVal(em.get("MINI_MAX_SUBAGENT_DEPTH"), &prev_max_buf);

    em.put("MINI_SUBAGENT_DEPTH", "2") catch {};
    em.put("MINI_MAX_SUBAGENT_DEPTH", "2") catch {};
    defer {
        em.put("MINI_SUBAGENT_DEPTH", prev_depth orelse "0") catch {};
        em.put("MINI_MAX_SUBAGENT_DEPTH", prev_max orelse "0") catch {};
    }

    try testing.expectEqual(@as(usize, 2), getCurrentDepth());
    try testing.expectEqual(@as(usize, 2), getMaxDepth());

    const res = try executeTool(testing.allocator, main.getIo(), "{\"task\":\"test infinite loop\"}");
    defer testing.allocator.free(res);

    try testing.expect(std.mem.indexOf(u8, res, "Maximum subagent depth limit reached") != null);
}
