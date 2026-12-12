//! tools/bash.zig — Shell command execution tool.
//!
//! Runs shell commands via `/bin/bash` (fallback `/bin/sh`) `-c` and returns stdout + stderr.
//! Includes safety checks to block hazardous commands.
//!
//! ## Concurrent I/O
//! Uses a dedicated thread to read stderr concurrently with stdout, avoiding deadlock
//! when a child process writes significant data to both pipes simultaneously.
//! Pipes are drained completely (excess discarded) so the child never blocks.
//!
//! ## Safety blocklist
//! The rules live in `bash_rules.zig` and match on *command position*, not on
//! raw substrings, so a dangerous string used as a comment, a quoted argument,
//! or heredoc data does not block the call. Blocked when actually invoked:
//!   - `rm` targeting `/`, `/*`, `~`, `$HOME`
//!   - `dd if=`, `mkfs*`, `wipefs`, `shutdown`, `reboot`, `poweroff`, `halt`,
//!     `init 0`, `init 6`
//!   - `git push --force`, `git reset --hard`, `git clean -f`
//!
//! ## Tool input schema
//! ```json
//! { "command": "ls -la /tmp" }
//! ```
//!
//! ## Limits
//!   - Output truncated at 128KB per stream, flagged with a truncation marker
//!     recommending the command be narrowed (e.g. piped through head/grep)
//!   - Working directory: process CWD

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const main = @import("../main.zig");
const hooks = @import("../core/hooks.zig");
const signals = @import("../core/signals.zig");
const process_manager = @import("../runtime/process_manager.zig");
const tool_timeout = @import("../core/tool_timeout.zig");

var g_active_pid: std.atomic.Value(std.process.Child.Id) = std.atomic.Value(std.process.Child.Id).init(0);

// The deadline/SIGINT thread calls these while the agent thread is blocked in
// a pipe read. Both go through `process_manager.signalProcessGroup`, whose
// `isSafeSignalTarget` guard refuses anything that would signal mini itself
// (`kill(-pid)` hitting mini's own group, or the `kill(pid)` fallback hitting
// mini's own pid) — proven in docs/verification/WatchdogSelfKill.lean (kept as historical proof).

/// SIGTERM the active shell's process group (per-tool deadline / Ctrl+C).
pub fn interruptCurrent() void {
    const pid = g_active_pid.load(.acquire);
    if (pid > 0) _ = process_manager.signalProcessGroup(@intCast(pid), .TERM);
}

/// SIGKILL the active shell's process group (deadline escalation).
pub fn forceKillCurrent() void {
    const pid = g_active_pid.load(.acquire);
    if (pid > 0) _ = process_manager.signalProcessGroup(@intCast(pid), .KILL);
}

/// Safety rules. Each one inspects command position, so a destructive string
/// appearing as a comment, a quoted argument, or heredoc data is not a hit --
/// see `bash_rules.zig` for why substring matching was wrong.
pub const rules = @import("bash_rules.zig");

/// Output buffer limit (bytes). Heap-allocated.
const MAX_OUTPUT = 128 * 1024;

/// Structured outcome from executing the bash tool.
pub const ToolOutcome = struct {
    output: []u8,
    is_error: bool,
    /// How the call ended (A3): lets the registry/model tell a real failure
    /// apart from a deadline kill without re-parsing the message text.
    termination: tool_timeout.Termination = .completed,
};

