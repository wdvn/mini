//! mcp.zig — Model Context Protocol (MCP) client.
//!
//! Connects to external MCP servers via stdio JSON-RPC 2.0 or Streamable HTTP.
//! Each stdio server is spawned as a child process communicating over
//! stdin/stdout; each HTTP server exchanges JSON-RPC over POST /mcp through
//! the QuickJS-compiled wire module (mcp_http.js / mcp_js.zig).
//!
//! ## Configuration
//! File `~/.mini/mcp.json` (or `$MINI_MCP_CONFIG`):
//! ```json
//! {
//!   "servers": {
//!     "filesystem": {
//!       "command": "npx",
//!       "args": ["-y", "@modelcontextprotocol/server-filesystem", "/home/user"]
//!     },
//!     "database": {
//!       "command": "python3",
//!       "args": ["-m", "mcp_server_sqlite", "mydb.sqlite"]
//!     },
//!     "memory": {
//!       "url": "https://mem.thewdvn.cc/mcp",
//!       "headers": { "Authorization": "Bearer <token>" },
//!       "type": "http"
//!     }
//!   }
//! }
//! ```
//!
//! ## Tool naming
//! Tool names carry a server prefix: `filesystem__read_file`, `memory__search`.
//!
//! ## MCP Protocol (JSON-RPC 2.0 over stdio)
//! 1. Spawn process
//! 2. Send `initialize` request
//! 3. Receive response
//! 4. Send `notifications/initialized`
//! 5. Send `tools/list` → receive tool list
//! 6. Send `tools/call` when AI executes tool

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayListUnmanaged;
const Child = std.process.Child;
const proto = @import("../core/protocol.zig");
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const main = @import("../main.zig");
const hooks = @import("../core/hooks.zig");
const signals = @import("../core/signals.zig");
const tool_timeout = @import("../core/tool_timeout.zig");
const process_manager = @import("../runtime/process_manager.zig");
const builtin = @import("builtin");

// ---------------------------------------------------------------------------
// I/O helper
// ---------------------------------------------------------------------------

/// Read a line byte-by-byte from File, stripping '\r'. Returns null on EOF.
fn readLineFrom(file: std.Io.File, buf: []u8) ?[]u8 {
    var i: usize = 0;
    while (i < buf.len) {
        var byte: [1]u8 = undefined;
        const n = file.readStreaming(main.g_io, &.{&byte}) catch return null;
        if (n == 0) {
            if (i == 0) return null;
            return buf[0..i];
        }
        if (byte[0] == '\n') return buf[0..i];
        if (byte[0] != '\r') {
            buf[i] = byte[0];
            i += 1;
        }
    }
    return buf[0..i];
}

// ---------------------------------------------------------------------------
// Remote tool
// ---------------------------------------------------------------------------

/// A tool discovered from an external MCP server.
pub const RemoteTool = struct {
    /// Server name (used as prefix).
    server_name: []const u8,
    /// Original tool name (without prefix).
    tool_name: []const u8,
    /// Prefixed name: `"server__tool"`.
    prefixed_name: []const u8,
    /// Short description.
    description: []const u8,
    /// JSON Schema of input parameters.
    input_schema_json: []const u8,
};

// ---------------------------------------------------------------------------
// MCP Server
// ---------------------------------------------------------------------------

/// A connected MCP server communicating via child process stdio.
/// Configuration for an HTTP (Streamable HTTP / JSON-RPC-over-HTTP) MCP server.
/// Escape a string for embedding inside a JSON string literal (no surrounding quotes).
fn writeEscaped(w: anytype, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
}

pub const HttpConfig = struct {
    url: []const u8,
    /// JSON object string of extra request headers, e.g. '{"Authorization":"Bearer x"}'.
    headers_json: []const u8 = "{}",
    timeout_ms: i64 = 30_000,
};

