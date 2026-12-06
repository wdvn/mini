//! hooks.zig — Comprehensive Lifecycle, Streaming, and MCP Hooks system for mini-agent.
//!
//! Supports 3 groups of hooks:
//! 1. Claude Code CLI Hooks: pre-prompt, post-response, pre-tool-use, post-tool-use
//! 2. API Streaming Events: message_start, content_block_start, content_block_delta,
//!                           content_block_stop, message_delta, message_stop
//! 3. MCP Hooks: OnNotification, OnRequest, OnError

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("json.zig");
const utils = @import("utils.zig");
const main = @import("../main.zig");

/// Mutex protecting all global hook state.
pub var g_hooks_mutex = std.atomic.Mutex.unlocked;

/// Global shell command for hook. Null = disabled.
var g_hook_cmd: ?[]const u8 = null;

/// Callback type for in-memory hook listener.
pub const HookListener = *const fn (payload: HookPayload) void;
var g_hook_listener: ?HookListener = null;

/// Set global hook command.
pub fn setHookCommand(cmd: ?[]const u8) void {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    g_hook_cmd = cmd;
}

/// Get current hook command.
pub fn getHookCommand() ?[]const u8 {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    return g_hook_cmd;
}

/// Set in-memory hook listener.
pub fn setHookListener(listener: ?HookListener) void {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    g_hook_listener = listener;
}

/// Get current in-memory hook listener.
pub fn getHookListener() ?HookListener {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    return g_hook_listener;
}

/// Callback type for tool lifecycle listener.
pub const ToolListener = *const fn (tool_name: []const u8, input_json: ?[]const u8, is_error: bool) void;
var g_tool_listener: ?ToolListener = null;

/// Set in-memory tool lifecycle listener.
pub fn setToolListener(listener: ?ToolListener) void {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    g_tool_listener = listener;
}

/// Get current in-memory tool lifecycle listener.
pub fn getToolListener() ?ToolListener {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    return g_tool_listener;
}

/// Callback type for execution output chunks (Thread 3 tool/codeact execution -> ActCoordinator).
pub const OutputListener = *const fn (chunk: []const u8) void;
var g_output_listener: ?OutputListener = null;

/// Set in-memory execution output chunk listener.
pub fn setOutputListener(listener: ?OutputListener) void {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    g_output_listener = listener;
}

/// Get current in-memory execution output chunk listener.
pub fn getOutputListener() ?OutputListener {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    return g_output_listener;
}

/// Forward an execution output chunk (stdout/stderr) to the active output listener.
pub fn appendExecutionOutput(chunk: []const u8) void {
    while (!g_hooks_mutex.tryLock()) {}
    const listener = g_output_listener;
    g_hooks_mutex.unlock();
    if (listener) |ln| {
        ln(chunk);
    }
}

/// Kind of LLM stream delta (ISSUE-04). Mirrors `act_queue.StreamKind`
/// without importing core/act_queue.zig from the backend layer.
pub const StreamProgressKind = enum { think, text, tool };

/// Callback for LLM stream deltas (backend decode -> ActCoordinator).
pub const StreamListener = *const fn (kind: StreamProgressKind, bytes: usize, snippet: []const u8) void;
var g_stream_listener: ?StreamListener = null;

/// Set in-memory LLM stream progress listener.
pub fn setStreamListener(listener: ?StreamListener) void {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    g_stream_listener = listener;
}

/// Get current in-memory LLM stream progress listener.
pub fn getStreamListener() ?StreamListener {
    while (!g_hooks_mutex.tryLock()) {}
    defer g_hooks_mutex.unlock();
    return g_stream_listener;
}

/// Forward an LLM stream delta (think/text/tool_call bytes) to the listener.
pub fn recordStreamProgress(kind: StreamProgressKind, bytes: usize, snippet: []const u8) void {
    while (!g_hooks_mutex.tryLock()) {}
    const listener = g_stream_listener;
    g_hooks_mutex.unlock();
    if (listener) |ln| {
        ln(kind, bytes, snippet);
    }
}

// ---------------------------------------------------------------------------
// Tool call ids
//
// ACP clients (Zed, ocypode, ...) pair `tool_call` with `tool_call_update` via
// `toolCallId`, so every tool invocation needs its own id. Hook call sites do
// not generate ids themselves, therefore the dispatcher assigns one on
// `pre-tool-use` and replays that same id on `post-tool-use` (LIFO per tool
// name, so nested tool calls still pair correctly).
// ---------------------------------------------------------------------------