/// Execute the bash tool, returning both formatted output and error status.
/// Input: JSON string with "command" field.
/// PSEUDOCODE:
/// 1. Parse command parameter; return is_error=true when missing or blank.
/// 2. Enforce safety blocklist; return is_error=true when blocked.
/// 3. Execute command and propagate non-zero exit code / signal kill as is_error=true.
pub fn executeToolWithStatus(alloc: Allocator, io: std.Io, input_json: []const u8) !ToolOutcome {
    // Unescape JSON string: command containing \" \n must become literals
    // before being passed to the shell.
    const command = (try json.findStringOwned(alloc, input_json, "command")) orelse
        (try json.findStringOwned(alloc, input_json, "cmd")) orelse
        (try json.findStringOwned(alloc, input_json, "script")) orelse
        return .{ .output = try std.fmt.allocPrint(alloc, "Error: missing 'command' parameter", .{}), .is_error = true };
    defer alloc.free(command);

    // Empty command check
    if (std.mem.trim(u8, command, " \r\n\t").len == 0) {
        return .{
            .output = try std.fmt.allocPrint(alloc, "Error: 'command' parameter cannot be empty. Please provide a valid shell command.", .{}),
            .is_error = true,
        };
    }

    // Safety check: only an actually-invoked destructive command is blocked.
    if (rules.firstViolation(command)) |pattern| {
        return .{
            .output = try std.fmt.allocPrint(
                alloc,
                "BLOCKED: Command blocked by safety policy.\nCommand: {s}\nPattern: {s}",
                .{ command, pattern },
            ),
            .is_error = true,
        };
    }

    const stdin_str = try json.findStringOwned(alloc, input_json, "stdin");
    defer if (stdin_str) |s| alloc.free(s);

    return executeCommandWithStatus(alloc, io, command, stdin_str);
}

/// Execute the bash tool.
/// Input: JSON string with "command" field.
/// Output: stdout/stderr of command, or error message.
pub fn executeTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    return (try executeToolWithStatus(alloc, io, input_json)).output;
}

// ---------------------------------------------------------------------------
// Concurrent pipe I/O
// ---------------------------------------------------------------------------