pub const McpServer = struct {
    alloc: Allocator,
    /// Server name (from config).
    name: []const u8,
    /// HTTP transport config. When set, this server talks Streamable HTTP via
    /// the QuickJS-hosted wire module (mcp_js.zig) instead of a child process;
    /// `child`/`child_pid`/`stdin_file`/`stdout_file` stay null (#33).
    http: ?HttpConfig = null,
    child: ?Child = null,
    child_pid: ?std.process.Child.Id = null,
    stdin_file: ?std.Io.File = null,
    stdout_file: ?std.Io.File = null,
    /// List of discovered tools.
    tools: ArrayList(RemoteTool),
    next_id: i64 = 1,
    /// Argv slice (owned) to be freed on shutdown (stdio transport only).
    argv_owned: []const []const u8 = &.{},
    /// HTTP config strings (owned) to be freed on shutdown (http transport).
    http_url: []const u8 = "",
    http_headers_json: []const u8 = "{}",
    http_timeout_ms: i64 = 30_000,
    /// Stream buffer for line reader (stdio transport only).
    recv_buf: ArrayList(u8) = .empty,
    /// Per-server mutex. Serializes access to the child pipe fds and
    /// child.stdin/stdout between the agent worker thread (tools/call
    /// reads, shutdown close) and the deadline/SIGINT thread. The kill
    /// path only signals the child process; every fd close and
    /// child.stdin/stdout mutation happens here, on the owning thread,
    /// so the worker can never race a cross-thread close.
    mu: std.atomic.Mutex = .unlocked,
    /// True once the pipes have been closed. Ensures each fd is closed
    /// exactly once across interrupt, force-kill, and shutdown paths
    /// (a second close of an already-closed fd hits std's BADF panic).
    pipes_closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Read 1 line from stdout_file (regardless of length), buffering 8KB chunks.
    /// Returns slice owned by caller (must free via self.alloc) or error.McpEof on EOF.
    fn readLine(self: *McpServer) ![]u8 {
        var loop_count: usize = 0;
        while (true) {
            if (signals.isInterrupted()) return error.Interrupted;
            if (tool_timeout.isCancelled()) return error.Interrupted;
            loop_count += 1;
            if (loop_count % 50 == 0) {
                std.Io.sleep(main.g_io, std.Io.Duration.fromMilliseconds(1), .awake) catch {};
            }
            if (std.mem.indexOfScalar(u8, self.recv_buf.items, '\n')) |idx| {
                const raw_line = self.recv_buf.items[0..idx];
                var end = idx;
                if (end > 0 and raw_line[end - 1] == '\r') {
                    end -= 1;
                }
                const result = try self.alloc.dupe(u8, raw_line[0..end]);
                const remaining = self.recv_buf.items[idx + 1 ..];
                std.mem.copyForwards(u8, self.recv_buf.items[0..remaining.len], remaining);
                self.recv_buf.items.len = remaining.len;
                return result;
            }

            const stdout_file = self.stdout_file orelse return error.McpEof;
            var chunk: [8192]u8 = undefined;
            const n = stdout_file.readStreaming(main.g_io, &.{&chunk}) catch |e| {
                if (self.recv_buf.items.len > 0) {
                    const result = try self.alloc.dupe(u8, self.recv_buf.items);
                    self.recv_buf.clearRetainingCapacity();
                    return result;
                }
                return e;
            };
            if (n == 0) {
                if (self.recv_buf.items.len > 0) {
                    const result = try self.alloc.dupe(u8, self.recv_buf.items);
                    self.recv_buf.clearRetainingCapacity();
                    return result;
                }
                return error.McpEof;
            }
            try self.recv_buf.appendSlice(self.alloc, chunk[0..n]);
        }
    }

    fn dispatchError(self: *McpServer, method: []const u8, err: anyerror) void {
        // PSEUDOCODE: Dispatch OnError hook event for this MCP method.
        hooks.dispatch(self.alloc, main.g_io, .{
            .event = "OnError",
            .mcp_server = self.name,
            .mcp_method = method,
            .error_message = @errorName(err),
        });
    }

    fn writeRequest(self: *McpServer, req: []const u8, method: []const u8) !void {
        // PSEUDOCODE: Write request JSON and newline delimiter to server stdin.
        const stdin_file = self.stdin_file orelse return error.McpEof;
        stdin_file.writeStreamingAll(main.g_io, req) catch |e| {
            self.dispatchError(method, e);
            return e;
        };
        stdin_file.writeStreamingAll(main.g_io, "\n") catch |e| {
            self.dispatchError(method, e);
            return e;
        };
    }

    /// Send JSON-RPC request and synchronously read response.
    /// Returns JSON response string (owned).
    fn call(self: *McpServer, method: []const u8, params_json: ?[]const u8) ![]u8 {
        // PSEUDOCODE:
        // 1. Dispatch OnRequest hook event.
        // 2. Format JSON-RPC 2.0 request payload and write to stdin.
        // 3. Read response line and return trimmed slice.
        hooks.dispatch(self.alloc, main.g_io, .{
            .event = "OnRequest",
            .mcp_server = self.name,
            .mcp_method = method,
            .input_json = params_json,
        });

        if (self.http != null) return self.httpCall(method, params_json);

        const id = self.next_id;
        self.next_id += 1;

        const req = if (params_json) |p|
            try std.fmt.allocPrint(self.alloc,
                \\{{"jsonrpc":"2.0","id":{d},"method":"{s}","params":{s}}}
            , .{ id, method, p })
        else
            try std.fmt.allocPrint(self.alloc,
                \\{{"jsonrpc":"2.0","id":{d},"method":"{s}"}}
            , .{ id, method });
        defer self.alloc.free(req);

        try self.writeRequest(req, method);

        const line = self.readLine() catch |e| {
            self.dispatchError(method, e);
            return e;
        };
        defer self.alloc.free(line);
        return try self.alloc.dupe(u8, std.mem.trim(u8, line, " \t\r"));
    }

    /// HTTP transport: delegate the JSON-RPC exchange to the QuickJS wire module.
    /// Returns the JSON-RPC response string (owned). Empty string if the server
    /// deferred the response (202/empty body) — callers treat "" as no-result.
    fn httpCall(self: *McpServer, method: []const u8, params_json: ?[]const u8) ![]u8 {
        const mcp_js = @import("mcp_js.zig");
        const id = self.next_id;
        self.next_id += 1;

        const params_esc = if (params_json) |p|
            try json.escape(self.alloc, p)
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(params_esc);

        const method_esc = try json.escape(self.alloc, method);
        defer self.alloc.free(method_esc);

        const headers_esc = try json.escape(self.alloc, self.http_headers_json);
        defer self.alloc.free(headers_esc);

        const url_esc = try json.escape(self.alloc, self.http_url);
        defer self.alloc.free(url_esc);

        const eff_timeout_ms: i64 = if (tool_timeout.currentDeadline()) |d|
            @min(self.http_timeout_ms, @max(0, d.remainingMs()))
        else
            self.http_timeout_ms;
        const code = try std.fmt.allocPrint(
            self.alloc,
            "globalThis.__mcp.call(\"{s}\", \"{s}\", {d}, \"{s}\", \"{s}\", {d})",
            .{ url_esc, headers_esc, id, method_esc, params_esc, eff_timeout_ms },
        );
        defer self.alloc.free(code);

        const resp = mcp_js.evalToString(self.alloc, code) catch |e| {
            self.dispatchError(method, e);
            return e;
        };
        if (resp.len == 0) {
            self.alloc.free(resp);
            return error.McpNoResponse;
        }
        return resp;
    }

    /// HTTP transport: fire a notification (no response expected).
    fn httpNotify(self: *McpServer, method: []const u8, params_json: ?[]const u8) !void {
        const mcp_js = @import("mcp_js.zig");

        const params_esc = if (params_json) |p|
            try json.escape(self.alloc, p)
        else
            try self.alloc.dupe(u8, "");
        defer self.alloc.free(params_esc);

        const method_esc = try json.escape(self.alloc, method);
        defer self.alloc.free(method_esc);

        const headers_esc = try json.escape(self.alloc, self.http_headers_json);
        defer self.alloc.free(headers_esc);

        const url_esc = try json.escape(self.alloc, self.http_url);
        defer self.alloc.free(url_esc);

        const code = try std.fmt.allocPrint(
            self.alloc,
            "globalThis.__mcp.notify(\"{s}\", \"{s}\", \"{s}\", \"{s}\", {d})",
            .{ url_esc, headers_esc, method_esc, params_esc, self.http_timeout_ms },
        );
        defer self.alloc.free(code);

        // evalToString returns an owned dup of the JS result. A notification
        // ignores the payload, so the string must be freed here or it leaks once
        // per notify() — i.e. on every handshake. DebugAllocator reported it as
        // "memory address ... leaked" at mcp.zig:334 (httpNotify) on every run
        // that connected an HTTP MCP server.
        const resp = mcp_js.evalToString(self.alloc, code) catch |e| {
            self.dispatchError(method, e);
            return e;
        };
        self.alloc.free(resp);
    }

    /// Send notification (without awaiting response).
    fn notify(self: *McpServer, method: []const u8) !void {
        hooks.dispatch(self.alloc, main.g_io, .{
            .event = "OnNotification",
            .mcp_server = self.name,
            .mcp_method = method,
        });

        if (self.http != null) return self.httpNotify(method, null);

        const msg = try std.fmt.allocPrint(self.alloc,
            \\{{"jsonrpc":"2.0","method":"{s}"}}
        , .{method});
        defer self.alloc.free(msg);
        const stdin_file = self.stdin_file orelse return error.McpEof;
        try stdin_file.writeStreamingAll(main.g_io, msg);
        try stdin_file.writeStreamingAll(main.g_io, "\n");
    }

    /// Perform MCP handshake: initialize → initialized notification.
    pub fn handshake(self: *McpServer) !void {
        const params =
            \\{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"mini-agent","version":"1.0.0"}}
        ;
        const resp = try self.call("initialize", params);
        defer self.alloc.free(resp);

        main.stderrPrint("[mcp] {s}: handshake OK\n", .{self.name});
        try self.notify("notifications/initialized");
    }

    fn findNextJsonObject(text: []const u8, start_idx: usize) ?struct { obj: []const u8, next_idx: usize } {
        // PSEUDOCODE: Scan string starting at start_idx for balanced { ... } object boundaries.
        var i = start_idx;
        while (i < text.len and text[i] != '{') : (i += 1) {}
        if (i >= text.len) return null;

        const obj_start = i;
        var depth: i32 = 0;
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                '"' => {
                    i += 1;
                    while (i < text.len) : (i += 1) {
                        if (text[i] == '\\') {
                            i += 1;
                            continue;
                        }
                        if (text[i] == '"') break;
                    }
                },
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if (depth == 0) {
                        return .{ .obj = text[obj_start .. i + 1], .next_idx = i + 1 };
                    }
                },
                else => {},
            }
        }
        return null;
    }