/// Per-process tool call counter, used to mint a unique tool_id.
var g_tool_id_seq: u64 = 0;

const max_pending_tool_calls = 64;
const tool_name_cap = 64;
const tool_id_cap = 24;

const PendingToolCall = struct {
    name: [tool_name_cap]u8 = undefined,
    name_len: usize = 0,
    id: [tool_id_cap]u8 = undefined,
    id_len: usize = 0,
};

/// Tool calls that already fired `pre-tool-use` but not yet `post-tool-use`.
/// Caller must hold g_hooks_mutex.
var g_pending_tool_calls: [max_pending_tool_calls]PendingToolCall = undefined;
var g_pending_tool_calls_len: usize = 0;

/// Assign payload.tool_id for a tool event. Caller must hold g_hooks_mutex.
/// Does nothing when the caller already set tool_id.
fn resolveToolId(payload: *HookPayload, buf: *[tool_id_cap]u8) void {
    if (payload.tool_id != null) return;

    const is_pre = std.mem.eql(u8, payload.event, "pre-tool-use");
    const is_post = std.mem.eql(u8, payload.event, "post-tool-use");
    if (!is_pre and !is_post) return;

    const name = payload.tool_name orelse "";

    if (is_post) {
        // Take the id of the newest unmatched `pre-tool-use` for the same tool name.
        var i = g_pending_tool_calls_len;
        while (i > 0) {
            i -= 1;
            const pending = &g_pending_tool_calls[i];
            if (pending.name_len != name.len) continue;
            if (!std.mem.eql(u8, pending.name[0..pending.name_len], name)) continue;

            const id_len = pending.id_len;
            @memcpy(buf[0..id_len], pending.id[0..id_len]);

            // Drop the matched entry, shifting the rest down to keep LIFO order.
            var j = i;
            while (j + 1 < g_pending_tool_calls_len) : (j += 1) {
                g_pending_tool_calls[j] = g_pending_tool_calls[j + 1];
            }
            g_pending_tool_calls_len -= 1;

            payload.tool_id = buf[0..id_len];
            return;
        }
    }

    // New tool call, or a `post-tool-use` with no matching `pre-tool-use`
    // (e.g. the tool was blocked by policy) => mint a fresh id.
    g_tool_id_seq += 1;
    const id = std.fmt.bufPrint(buf, "call_{d}", .{g_tool_id_seq}) catch return;
    payload.tool_id = id;

    if (is_pre and name.len > 0 and name.len <= tool_name_cap and g_pending_tool_calls_len < max_pending_tool_calls) {
        const pending = &g_pending_tool_calls[g_pending_tool_calls_len];
        @memcpy(pending.name[0..name.len], name);
        pending.name_len = name.len;
        @memcpy(pending.id[0..id.len], id);
        pending.id_len = id.len;
        g_pending_tool_calls_len += 1;
    }
}

/// Struct holding payload data emitted by hook events.
pub const HookPayload = struct {
    event: []const u8,
    tool_id: ?[]const u8 = null,
    tool_name: ?[]const u8 = null,
    input_json: ?[]const u8 = null,
    tool_result: ?[]const u8 = null,
    is_error: bool = false,
    user_prompt: ?[]const u8 = null,
    response_text: ?[]const u8 = null,
    stop_reason: ?[]const u8 = null,
    delta_text: ?[]const u8 = null,
    block_type: ?[]const u8 = null,
    role: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mcp_server: ?[]const u8 = null,
    mcp_method: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    artifact_name: ?[]const u8 = null,
    artifact_path: ?[]const u8 = null,
    artifact_type: ?[]const u8 = null,
    artifact_title: ?[]const u8 = null,
    // Fields for hook events (session/memory context)
    ctx_budget: ?u64 = null,
    ctx_used: ?u64 = null,
    session_file: ?[]const u8 = null,
    memory_dir: ?[]const u8 = null,
};

/// Dispatch hook event. Executes without interrupting main command if hook fails.
fn notifyListeners(payload: HookPayload) void {
    if (g_hook_listener) |listener| {
        listener(payload);
    }
    if (g_tool_listener) |tl| {
        if (std.mem.eql(u8, payload.event, "post-tool-use")) {
            if (payload.tool_name) |tname| {
                tl(tname, payload.input_json, payload.is_error);
            }
        }
    }
}