/// Drain pipe completely into buffer. Retain at most first buf.len bytes.
/// Excess data is drained so child process does not block on pipe.
// PSEUDOCODE:
// 1. Loop until pipe is exhausted or interrupted
// 2. Poll pipe with 250ms timeout on POSIX to avoid blocking indefinitely when child hangs
// 3. If poll times out (ready == 0), check signals.isInterrupted(); break if set, else continue
// 4. If POLL.ERR or POLL.NVAL, break
// 5. If POLL.HUP and not POLL.IN, break (EOF)
// 6. Read available bytes into buf (or discard sink) and append to hooks
// 7. Check signals.isInterrupted() and break if set
// Returns the number of stored bytes plus whether the stream was truncated
// (data available while the buffer was full).
fn drainPipe(io: std.Io, pipe: std.Io.File, buf: []u8) struct { len: usize, truncated: bool } {
    var stored: usize = 0;
    var truncated: bool = false;
    while (true) {
        if (signals.isInterrupted() or tool_timeout.isCancelled()) break;

        if (comptime builtin.os.tag != .windows) {
            var pfd = [_]std.posix.pollfd{.{
                .fd = pipe.handle,
                .events = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR,
                .revents = 0,
            }};
            const ready = std.posix.poll(&pfd, 250) catch |err| {
                if (err == error.Interrupted) continue;
                break;
            };
            if (ready == 0) {
                if (signals.isInterrupted() or tool_timeout.isCancelled()) break;
                continue;
            }
            if ((pfd[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) {
                break;
            }
            if ((pfd[0].revents & std.posix.POLL.HUP) != 0 and (pfd[0].revents & std.posix.POLL.IN) == 0) {
                break;
            }
        }

        if (stored < buf.len) {
            // Buffer has room — read into buffer
            const n = pipe.readStreaming(io, &.{buf[stored..]}) catch break;
            if (n == 0) break;
            hooks.appendExecutionOutput(buf[stored .. stored + n]);
            stored += n;
        } else {
            // Buffer full — drain remainder to prevent deadlock
            var sink: [4096]u8 = undefined;
            const n = pipe.readStreaming(io, &.{&sink}) catch break;
            if (n == 0) break;
            truncated = true;
            hooks.appendExecutionOutput(sink[0..n]);
        }
        if (tool_timeout.isCancelled()) break;
    }
    return .{ .len = stored, .truncated = truncated };
}

/// Wrapper for stderr thread — matching Thread.spawn signature.
fn drainStderrThread(io: std.Io, pipe: std.Io.File, buf: []u8, len_out: *usize, trunc_out: *bool) void {
    const r = drainPipe(io, pipe, buf);
    len_out.* = r.len;
    trunc_out.* = r.truncated;
}

// ---------------------------------------------------------------------------
// Command execution
// ---------------------------------------------------------------------------

test "bash tool: command JSON escape unescaped before execution" {
    const alloc = std.testing.allocator;
    const input = "{\"command\":\"echo \\\"hello world\\\"\"}";
    const res = try executeTool(alloc, main.getIo(), input);
    defer alloc.free(res);
    try std.testing.expectEqualStrings("hello world", std.mem.trim(u8, res, " \n\r\t\""));
}

test "bash tool: empty command returns parameter error" {
    const alloc = std.testing.allocator;
    const input = "{\"command\":\"   \"}";
    const res = try executeTool(alloc, main.getIo(), input);
    defer alloc.free(res);
    try std.testing.expect(std.mem.indexOf(u8, res, "Error: 'command' parameter cannot be empty") != null);
}

fn testInterruptorThread() void {
    const io = main.getIo();
    std.Io.sleep(io, std.Io.Duration.fromMilliseconds(50), .awake) catch {};
    signals.setInterrupted(true);
    interruptCurrent();
}

test "bash tool: process group interruption terminates sleeping command promptly" {
    if (comptime builtin.os.tag == .windows) return;
    defer signals.setInterrupted(false);
    const alloc = std.testing.allocator;
    const io = main.getIo();

    signals.setInterrupted(false);
    const t = try std.Thread.spawn(.{}, testInterruptorThread, .{});
    defer t.join();

    const input = "{\"command\":\"sleep 10\"}";
    const res = executeTool(alloc, io, input);
    if (res) |output| {
        defer alloc.free(output);
    } else |err| {
        try std.testing.expectEqual(error.Interrupted, err);
    }
}

test "bash tool: supports bash syntax like PIPESTATUS when bash exists" {
    const alloc = std.testing.allocator;
    const io = main.getIo();
    if (std.mem.eql(u8, resolveShellPath(io), "/bin/sh")) return error.SkipZigTest;

    const input = "{\"command\":\"true | true; echo ${PIPESTATUS[0]}\"}";
    const res = try executeTool(alloc, io, input);
    defer alloc.free(res);
    try std.testing.expect(std.mem.indexOf(u8, res, "Bad substitution") == null);
    try std.testing.expectEqualStrings("0", std.mem.trim(u8, res, " \n\r\t\""));
}

test "bash tool: executeToolWithStatus propagates non-zero exit code" {
    const alloc = std.testing.allocator;
    const io = main.getIo();

    const fail_out = try executeToolWithStatus(alloc, io, "{\"command\":\"exit 1\"}");
    defer alloc.free(fail_out.output);
    try std.testing.expect(fail_out.is_error);

    const ok_out = try executeToolWithStatus(alloc, io, "{\"command\":\"true\"}");
    defer alloc.free(ok_out.output);
    try std.testing.expect(!ok_out.is_error);
}

/// Resolve the shell binary used to execute commands.
// PSEUDOCODE:
// 1. If /bin/bash is accessible -> return "/bin/bash"
// 2. Else if /usr/bin/bash is accessible -> return "/usr/bin/bash"
// 3. Else return "/bin/sh" (minimal systems without bash)
fn resolveShellPath(io: std.Io) []const u8 {
    if (std.Io.Dir.cwd().access(io, "/bin/bash", .{})) |_| {
        return "/bin/bash";
    } else |_| {}
    if (std.Io.Dir.cwd().access(io, "/usr/bin/bash", .{})) |_| {
        return "/usr/bin/bash";
    } else |_| {}
    return "/bin/sh";
}

/// Run shell command and collect output.
/// Uses separate thread to read stderr concurrently with stdout to avoid pipe deadlock.
/// Buffers are heap-allocated (128KB per stream).
// PSEUDOCODE:
// 1. Spawn the resolved shell (bash when available) with pgid = 0 so all children/grandchildren share a process group
// 2. Track pid in g_active_pid
// 3. Concurrently drain stdout and stderr using interrupt-aware drainPipe
// 4. If signals.isInterrupted(), force-kill process group before waiting
// 5. Wait for child and return output or error.Interrupted
fn spawnBashChild(io: std.Io, command: []const u8, stdin_str: ?[]const u8) !std.process.Child {
    // PSEUDOCODE: Spawn a parent-death-protected managed shell and deliver stdin if provided.
    const shell_path = resolveShellPath(io);
    const argv = [_][]const u8{ shell_path, "-c", command };
    var child = try process_manager.spawnManaged(
        io,
        &argv,
        null,
        if (stdin_str != null) .pipe else .ignore,
        .pipe,
        .pipe,
    );
    errdefer {
        if (child.stdin) |in_pipe| in_pipe.close(io);
        if (child.stdout) |out_pipe| out_pipe.close(io);
        if (child.stderr) |err_pipe| err_pipe.close(io);
    }

    if (stdin_str) |s| {
        if (child.stdin) |in_pipe| {
            try in_pipe.writeStreamingAll(io, s);
            in_pipe.close(io);
            child.stdin = null;
        }
    }
    return child;
}

fn drainChildPipesConcurrently(io: std.Io, child: *std.process.Child, stdout_buf: []u8, stderr_buf: []u8, stdolen: *usize, stdelen: *usize, stdout_trunc: *bool, stderr_trunc: *bool) void {
    // PSEUDOCODE: Read stderr in worker thread while main thread reads stdout.
    const stderr_thread = if (child.stderr) |err_pipe|
        std.Thread.spawn(.{}, drainStderrThread, .{ io, err_pipe, stderr_buf, stdelen, stderr_trunc }) catch null
    else
        null;

    if (child.stdout) |out_pipe| {
        const r = drainPipe(io, out_pipe, stdout_buf);
        stdolen.* = r.len;
        stdout_trunc.* = r.truncated;
    }

    if (stderr_thread) |t| {
        t.join();
    } else if (child.stderr) |err_pipe| {
        const r = drainPipe(io, err_pipe, stderr_buf);
        stdelen.* = r.len;
        stderr_trunc.* = r.truncated;
    }
}

fn formatCommandOutput(alloc: Allocator, stdout_slice: []const u8, stderr_slice: []const u8, exit_code: u8, stdout_truncated: bool, stderr_truncated: bool) ![]u8 {
    // PSEUDOCODE: Assemble stdout, newline delimiter, stderr, truncation markers, or fallback exit status into result slice.
    var result = utils.BufWriter.init(alloc);
    errdefer result.deinit();
    const w = &result;

    if (stdout_slice.len > 0) {
        try w.writeAll(stdout_slice);
    }
    if (stderr_slice.len > 0) {
        if (stdout_slice.len > 0) try w.writeByte('\n');
        try w.writeAll(stderr_slice);
    }
    if (stdout_truncated or stderr_truncated) {
        // Mark silent 128KB caps so the agent knows output was narrowed.
        const streams = if (stdout_truncated and stderr_truncated) "both streams" else if (stdout_truncated) "stdout" else "stderr";
        try w.print("\n[{s} truncated at {d}KB - narrow the command or pipe through head/grep]", .{ streams, MAX_OUTPUT / 1024 });
    }
    if (exit_code != 0 and result.list.items.len == 0) {
        try w.print("Exit code: {d}", .{exit_code});
    }
    if (result.list.items.len == 0) {
        try w.writeAll("(no output)");
    }
    return result.toOwnedSlice();
}

/// PSEUDOCODE:
/// 1. Assemble whatever stdout/stderr was captured before the deadline
///    (same layout as `formatCommandOutput`, no bogus exit code).
/// 2. Append the budget status as its own trailing paragraph so the model knows
///    the payload is partial and why — previously the payload was thrown away
///    and the model re-ran the identical command.
/// 3. If nothing was captured, fall back to the plain timeout message.
fn formatBudgetKilledOutput(alloc: Allocator, stdout_slice: []const u8, stderr_slice: []const u8, stdout_truncated: bool, stderr_truncated: bool, budget_ms: u64) ![]u8 {
    if (stdout_slice.len == 0 and stderr_slice.len == 0) {
        return tool_timeout.formatTimeoutError(alloc, "bash", budget_ms);
    }
    const partial = try formatCommandOutput(alloc, stdout_slice, stderr_slice, 0, stdout_truncated, stderr_truncated);
    defer alloc.free(partial);
    var out = utils.BufWriter.init(alloc);
    errdefer out.deinit();
    try out.writeAll(partial);
    try tool_timeout.appendBudgetStatus(&out, "bash", budget_ms, .killed_by_budget);
    return out.toOwnedSlice();
}

fn executeCommandWithStatus(alloc: Allocator, io: std.Io, command: []const u8, stdin_str: ?[]const u8) !ToolOutcome {
    // PSEUDOCODE:
    // 1. Spawn shell child and track pid.
    // 2. Concurrently drain pipes into allocated buffers.
    // 3. Check for interrupts, await child termination, and return output + exit status flag.
    var child = try spawnBashChild(io, command, stdin_str);
    const managed_pid = if (child.id) |pid| @as(i32, @intCast(pid)) else 0;
    if (child.id) |pid| g_active_pid.store(pid, .release);
    var child_reaped = false;
    errdefer if (!child_reaped) process_manager.abortManaged(io, &child);
    defer g_active_pid.store(0, .release);

    const stdout_buf = try alloc.alloc(u8, MAX_OUTPUT);
    defer alloc.free(stdout_buf);
    const stderr_buf = try alloc.alloc(u8, MAX_OUTPUT);
    defer alloc.free(stderr_buf);

    var stdolen: usize = 0;
    var stdelen: usize = 0;
    var stdout_trunc: bool = false;
    var stderr_trunc: bool = false;
    drainChildPipesConcurrently(io, &child, stdout_buf, stderr_buf, &stdolen, &stdelen, &stdout_trunc, &stderr_trunc);

    const timed_out = tool_timeout.isCancelled() and !signals.isInterrupted();
    if (timed_out) {
        // Deadline hit while draining: TERM the group, brief grace, then KILL
        // so child.wait below cannot hang on a TERM-ignoring process.
        interruptCurrent();
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(200), .awake) catch {};
        forceKillCurrent();
    } else if (signals.isInterrupted()) {
        forceKillCurrent();
    }

    const budget_ms = if (tool_timeout.currentDeadline()) |d| d.budget_ms else 0;
    const term = child.wait(io) catch |e| {
        if (timed_out) {
            return .{
                .output = try formatBudgetKilledOutput(alloc, stdout_buf[0..stdolen], stderr_buf[0..stdelen], stdout_trunc, stderr_trunc, budget_ms),
                .is_error = true,
                .termination = .killed_by_budget,
            };
        }
        if (signals.isInterrupted()) return error.Interrupted;
        return .{
            .output = try std.fmt.allocPrint(alloc, "Wait error: {s}", .{@errorName(e)}),
            .is_error = true,
        };
    };
    child_reaped = true;
    process_manager.unregisterProcessGroup(managed_pid);
    _ = process_manager.reapOrphanZombies();
    if (timed_out) {
        return .{
            .output = try formatBudgetKilledOutput(alloc, stdout_buf[0..stdolen], stderr_buf[0..stdelen], stdout_trunc, stderr_trunc, budget_ms),
            .is_error = true,
            .termination = .killed_by_budget,
        };
    }
    if (signals.isInterrupted()) return error.Interrupted;

    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        .signal => |sig| return .{
            .output = try std.fmt.allocPrint(alloc, "Killed by signal {d}", .{@intFromEnum(sig)}),
            .is_error = true,
            .termination = .signalled,
        },
        else => 1,
    };
    return .{
        .output = try formatCommandOutput(alloc, stdout_buf[0..stdolen], stderr_buf[0..stdelen], exit_code, stdout_trunc, stderr_trunc),
        .is_error = exit_code != 0,
        .termination = if (exit_code != 0) .failed else .completed,
    };
}