/// Inject the model-estimated `timeout_ms` property into an MCP tool schema
/// (object schemas only; already-declaring or invalid schemas pass through).
pub fn injectTimeoutSchema(alloc: std.mem.Allocator, schema_json: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, schema_json, "\"timeout_ms\"") != null) {
        return alloc.dupe(u8, schema_json);
    }
    const close = std.mem.lastIndexOfScalar(u8, schema_json, '}') orelse return alloc.dupe(u8, schema_json);
    const tail = std.mem.trim(u8, schema_json[close + 1 ..], " \t\n\r");
    if (tail.len != 0) return alloc.dupe(u8, schema_json);
    const empty = std.mem.trim(u8, schema_json[1..close], " \t\n\r").len == 0;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, schema_json[0..close]);
    if (!empty) try out.append(alloc, ',');
    try out.appendSlice(alloc, "\"timeout_ms\":\"integer milliseconds the MODEL estimates this call needs (always set it; clamped 1000..3600000)\"");
    try out.append(alloc, '}');
    defer out.deinit(alloc);
    return alloc.dupe(u8, out.items);
}

    fn registerDiscoveredTool(self: *McpServer, tool_json: []const u8) !void {
        // PSEUDOCODE: Extract tool name, description, schema, and append to server tools list.
        const name = json.findString(tool_json, "name") orelse return;
        const desc = json.findString(tool_json, "description") orelse "";
        const schema = json.findObject(tool_json, "inputSchema") orelse "{}";

        const prefixed = try std.fmt.allocPrint(self.alloc, "{s}__{s}", .{ self.name, name });
        try self.tools.append(self.alloc, .{
            .server_name = self.name,
            .tool_name = try self.alloc.dupe(u8, name),
            .prefixed_name = prefixed,
            .description = try self.alloc.dupe(u8, desc),
            .input_schema_json = injectTimeoutSchema(self.alloc, schema) catch try self.alloc.dupe(u8, schema),
        });
    }

    /// Discover tools from server via tools/list.
    pub fn discoverTools(self: *McpServer) !void {
        // PSEUDOCODE:
        // 1. Call tools/list on MCP server.
        // 2. Parse result.tools JSON array.
        // 3. Extract and register each tool object.
        const resp = try self.call("tools/list", "{}");
        defer self.alloc.free(resp);

        const result_obj = json.findObject(resp, "result") orelse return;
        const tools_arr = json.findArray(result_obj, "tools") orelse return;

        var idx: usize = 1; // skip [
        while (findNextJsonObject(tools_arr, idx)) |match| {
            try self.registerDiscoveredTool(match.obj);
            idx = match.next_idx;
        }

        main.stderrPrint("[mcp] {s}: {d} tools discovered\n", .{ self.name, self.tools.items.len });
    }

    /// Call tool by raw name (without prefix). Returns owned result.
    pub fn callTool(self: *McpServer, tool_name: []const u8, arguments_json: []const u8) ![]u8 {
        const esc_tool = try json.escape(self.alloc, tool_name);
        defer self.alloc.free(esc_tool);

        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, arguments_json, .{ .ignore_unknown_fields = true }) catch null;
        var args_buf: ?[]u8 = null;
        if (parsed) |*p| {
            defer p.deinit();
            args_buf = std.json.Stringify.valueAlloc(self.alloc, p.value, .{}) catch null;
        }
        if (args_buf == null) {
            args_buf = json.reserializeJson(self.alloc, arguments_json) catch null;
        }
        defer if (args_buf) |b| self.alloc.free(b);
        const final_args = args_buf orelse arguments_json;

        const params = try std.fmt.allocPrint(self.alloc,
            \\{{"name":"{s}","arguments":{s}}}
        , .{ esc_tool, final_args });
        defer self.alloc.free(params);

        const resp = try self.call("tools/call", params);
        defer self.alloc.free(resp);

        // Extract text from result.content[0].text
        if (json.findObject(resp, "result")) |result_obj| {
            if (json.findString(result_obj, "text")) |text| {
                return self.alloc.dupe(u8, text);
            }
            return self.alloc.dupe(u8, result_obj);
        }
        return self.alloc.dupe(u8, "MCP: No result");
    }

    /// Close stdin/stdout pipes exactly once (idempotent, thread-safe).
    /// Guards the fd close and child.stdin/stdout nulling under the
    /// server mutex so concurrent paths (tool-call worker vs. shutdown /
    /// deadline escalation) can never double-close an fd — a second close
    /// of an already-closed fd hits std's BADF panic. Returns true if
    /// this call closed the pipes.
    pub fn closePipesOnce(self: *McpServer) bool {
        while (!self.mu.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer self.mu.unlock();
        if (self.stdin_file == null and self.stdout_file == null) return false;
        if (self.pipes_closed.swap(true, .acq_rel)) return false;
        const io = main.getIo();
        // Close pipes first so the kernel doesn't re-close them on child exit.
        if (self.stdin_file) |f| {
            f.close(io);
            self.stdin_file = null;
        }
        if (self.stdout_file) |f| {
            f.close(io);
            self.stdout_file = null;
        }
        if (self.child) |*ch| {
            ch.stdin = null;
            ch.stdout = null;
        }
        return true;
    }

    /// Free every string owned by a discovered tool and deinit the tools
    /// list. Shared by the shutdown path and the spawnHttpServer fail paths
    /// so that a server that is dropped before it is registered never leaks
    /// its already-allocated tool strings.
    fn freeDiscoveredTools(self: *McpServer) void {
        for (self.tools.items) |t| {
            self.alloc.free(t.tool_name);
            self.alloc.free(t.prefixed_name);
            self.alloc.free(t.description);
            self.alloc.free(t.input_schema_json);
        }
        self.tools.deinit(self.alloc);
    }

    /// Free HTTP-transport owned strings (safe to call on stdio servers — no-op).
    pub fn deinitHttp(self: *McpServer) void {
        if (self.http == null) return;
        if (self.http_url.len > 0) self.alloc.free(self.http_url);
        if (self.http_headers_json.len > 0) self.alloc.free(self.http_headers_json);
        self.http_url = "";
        self.http_headers_json = "{}";
    }

    /// Non-blocking POSIX reap check. Returns true if the child is no longer
    /// running (reaped now or already gone via ECHILD) and clears `ch.id` so a
    /// subsequent `ch.wait()` can never trip `assert(child.id != null)`.
    fn reapChildNoHang(ch: *Child, io: std.Io) bool {
        const cid = ch.id orelse return true;
        if (comptime builtin.os.tag == .windows) return false;
        const pid: std.posix.pid_t = cid;
        if (pid <= 0) {
            ch.id = null;
            return true;
        }
        while (true) {
            var status: c_int = 0;
            const w = std.c.waitpid(pid, &status, std.c.W.NOHANG);
            if (w == pid) {
                if (ch.stderr) |err_f| {
                    err_f.close(io);
                    ch.stderr = null;
                }
                ch.id = null;
                return true;
            }
            if (w == 0) return false;
            switch (std.c.errno(w)) {
                .INTR => continue,
                .CHILD => {
                    if (ch.stderr) |err_f| {
                        err_f.close(io);
                        ch.stderr = null;
                    }
                    ch.id = null;
                    return true;
                },
                else => return false,
            }
        }
    }

    /// Shut down server and release resources.
    pub fn shutdown(self: *McpServer) void {
        // PSEUDOCODE:
        // 1. Close stdin/stdout pipes once so child sees EOF.
        // 2. If child handle exists with active id:
        //    a. On POSIX, check non-blockingly if already exited/reaped; if still
        //       alive, send SIGTERM and poll with WNOHANG up to 500ms, then SIGKILL.
        //    b. Reap via ch.wait(io) at most once if ch.id is still non-null.
        // 3. Unregister child_pid from orphan-reap protection and clear child_pid.
        // 4. Free discovered tools, HTTP strings, recv_buf, argv_owned, and name.
        const io = main.getIo();
        _ = self.closePipesOnce();

        if (self.child) |*ch| {
            if (comptime builtin.os.tag != .windows) {
                if (ch.id) |cid| {
                    const pid: std.posix.pid_t = cid;
                    if (pid > 0 and !reapChildNoHang(ch, io)) {
                        _ = process_manager.signalProcessPid(@intCast(pid), .TERM);
                        const deadline = utils.milliTimestamp() + 500;
                        while (!reapChildNoHang(ch, io) and utils.milliTimestamp() < deadline) {
                            std.Io.sleep(io, std.Io.Duration.fromMilliseconds(10), .awake) catch {};
                        }
                        if (ch.id != null) {
                            _ = process_manager.signalProcessPid(@intCast(pid), .KILL);
                        }
                    }
                }
            }
            if (ch.id != null) {
                _ = ch.wait(io) catch {};
            }
        }
        if (comptime builtin.os.tag != .windows) {
            if (self.child_pid) |pid| {
                if (pid > 0) process_manager.unprotectChildPid(@intCast(pid));
            }
        }
        self.child_pid = null;
        self.freeDiscoveredTools();

        // Free http strings (no-op for stdio servers).
        self.deinitHttp();

        // Free argv items, recv_buf, and server name.
        self.recv_buf.deinit(self.alloc);
        for (self.argv_owned) |arg| self.alloc.free(arg);
        if (self.argv_owned.len > 0) self.alloc.free(self.argv_owned);
        self.alloc.free(self.name);
    }
};