fn buildHookJsonPayload(alloc: Allocator, payload: HookPayload, pid: std.c.pid_t, timestamp: i64, json_w: *utils.BufWriter) bool {
    json_w.print("{{\"event\":\"{s}\",\"pid\":{d},\"timestamp\":{d}", .{ payload.event, pid, timestamp }) catch return false;

    if (payload.tool_id) |v| appendJsonString(alloc, json_w, "tool_id", v);
    if (payload.tool_name) |v| appendJsonString(alloc, json_w, "tool_name", v);
    if (payload.input_json) |v| appendJsonString(alloc, json_w, "input_json", v);
    if (payload.tool_result) |v| appendJsonString(alloc, json_w, "tool_result", v);
    if (payload.is_error) json_w.writeAll(",\"is_error\":true") catch return false;
    if (payload.user_prompt) |v| appendJsonString(alloc, json_w, "user_prompt", v);
    if (payload.response_text) |v| appendJsonString(alloc, json_w, "response_text", v);
    if (payload.stop_reason) |v| appendJsonString(alloc, json_w, "stop_reason", v);
    if (payload.delta_text) |v| appendJsonString(alloc, json_w, "delta_text", v);
    if (payload.block_type) |v| appendJsonString(alloc, json_w, "block_type", v);
    if (payload.role) |v| appendJsonString(alloc, json_w, "role", v);
    if (payload.model) |v| appendJsonString(alloc, json_w, "model", v);
    if (payload.mcp_server) |v| appendJsonString(alloc, json_w, "mcp_server", v);
    if (payload.mcp_method) |v| appendJsonString(alloc, json_w, "mcp_method", v);
    if (payload.error_message) |v| appendJsonString(alloc, json_w, "error_message", v);
    if (payload.artifact_name) |v| appendJsonString(alloc, json_w, "artifact_name", v);
    if (payload.artifact_path) |v| appendJsonString(alloc, json_w, "artifact_path", v);
    if (payload.artifact_type) |v| appendJsonString(alloc, json_w, "artifact_type", v);
    if (payload.artifact_title) |v| appendJsonString(alloc, json_w, "artifact_title", v);
    if (payload.ctx_budget) |v| json_w.print(",\"ctx_budget\":{d}", .{v}) catch return false;
    if (payload.ctx_used) |v| json_w.print(",\"ctx_used\":{d}", .{v}) catch return false;
    if (payload.session_file) |v| appendJsonString(alloc, json_w, "session_file", v);
    if (payload.memory_dir) |v| appendJsonString(alloc, json_w, "memory_dir", v);

    json_w.writeAll("}\n") catch return false;
    return true;
}

fn buildHookShellCommand(alloc: Allocator, payload: HookPayload, cmd: []const u8, pid: std.c.pid_t, timestamp: i64, sh_w: *utils.BufWriter) bool {
    sh_w.print("export MINI_HOOK_EVENT='{s}'; export MINI_PID='{d}'; export MINI_TIMESTAMP='{d}'; ", .{
        payload.event, pid, timestamp,
    }) catch return false;

    appendEnvString(alloc, sh_w, "MINI_TOOL_ID", payload.tool_id);
    appendEnvString(alloc, sh_w, "MINI_TOOL_NAME", payload.tool_name);
    appendEnvString(alloc, sh_w, "MINI_TOOL_INPUT", payload.input_json);
    appendEnvString(alloc, sh_w, "MINI_TOOL_RESULT", payload.tool_result);
    appendEnvString(alloc, sh_w, "MINI_USER_PROMPT", payload.user_prompt);
    appendEnvString(alloc, sh_w, "MINI_RESPONSE_TEXT", payload.response_text);
    appendEnvString(alloc, sh_w, "MINI_STOP_REASON", payload.stop_reason);
    appendEnvString(alloc, sh_w, "MINI_DELTA_TEXT", payload.delta_text);
    appendEnvString(alloc, sh_w, "MINI_BLOCK_TYPE", payload.block_type);
    appendEnvString(alloc, sh_w, "MINI_ROLE", payload.role);
    appendEnvString(alloc, sh_w, "MINI_MODEL", payload.model);
    appendEnvString(alloc, sh_w, "MINI_MCP_SERVER", payload.mcp_server);
    appendEnvString(alloc, sh_w, "MINI_MCP_METHOD", payload.mcp_method);
    appendEnvString(alloc, sh_w, "MINI_ERROR_MESSAGE", payload.error_message);
    appendEnvString(alloc, sh_w, "MINI_ARTIFACT_NAME", payload.artifact_name);
    appendEnvString(alloc, sh_w, "MINI_ARTIFACT_PATH", payload.artifact_path);
    appendEnvString(alloc, sh_w, "MINI_ARTIFACT_TYPE", payload.artifact_type);
    appendEnvString(alloc, sh_w, "MINI_ARTIFACT_TITLE", payload.artifact_title);
    if (payload.ctx_budget) |v| sh_w.print("export MINI_CTX_BUDGET='{d}'; ", .{v}) catch return false;
    if (payload.ctx_used) |v| sh_w.print("export MINI_CTX_USED='{d}'; ", .{v}) catch return false;
    appendEnvString(alloc, sh_w, "MINI_SESSION_FILE", payload.session_file);
    appendEnvString(alloc, sh_w, "MINI_MEMORY_DIR", payload.memory_dir);

    sh_w.writeAll(cmd) catch return false;
    return true;
}