// ---------------------------------------------------------------------------
// MCP Client Manager
// ---------------------------------------------------------------------------

/// Manages multiple MCP servers, providing unified interface for tool dispatch.
pub const McpClientManager = struct {
    alloc: Allocator,
    /// List of connected servers.
    servers: ArrayList(McpServer),

    /// Initialize empty manager.
    pub fn init(alloc: Allocator) McpClientManager {
        return .{
            .alloc = alloc,
            .servers = ArrayList(McpServer).empty,
        };
    }

    /// Load and connect all servers from configuration file.
    pub fn loadFromConfig(self: *McpClientManager, env_map: *const std.process.Environ.Map, io: std.Io, config_path_override: ?[]const u8) void {
        var path_buf: [512]u8 = undefined;
        const config_path = config_path_override orelse blk: {
            if (env_map.get("MINI_HOME")) |mh| {
                if (mh.len > 0) break :blk std.fmt.bufPrint(&path_buf, "{s}/mcp.json", .{mh}) catch return;
            }
            const home = env_map.get("HOME") orelse "/root";
            break :blk std.fmt.bufPrint(&path_buf, "{s}/.mini/mcp.json", .{home}) catch return;
        };

        const cwd = std.Io.Dir.cwd();
        const file = cwd.openFile(io, config_path, .{}) catch |e| {
            if (e != error.FileNotFound) {
                main.stderrPrint("[mcp] Error reading {s}: {s}\n", .{ config_path, @errorName(e) });
            }
            return;
        };
        defer file.close(io);

        const stat = file.stat(io) catch return;
        if (stat.size > 64 * 1024) return;

        const content = self.alloc.alloc(u8, @intCast(stat.size)) catch return;
        defer self.alloc.free(content);
        const n = utils.readAll(io, file, content) catch return;

        self.parseConfig(content[0..n]);
    }

    fn parseConfig(self: *McpClientManager, config_json: []const u8) void {
        // PSEUDOCODE:
        // 1. Locate servers JSON object (supports both "servers" and standard "mcpServers")
        // 2. Scan each key (server name) and value (server config object)
        // 3. Extract command and spawn server
        const servers_obj = json.findObject(config_json, "servers") orelse json.findObject(config_json, "mcpServers") orelse return;

        var i: usize = 1; // skip {
        while (i < servers_obj.len) {
            if (servers_obj[i] != '"') {
                i += 1;
                continue;
            }

            const name_start = i + 1;
            const name_end = std.mem.indexOfScalarPos(u8, servers_obj, name_start, '"') orelse break;
            const server_name = servers_obj[name_start..name_end];
            i = name_end + 1;

            const match = McpServer.findNextJsonObject(servers_obj, i) orelse break;
            const server_cfg = match.obj;
            i = match.next_idx;

            const command = json.findString(server_cfg, "command");
            const url = json.findString(server_cfg, "url");
            const type_str = json.findString(server_cfg, "type");

            // HTTP server entry: { "url": "...", "headers": {...}, "type": "http" }
            // The explicit "type":"http" marker or bare "url" (without command)
            // both select the HTTP transport.
            const is_http = (url != null and command == null) or
                (type_str != null and std.ascii.eqlIgnoreCase(type_str.?, "http"));

            if (is_http) {
                if (url == null) {
                    main.stderrPrint("[mcp] {s}: type=http requires a \"url\" field, skipping.\n", .{server_name});
                    continue;
                }
                self.spawnHttpServer(server_name, server_cfg) catch |e| {
                    main.stderrPrint("[mcp] Error connecting http server {s}: {s}\n", .{ server_name, @errorName(e) });
                };
                continue;
            }
            if (command == null) continue;

            self.spawnServer(server_name, command.?, server_cfg) catch |e| {
                main.stderrPrint("[mcp] Error spawning {s}: {s}\n", .{ server_name, @errorName(e) });
            };
        }
    }

    /// Connect an HTTP (Streamable HTTP) MCP server via the QuickJS wire module.
    fn spawnHttpServer(self: *McpClientManager, name: []const u8, config_json: []const u8) !void {
        const mcp_js = @import("mcp_js.zig");
        const url = json.findString(config_json, "url") orelse return error.MissingUrl;

        // Build the extra-headers JSON string for the wire module.
        // Preferred source: the "headers" object in the server entry
        //   "headers": { "Authorization": "Bearer <token>" }
        // Backwards compat: "env" object entries are also treated as headers.
        var headers_buf = utils.BufWriter.init(self.alloc);
        defer headers_buf.deinit();
        {
            const w = &headers_buf;
            w.writeByte('{') catch |e| return e;
            var first = true;

            if (json.findObject(config_json, "headers")) |hdr_obj| {
                var it = @import("mcp_header_iter.zig").HttpHeaderIter{ .obj = hdr_obj };
                while (it.next()) |kv| {
                    if (!first) w.writeByte(',') catch |e| return e;
                    w.writeByte('"') catch |e| return e;
                    try writeEscaped(w, kv.key);
                    w.writeAll("\":\"") catch |e| return e;
                    try writeEscaped(w, kv.value);
                    w.writeByte('"') catch |e| return e;
                    first = false;
                }
            }
            if (json.findObject(config_json, "env")) |env_obj| {
                var it = @import("mcp_header_iter.zig").HttpHeaderIter{ .obj = env_obj };
                while (it.next()) |kv| {
                    if (!first) w.writeByte(',') catch |e| return e;
                    w.writeByte('"') catch |e| return e;
                    try writeEscaped(w, kv.key);
                    w.writeAll("\":\"") catch |e| return e;
                    try writeEscaped(w, kv.value);
                    w.writeByte('"') catch |e| return e;
                    first = false;
                }
            }
            w.writeByte('}') catch |e| return e;
        }

        // Ensure the JS wire runtime is up before handshaking.
        _ = try mcp_js.ensureRuntime(self.alloc);

        const name_copy = try self.alloc.dupe(u8, name);
        var server = McpServer{
            .alloc = self.alloc,
            .name = name_copy,
            .tools = .empty,
            .http = .{ .url = "", .headers_json = "{}" },
            .http_url = try self.alloc.dupe(u8, url),
            .http_headers_json = try self.alloc.dupe(u8, headers_buf.list.items),
            // Optional per-server "timeout_ms" (some servers — e.g. mem0
            // extraction — legitimately take minutes to answer a tools/call).
            .http_timeout_ms = json.findInt(config_json, "timeout_ms", i64) orelse 30_000,
        };

        server.handshake() catch |e| {
            main.stderrPrint("[mcp] {s}: http handshake failed ({s}), skipping.\n", .{ name, @errorName(e) });
            server.freeDiscoveredTools();
            server.deinitHttp();
            self.alloc.free(server.name);
            return;
        };
        server.discoverTools() catch |e| {
            main.stderrPrint("[mcp] {s}: http discoverTools failed ({s}), skipping.\n", .{ name, @errorName(e) });
            // discoverTools may have appended some tools before failing; free
            // them and the partial tools list so nothing is leaked.
            server.freeDiscoveredTools();
            server.deinitHttp();
            self.alloc.free(server.name);
            return;
        };

        try self.servers.append(self.alloc, server);
        main.stderrPrint("[mcp] {s}: http server connected ({d} tools)\n", .{ name, server.tools.items.len });
    }

    fn parseArgvList(alloc: Allocator, command: []const u8, config_json: []const u8) ![]const []const u8 {
        var argv = ArrayList([]const u8).empty;
        errdefer {
            for (argv.items) |arg| alloc.free(arg);
            argv.deinit(alloc);
        }
        try argv.append(alloc, try alloc.dupe(u8, command));

        if (json.findArray(config_json, "args")) |args_arr| {
            var j: usize = 1;
            while (j < args_arr.len) {
                if (args_arr[j] == '"') {
                    const arg_start = j + 1;
                    j += 1;
                    while (j < args_arr.len) : (j += 1) {
                        if (args_arr[j] == '\\') {
                            j += 1;
                            continue;
                        }
                        if (args_arr[j] == '"') break;
                    }
                    try argv.append(alloc, try alloc.dupe(u8, args_arr[arg_start..j]));
                    j += 1;
                } else j += 1;
            }
        }
        return try argv.toOwnedSlice(alloc);
    }

    fn populateEnvMap(map: *std.process.Environ.Map, config_json: []const u8) !void {
        const env_obj = json.findObject(config_json, "env") orelse return;

        var i: usize = 1; // skip {
        while (i < env_obj.len) {
            if (env_obj[i] != '"') {
                i += 1;
                continue;
            }
            const key_start = i + 1;
            const key_end = std.mem.indexOfScalarPos(u8, env_obj, key_start, '"') orelse break;
            const key = env_obj[key_start..key_end];
            i = key_end + 1;

            // skip whitespace and colon
            while (i < env_obj.len) : (i += 1) {
                if (env_obj[i] == ':') {
                    i += 1;
                    break;
                }
                if (env_obj[i] != ' ' and env_obj[i] != '\t' and env_obj[i] != '\n' and env_obj[i] != '\r') break;
            }

            // skip whitespace after colon
            while (i < env_obj.len and (env_obj[i] == ' ' or env_obj[i] == '\t' or env_obj[i] == '\n' or env_obj[i] == '\r')) : (i += 1) {}

            // value must be a quoted string
            if (i >= env_obj.len or env_obj[i] != '"') break;
            const val_start = i + 1;
            const val_end = std.mem.indexOfScalarPos(u8, env_obj, val_start, '"') orelse break;
            const val = env_obj[val_start..val_end];
            i = val_end + 1;

            try map.put(key, val);
        }
    }

    fn spawnServer(self: *McpClientManager, name: []const u8, command: []const u8, config_json: []const u8) !void {
        // PSEUDOCODE:
        // 1. Build argv from command and args array
        // 2. If config specifies "env", clone parent env_map and apply overrides
        // 3. Spawn child process with piped stdin/stdout
        // 4. Complete handshake and discover tools
        const argv_slice = try parseArgvList(self.alloc, command, config_json);

        var child_env_map_opt: ?std.process.Environ.Map = null;
        defer if (child_env_map_opt) |*m| m.deinit();

        if (json.findObject(config_json, "env") != null) {
            const base_map = main.getEnvironMap();
            var child_map = if (base_map) |bm|
                try bm.clone(self.alloc)
            else
                std.process.Environ.Map.init(self.alloc);
            errdefer child_map.deinit();

            try populateEnvMap(&child_map, config_json);
            child_env_map_opt = child_map;
        }

        var child = try std.process.spawn(main.g_io, .{
            .argv = argv_slice,
            .environ_map = if (child_env_map_opt) |*m| m else null,
            .stdin = .pipe,
            .stdout = .pipe,
        });
        if (comptime builtin.os.tag != .windows) {
            if (child.id) |pid| {
                if (pid > 0) process_manager.protectChildPid(@intCast(pid));
            }
        }

        const name_copy = self.alloc.dupe(u8, name) catch |e| {
            if (comptime builtin.os.tag != .windows) {
                if (child.id) |pid| {
                    if (pid > 0) process_manager.unprotectChildPid(@intCast(pid));
                }
            }
            if (child.stdin) |f| {
                f.close(main.g_io);
                child.stdin = null;
            }
            if (child.stdout) |f| {
                f.close(main.g_io);
                child.stdout = null;
            }
            if (child.id != null) _ = child.wait(main.g_io) catch {};
            for (argv_slice) |arg| self.alloc.free(arg);
            self.alloc.free(argv_slice);
            return e;
        };
        var server = McpServer{
            .alloc = self.alloc,
            .name = name_copy,
            .child = child,
            .child_pid = child.id,
            .stdin_file = child.stdin,
            .stdout_file = child.stdout,
            .tools = .empty,
            .argv_owned = argv_slice,
        };

        server.handshake() catch |e| {
            main.stderrPrint("[mcp] {s}: handshake failed ({s}), skipping.\n", .{ name, @errorName(e) });
            server.shutdown();
            return;
        };
        server.discoverTools() catch |e| {
            main.stderrPrint("[mcp] {s}: discoverTools failed ({s}), skipping.\n", .{ name, @errorName(e) });
            server.shutdown();
            return;
        };

        try self.servers.append(self.alloc, server);
    }

    /// Find and invoke tool by prefixed name. Returns null if not found.
    pub fn callTool(self: *McpClientManager, prefixed_name: []const u8, arguments_json: []const u8) ?[]u8 {
        for (self.servers.items) |*server| {
            for (server.tools.items) |tool| {
                if (std.mem.eql(u8, tool.prefixed_name, prefixed_name)) {
                    return server.callTool(tool.tool_name, arguments_json) catch null;
                }
            }
        }
        return null;
    }

    /// Get list of all remote tools as ToolDefinition to send to API.
    /// Result must be freed by caller.
    pub fn getToolDefinitions(self: *const McpClientManager, alloc: Allocator) []proto.ToolDefinition {
        var total: usize = 0;
        for (self.servers.items) |s| total += s.tools.items.len;
        if (total == 0) return &.{};

        const defs = alloc.alloc(proto.ToolDefinition, total) catch return &.{};
        var idx: usize = 0;
        for (self.servers.items) |s| {
            for (s.tools.items) |t| {
                defs[idx] = .{
                    .name = t.prefixed_name,
                    .description = t.description,
                    .input_schema_json = t.input_schema_json,
                };
                idx += 1;
            }
        }
        return defs;
    }

    /// Total count of available MCP tools.
    pub fn toolCount(self: *const McpClientManager) usize {
        var n: usize = 0;
        for (self.servers.items) |s| n += s.tools.items.len;
        return n;
    }

    /// Terminate all servers and free memory.
    pub fn deinit(self: *McpClientManager) void {
        for (self.servers.items) |*s| s.shutdown();
        self.servers.deinit(self.alloc);
    }
};

test "mcp parseConfig accepts servers and mcpServers" {
    // PSEUDOCODE:
    // 1. Initialize McpClientManager with testing allocator.
    // 2. Call parseConfig with JSON using "mcpServers" key and "servers" key.
    // 3. Verify manager does not crash or leak memory.
    const alloc = std.testing.allocator;
    var mgr = McpClientManager.init(alloc);
    defer mgr.deinit();

    mgr.parseConfig("{\"mcpServers\":{}}");
    try std.testing.expectEqual(@as(usize, 0), mgr.toolCount());

    mgr.parseConfig("{\"servers\":{}}");
    try std.testing.expectEqual(@as(usize, 0), mgr.toolCount());
}

// Reproduces the exact allocation+cleanup sequence of spawnHttpServer's fail
// paths so a regression that leaks the server name / http strings / partially
// discovered tools is caught at compile-test time.
//
// Two shapes are covered:
//   (a) handshake fails  -> tools is still .empty (nothing appended)
//   (b) discoverTools fails -> one tool was appended before the failure
// In both cases the production code runs the identical 3-line cleanup:
//   server.freeDiscoveredTools();
//   server.deinitHttp();
//   self.alloc.free(server.name);
// If that cleanup is incomplete, DebugAllocator deinit at the end panics.
test "mcp spawnHttpServer fail path frees name/http/tools (no leak)" {
    var gpa = std.heap.DebugAllocator(.{ .stack_trace_frames = 16 }){};
    const alloc = gpa.allocator();

    // (a) handshake fail: .empty tools list, owned name + http strings.
    {
        const name = try alloc.dupe(u8, "memsvc");
        const url = try alloc.dupe(u8, "http://127.0.0.1:1/mcp");
        const hdrs = try alloc.dupe(u8, "{}");
        var server = McpServer{
            .alloc = alloc,
            .name = name,
            .tools = .empty,
            .http = .{ .url = "", .headers_json = "{}" },
            .http_url = url,
            .http_headers_json = hdrs,
        };
        // ---- exact production fail-path cleanup ----
        server.freeDiscoveredTools();
        server.deinitHttp();
        alloc.free(name);
        // (releases url + hdrs owned by deinitHttp above)
    }

    // (b) discoverTools fail: one tool appended with 4 owned strings.
    {
        const name = try alloc.dupe(u8, "memsvc");
        const url = try alloc.dupe(u8, "http://127.0.0.1:1/mcp");
        const hdrs = try alloc.dupe(u8, "{}");
        var server = McpServer{
            .alloc = alloc,
            .name = name,
            .tools = .empty,
            .http = .{ .url = "", .headers_json = "{}" },
            .http_url = url,
            .http_headers_json = hdrs,
        };
        try server.tools.append(alloc, .{
            .server_name = server.name,
            .tool_name = try alloc.dupe(u8, "add"),
            .prefixed_name = try alloc.dupe(u8, "memsvc__add"),
            .description = try alloc.dupe(u8, "add two ints"),
            .input_schema_json = try alloc.dupe(u8, "{}"),
        });
        // ---- exact production fail-path cleanup ----
        server.freeDiscoveredTools();
        server.deinitHttp();
        alloc.free(name);
    }

    // DebugAllocator panics here if ANY allocation from either block leaked.
    try std.testing.expectEqual(std.heap.Check.ok, gpa.deinit());
}