fn executeHookProcess(io: std.Io, sh_cmd: []const u8, json_bytes: []const u8, event: []const u8) void {
    const argv = [_][]const u8{ "/bin/sh", "-c", sh_cmd };
    var child = std.process.spawn(io, .{
        .argv = &argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    }) catch |e| {
        main.stderrPrint("[hooks] Warning: unable to spawn hook command: {s}\n", .{@errorName(e)});
        return;
    };

    if (child.stdin) |in_pipe| {
        in_pipe.writeStreamingAll(io, json_bytes) catch {};
        in_pipe.close(io);
        child.stdin = null;
    }

    var err_buf: [1024]u8 = undefined;
    var err_len: usize = 0;
    if (child.stderr) |err_pipe| {
        err_len = utils.drainPipe(io, err_pipe, &err_buf);
    }

    const term = child.wait(io) catch |e| {
        main.stderrPrint("[hooks] Warning: error waiting for hook: {s}\n", .{@errorName(e)});
        return;
    };

    switch (term) {
        .exited => |code| {
            if (code != 0) {
                if (err_len > 0) {
                    main.stderrPrint("[hooks] Warning: hook '{s}' exited with code {d}: {s}\n", .{ event, code, err_buf[0..err_len] });
                } else {
                    main.stderrPrint("[hooks] Warning: hook '{s}' exited with code {d}\n", .{ event, code });
                }
            }
        },
        .signal => |sig| {
            main.stderrPrint("[hooks] Warning: hook process terminated by signal {d}\n", .{@intFromEnum(sig)});
        },
        else => {},
    }
}

/// Dispatch hook event. Executes without interrupting main command if hook fails.
pub fn dispatch(alloc: Allocator, io: std.Io, payload_arg: HookPayload) void {
    var payload = payload_arg;
    var tool_id_buf: [tool_id_cap]u8 = undefined;

    while (!g_hooks_mutex.tryLock()) {}
    resolveToolId(&payload, &tool_id_buf);
    g_hooks_mutex.unlock();

    notifyListeners(payload);

    const cmd = g_hook_cmd orelse return;
    if (cmd.len == 0) return;

    const pid = std.c.getpid();
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    const timestamp = ts.sec;

    var json_w = utils.BufWriter.init(alloc);
    defer json_w.deinit();
    if (!buildHookJsonPayload(alloc, payload, pid, timestamp, &json_w)) return;

    var sh_w = utils.BufWriter.init(alloc);
    defer sh_w.deinit();
    if (!buildHookShellCommand(alloc, payload, cmd, pid, timestamp, &sh_w)) return;

    executeHookProcess(io, sh_w.list.items, json_w.list.items, payload.event);
}

fn appendJsonString(alloc: Allocator, writer: *utils.BufWriter, key: []const u8, val: []const u8) void {
    const escaped = json.escape(alloc, val) catch return;
    defer alloc.free(escaped);
    writer.print(",\"{s}\":\"{s}\"", .{ key, escaped }) catch {};
}

fn appendEnvString(alloc: Allocator, writer: *utils.BufWriter, key: []const u8, val: ?[]const u8) void {
    if (val) |v| {
        const escaped = escapeSingleQuotes(alloc, v) catch return;
        defer alloc.free(escaped);
        writer.print("export {s}='{s}'; ", .{ key, escaped }) catch {};
    } else {
        writer.print("export {s}=''; ", .{key}) catch {};
    }
}

fn escapeSingleQuotes(alloc: Allocator, s: []const u8) ![]u8 {
    var buf = std.ArrayListUnmanaged(u8).empty;
    errdefer buf.deinit(alloc);
    for (s) |c| {
        if (c == '\'') {
            try buf.appendSlice(alloc, "'\\''");
        } else {
            try buf.append(alloc, c);
        }
    }
    return buf.toOwnedSlice(alloc);
}