test "mcp HTTP server defaults child/pipes to null and shuts down cleanly (#33)" {
    const alloc = std.testing.allocator;
    var server = McpServer{
        .alloc = alloc,
        .name = try alloc.dupe(u8, "http-only"),
        .tools = .empty,
        .http = .{ .url = "", .headers_json = "{}" },
        .http_url = try alloc.dupe(u8, "http://127.0.0.1:1/mcp"),
        .http_headers_json = try alloc.dupe(u8, "{}"),
    };
    try std.testing.expect(server.child == null);
    try std.testing.expect(server.child_pid == null);
    try std.testing.expect(server.stdin_file == null);
    try std.testing.expect(server.stdout_file == null);
    try std.testing.expect(!server.closePipesOnce());
    // Full teardown must succeed without touching uninitialized child memory or leaking.
    server.shutdown();
}

test "mcp shutdown handles already-reaped child without Child.wait panic" {
    if (comptime builtin.os.tag == .windows) return;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    const pid = child.id.?;

    // Simulate external reap (e.g. subreaper sweep before shutdown) leaving ECHILD.
    var status: c_int = 0;
    while (true) {
        const w = std.c.waitpid(pid, &status, 0);
        if (w < 0 and std.c.errno(w) == .INTR) continue;
        break;
    }

    var server = McpServer{
        .alloc = alloc,
        .name = try alloc.dupe(u8, "already-reaped"),
        .child = child,
        .child_pid = pid,
        .stdin_file = child.stdin,
        .stdout_file = child.stdout,
        .tools = .empty,
    };
    server.shutdown();
}

test "mcp shutdown escalates to SIGKILL when child ignores SIGTERM" {
    if (comptime builtin.os.tag == .windows) return;

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    var server = McpServer{
        .alloc = alloc,
        .name = try alloc.dupe(u8, "term-ignoring"),
        .child = child,
        .child_pid = child.id,
        .stdin_file = child.stdin,
        .stdout_file = child.stdout,
        .tools = .empty,
    };
    const t0 = utils.milliTimestamp();
    server.shutdown();
    const elapsed_ms = utils.milliTimestamp() - t0;
    try std.testing.expect(elapsed_ms < 3000);
}

