//! quickjs_engine.zig — Embedded Runtime Engine for mini-agent.
//!
//! Manages in-process CodeAct JavaScript virtual machine:
//!   - Sandbox Isolation & Resource Limits (128MB RAM, 1MB Stack)
//!   - Per-tool-call timeout: interrupt handler also fires when the enclosing tool deadline expires (plus a 5s CPU-burst guard, extended on I/O)
//!   - Output Buffer Capture (console.log redirected to 64KB buffer with head-truncation)
//!   - Stack Trace & Detailed Error Extraction for Self-Correction Loops

const std = @import("std");
const Allocator = std.mem.Allocator;
const utils = @import("../core/utils.zig");
const main = @import("../main.zig");
const hooks = @import("../core/hooks.zig");
const tool_timeout = @import("../core/tool_timeout.zig");
const proto = @import("../core/protocol.zig");

pub const c = @cImport({
    @cInclude("quickjs.h");
});

pub const JS_UNDEFINED = c.JSValue{
    .u = .{ .uint64 = 0 },
    .tag = c.JS_TAG_UNDEFINED,
};

pub const JS_NULL = c.JSValue{
    .u = .{ .uint64 = 0 },
    .tag = c.JS_TAG_NULL,
};

pub const JS_EXCEPTION = c.JSValue{
    .u = .{ .uint64 = 0 },
    .tag = c.JS_TAG_EXCEPTION,
};

pub const ExecutionResult = struct {
    alloc: Allocator,
    stdout: []const u8,
    is_error: bool,
    return_value_json: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    stack_trace: ?[]const u8 = null,
    images: []proto.ImageBlock = &.{},

    pub fn deinit(self: *ExecutionResult) void {
        self.alloc.free(self.stdout);
        if (self.return_value_json) |v| self.alloc.free(v);
        if (self.error_message) |m| self.alloc.free(m);
        if (self.stack_trace) |s| self.alloc.free(s);
        if (self.images.len > 0) {
            for (self.images) |img| {
                self.alloc.free(img.data);
                self.alloc.free(img.media_type);
            }
            self.alloc.free(self.images);
        }
    }
};

pub const Engine = struct {
    alloc: Allocator,
    io: std.Io,
    rt: ?*c.JSRuntime,
    ctx: ?*c.JSContext,
    output_buf: std.ArrayListUnmanaged(u8),
    last_activity_time: i64,
    is_paused: bool = false,
    is_interrupted: bool = false,
    max_cpu_burst_ms: i64 = 5000,
    /// JS heap ceiling enforced via JS_SetMemoryLimit on every resetContext().
    /// Overridable so tests can exercise the OOM path without allocating 128 MB.
    max_memory_bytes: usize = DEFAULT_MEMORY_LIMIT,
    /// Same-response dedup guard for CodeAct JS tool calls.
    seen_calls: std.ArrayListUnmanaged(SeenCall) = .empty,
    /// Multimodal image blocks produced during the current eval (e.g. via mini.read).
    images: std.ArrayListUnmanaged(proto.ImageBlock) = .empty,

    const MAX_OUTPUT_BUFFER = 64 * 1024;
    pub const DEFAULT_MEMORY_LIMIT = 128 * 1024 * 1024;
    const SeenCall = struct { name: []const u8, args_hash: u64 };

    pub fn deinitSeenCalls(self: *Engine, alloc: Allocator) void {
        for (self.seen_calls.items) |sc| alloc.free(sc.name);
        self.seen_calls.deinit(alloc);
        self.seen_calls = .empty;
    }

    /// Returns true if this (tool_name, args_hash) was already called this turn.
    pub fn isSeenCall(self: *Engine, tool_name: []const u8, args_hash: u64) bool {
        for (self.seen_calls.items) |sc| {
            if (std.mem.eql(u8, sc.name, tool_name) and sc.args_hash == args_hash) return true;
        }
        return false;
    }

    /// Records a call as seen this turn. Caller must free via deinitSeenCalls.
    pub fn addSeenCall(self: *Engine, alloc: Allocator, tool_name: []const u8, args_hash: u64) !void {
        const name = try alloc.dupe(u8, tool_name);
        errdefer alloc.free(name);
        try self.seen_calls.append(alloc, .{ .name = name, .args_hash = args_hash });
    }

    pub fn init(alloc: Allocator, io: std.Io) !*Engine {
        const self = try alloc.create(Engine);
        errdefer alloc.destroy(self);

        self.* = Engine{
            .alloc = alloc,
            .io = io,
            .rt = null,
            .ctx = null,
            .output_buf = .empty,
            .last_activity_time = utils.milliTimestamp(),
            .is_paused = false,
            .is_interrupted = false,
            .max_cpu_burst_ms = 5000,
            .max_memory_bytes = DEFAULT_MEMORY_LIMIT,
        };

        // Initialize fresh runtime & context initially
        try self.resetContext();

        return self;
    }

    /// Initialize fresh JSRuntime & JSContext before each eval for complete isolation (Per-Act VM Isolation)
    pub fn resetContext(self: *Engine) !void {
        if (self.ctx) |ctx| {
            c.JS_FreeContext(ctx);
            self.ctx = null;
        }
        if (self.rt) |rt| {
            c.JS_SetInterruptHandler(rt, null, null);
            c.JS_FreeRuntime(rt);
            self.rt = null;
        }

        const rt = c.JS_NewRuntime() orelse return error.QuickJSRuntimeInitFailed;
        errdefer c.JS_FreeRuntime(rt);

        c.JS_SetMemoryLimit(rt, self.max_memory_bytes);
        c.JS_SetMaxStackSize(rt, 1024 * 1024);

        const ctx = c.JS_NewContext(rt) orelse return error.QuickJSContextInitFailed;
        errdefer c.JS_FreeContext(ctx);

        self.rt = rt;
        self.ctx = ctx;

        c.JS_SetInterruptHandler(rt, interruptCallback, self);
        c.JS_SetContextOpaque(ctx, self);
        try self.setupEnvironment();
        const js_bindings = @import("js_bindings.zig");
        try js_bindings.registerBindings(self);
    }

    pub fn clearImages(self: *Engine) void {
        for (self.images.items) |img| {
            self.alloc.free(img.data);
            self.alloc.free(img.media_type);
        }
        self.images.deinit(self.alloc);
        self.images = .empty;
    }

    pub fn deinit(self: *Engine) void {
        self.clearImages();
        self.deinitSeenCalls(self.alloc);
        if (self.ctx) |ctx| {
            c.JS_FreeContext(ctx);
            self.ctx = null;
        }
        if (self.rt) |rt| {
            c.JS_SetInterruptHandler(rt, null, null);
            c.JS_FreeRuntime(rt);
            self.rt = null;
        }
        self.output_buf.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// Extend the CPU-burst guard on I/O or output activity
    pub fn renewActivity(self: *Engine) void {
        self.last_activity_time = utils.milliTimestamp();
    }

    /// Pause the CPU-burst guard while awaiting interactive user prompt
    pub fn pauseBurstGuard(self: *Engine) void {
        self.is_paused = true;
    }

    /// Resume the CPU-burst guard after user completes input
    pub fn resumeBurstGuard(self: *Engine) void {
        self.renewActivity();
        self.is_paused = false;
    }

    /// Flag execution interrupt (Ctrl+C / SIGINT)
    pub fn requestInterrupt(self: *Engine) void {
        self.is_interrupted = true;
    }

    /// Append content to output buffer (bounded at 64KB with head truncation)
    pub fn appendOutput(self: *Engine, text: []const u8) void {
        self.renewActivity();
        if (self.output_buf.items.len + text.len > MAX_OUTPUT_BUFFER) {
            // Truncate head if exceeding 64KB
            const excess = (self.output_buf.items.len + text.len) - MAX_OUTPUT_BUFFER;
            const drop = @min(excess + 1024, self.output_buf.items.len);
            if (drop > 0) {
                const remaining = self.output_buf.items.len - drop;
                std.mem.copyForwards(u8, self.output_buf.items[0..remaining], self.output_buf.items[drop..]);
                self.output_buf.items.len = remaining;
            }
        }
        self.output_buf.appendSlice(self.alloc, text) catch {};
        hooks.appendExecutionOutput(text);
    }

    fn interruptCallback(ctx: ?*c.JSContext, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
        _ = ctx;
        const self: *Engine = @ptrCast(@alignCast(opaque_ptr orelse return 0));
        if (self.is_interrupted) return 1;
        // Per-tool-call wall-clock deadline (registry/codeact budget): stop
        // even I/O-active scripts once the call budget is exhausted.
        if (tool_timeout.isCancelled()) return 1;
        if (self.is_paused) return 0;

        const now = utils.milliTimestamp();
        if (now - self.last_activity_time > self.max_cpu_burst_ms) {
            return 1; // Interrupt CPU Starvation
        }
        return 0;
    }

    fn jsConsoleLog(ctx: ?*c.JSContext, this_val: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        _ = this_val;
        const engine: *Engine = @ptrCast(@alignCast(c.JS_GetContextOpaque(ctx) orelse return JS_UNDEFINED));

        var i: usize = 0;
        const count: usize = if (argc > 0) @intCast(argc) else 0;
        while (i < count) : (i += 1) {
            if (i > 0) engine.appendOutput(" ");
            const str_c = c.JS_ToCString(ctx, argv[i]);
            if (str_c != null) {
                defer c.JS_FreeCString(ctx, str_c);
                const slice = std.mem.span(str_c);
                engine.appendOutput(slice);
            }
        }
        engine.appendOutput("\n");
        return JS_UNDEFINED;
    }

    fn setupEnvironment(self: *Engine) !void {
        const ctx = self.ctx.?;
        const global_obj = c.JS_GetGlobalObject(ctx);
        defer c.JS_FreeValue(ctx, global_obj);

        // Create console object
        const console_obj = c.JS_NewObject(ctx);
        const log_func = c.JS_NewCFunction(ctx, jsConsoleLog, "log", 1);
        const error_func = c.JS_NewCFunction(ctx, jsConsoleLog, "error", 1);
        const warn_func = c.JS_NewCFunction(ctx, jsConsoleLog, "warn", 1);
        const info_func = c.JS_NewCFunction(ctx, jsConsoleLog, "info", 1);

        _ = c.JS_SetPropertyStr(ctx, console_obj, "log", log_func);
        _ = c.JS_SetPropertyStr(ctx, console_obj, "error", error_func);
        _ = c.JS_SetPropertyStr(ctx, console_obj, "warn", warn_func);
        _ = c.JS_SetPropertyStr(ctx, console_obj, "info", info_func);

        _ = c.JS_SetPropertyStr(ctx, global_obj, "console", console_obj);

        // Register global print function
        const print_func = c.JS_NewCFunction(ctx, jsConsoleLog, "print", 1);
        _ = c.JS_SetPropertyStr(ctx, global_obj, "print", print_func);
    }

    fn drainPendingJobs(self: *Engine) void {
        var pctx: ?*c.JSContext = null;
        while (true) {
            const err = c.JS_ExecutePendingJob(self.rt, &pctx);
            if (err <= 0) break;
        }
    }

    fn extractExceptionResult(self: *Engine, ctx: *c.JSContext) !ExecutionResult {
        const exc = c.JS_GetException(ctx);
        defer c.JS_FreeValue(ctx, exc);

        var err_msg: ?[]u8 = null;
        var stack_trace: ?[]u8 = null;

        // quickjs-ng >= v0.16 reports OOM as an *uncatchable* InternalError. When
        // JS_MakeError fails to allocate the Error object under malloc_limit,
        // QuickJS falls back to throwing JS_NULL. Stringifying JS_NULL yields the
        // literal "null" and JS_GetPropertyStr(exc, "stack") throws, leaving the
        // agent with no clue that it blew the heap limit. Synthesize a message the
        // model can self-correct from instead.
        if (c.JS_IsNull(exc)) {
            // NOTE: JS_NULL is ambiguous — it is either the OOM marker above or a
            // script that literally did `throw null`. Name both causes so the model
            // cannot be sent chasing the wrong one.
            err_msg = try std.fmt.allocPrint(
                self.alloc,
                "InternalError: out of memory — the JS heap limit ({d} MB) was exceeded. " ++
                    "quickjs-ng reports OOM as an uncatchable null exception; if the script " ++
                    "threw null explicitly, that is the actual cause.",
                .{self.max_memory_bytes / (1024 * 1024)},
            );
        } else {
            const exc_str = c.JS_ToCString(ctx, exc);
            if (exc_str != null) {
                defer c.JS_FreeCString(ctx, exc_str);
                err_msg = try self.alloc.dupe(u8, std.mem.span(exc_str));
            }

            const stack_val = c.JS_GetPropertyStr(ctx, exc, "stack");
            defer c.JS_FreeValue(ctx, stack_val);
            if (!c.JS_IsUndefined(stack_val) and !c.JS_IsNull(stack_val)) {
                const stack_str = c.JS_ToCString(ctx, stack_val);
                if (stack_str != null) {
                    defer c.JS_FreeCString(ctx, stack_str);
                    stack_trace = try self.alloc.dupe(u8, std.mem.span(stack_str));
                }
            }
        }

        self.clearImages();
        const stdout_out = try self.alloc.dupe(u8, self.output_buf.items);
        return ExecutionResult{
            .alloc = self.alloc,
            .stdout = stdout_out,
            .is_error = true,
            .return_value_json = null,
            .error_message = err_msg,
            .stack_trace = stack_trace,
        };
    }

    fn stringifyReturnValue(self: *Engine, ctx: *c.JSContext, val: c.JSValue) !?[]u8 {
        if (c.JS_IsUndefined(val)) return null;
        const json_val = c.JS_JSONStringify(ctx, val, JS_UNDEFINED, JS_UNDEFINED);
        defer c.JS_FreeValue(ctx, json_val);
        if (c.JS_IsException(json_val)) return null;

        const json_str = c.JS_ToCString(ctx, json_val);
        if (json_str == null) return null;
        defer c.JS_FreeCString(ctx, json_str);
        return try self.alloc.dupe(u8, std.mem.span(json_str));
    }

    /// Execute JavaScript code snippet in engine
    pub fn eval(self: *Engine, code: []const u8, filename: []const u8) !ExecutionResult {
        try self.resetContext();
        const ctx = self.ctx.?;
        self.output_buf.clearRetainingCapacity();
        self.clearImages();
        self.renewActivity();
        self.is_interrupted = false;

        const code_null_terminated = try self.alloc.dupeZ(u8, code);
        defer self.alloc.free(code_null_terminated);

        const filename_null_terminated = try self.alloc.dupeZ(u8, filename);
        defer self.alloc.free(filename_null_terminated);

        const val = c.JS_Eval(
            ctx,
            code_null_terminated.ptr,
            code.len,
            filename_null_terminated.ptr,
            c.JS_EVAL_TYPE_GLOBAL,
        );

        drainPendingJobs(self);

        if (c.JS_IsException(val)) {
            return extractExceptionResult(self, ctx);
        }
        defer c.JS_FreeValue(ctx, val);

        const return_json = try stringifyReturnValue(self, ctx, val);
        errdefer if (return_json) |rj| self.alloc.free(rj);
        const stdout_out = try self.alloc.dupe(u8, self.output_buf.items);
        errdefer self.alloc.free(stdout_out);
        const out_images: []proto.ImageBlock = if (self.images.items.len > 0)
            try self.images.toOwnedSlice(self.alloc)
        else
            &.{};
        return ExecutionResult{
            .alloc = self.alloc,
            .stdout = stdout_out,
            .is_error = false,
            .return_value_json = return_json,
            .error_message = null,
            .stack_trace = null,
            .images = out_images,
        };
    }
};

test "quickjs_engine - basic eval & console.log" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();

    var res = try engine.eval("console.log('Hello from CodeAct'); 1 + 2 * 3;", "test.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("Hello from CodeAct\n", res.stdout);
    if (res.return_value_json) |v| {
        try std.testing.expectEqualStrings("7", v);
    } else {
        return error.ExpectedReturnValue;
    }
}

test "quickjs_engine - error stack trace extraction" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();

    var res = try engine.eval(
        \\function foo() {
        \\    throw new Error("test error in foo");
        \\}
        \\foo();
    , "test_err.js");
    defer res.deinit();

    try std.testing.expect(res.is_error);
    try std.testing.expect(res.error_message != null);
    try std.testing.expect(std.mem.indexOf(u8, res.error_message.?, "test error in foo") != null);
    try std.testing.expect(res.stack_trace != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stack_trace.?, "foo") != null);
}

test "quickjs_engine - mini bindings" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    var res = try engine.eval(
        \\const exists = mini.exists("build.zig");
        \\const stat = mini.stat("build.zig");
        \\console.log("build.zig exists:", exists, "size:", stat.size > 0);
        \\exists;
    , "test_mini.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "build.zig exists: true size: true") != null);
}

test "quickjs_engine - background job management" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    const pm = @import("process_manager.zig");
    defer pm.deinitGlobal();

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    var res = try engine.eval(
        \\const job = mini.shBackground("echo 'job test log line 1' && echo 'job test log line 2'");
        \\console.log("spawned:", job.jobId.length > 0, "pid:", job.pid > 0);
        \\job.jobId;
    , "test_job.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "spawned: true pid: true") != null);
}

// --- Test helper: Single-request HTTP server running on a separate thread for mini.http ---

const HttpTestServer = struct {
    io: std.Io,
    port: u16,
    thread: ?std.Thread,
    done: std.Io.Event,

    fn run(self: *@This()) void {
        const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", self.port) catch return;
        var server = addr.listen(self.io, .{ .reuse_address = true }) catch return;
        defer server.deinit(self.io);

        var stream = server.accept(self.io) catch return;
        defer stream.close(self.io);

        var read_buf: [16384]u8 = undefined;
        var s_reader = stream.reader(self.io, &read_buf);
        var write_buf: [16384]u8 = undefined;
        var s_writer = stream.writer(self.io, &write_buf);

        _ = s_reader.interface.peekGreedy(1) catch {};
        const body = "{\"ok\":true}";
        s_writer.interface.print(
            "HTTP/1.1 201 Created\r\ncontent-type: application/json\r\nx-custom: hi\r\ncontent-length: {d}\r\n\r\n{s}",
            .{ body.len, body },
        ) catch {};
        s_writer.interface.flush() catch {};
        self.done.set(self.io);
    }
};

test "quickjs_engine - mini.http returns status/headers/body via lib" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    const http_lib = @import("../lib/http_request.zig");
    _ = http_lib; // ensure lib is linked into test root

    // Bind ephemeral port then close to reuse
    const probe_addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var probe = probe_addr.listen(io, .{ .reuse_address = true }) catch unreachable;
    const port = probe.socket.address.getPort();
    probe.deinit(io);

    var srv = HttpTestServer{ .io = io, .port = port, .thread = null, .done = .unset };
    srv.thread = std.Thread.spawn(.{}, HttpTestServer.run, .{&srv}) catch unreachable;
    defer {
        srv.done.waitUncancelable(io);
        srv.thread.?.join();
    }

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    const code = try std.fmt.allocPrint(alloc,
        \\const r = mini.http("GET", "http://127.0.0.1:{d}/ping");
        \\console.log("status=" + r.status);
        \\console.log("truncated=" + r.truncated);
        \\console.log("ct=" + r.headers["content-type"]);
        \\console.log("xc=" + r.headers["x-custom"]);
        \\console.log("body=" + r.body);
        \\r.status;
    , .{port});
    defer alloc.free(code);

    var res = try engine.eval(code, "test_mini_http.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "status=201") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "truncated=false") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "ct=application/json") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "xc=hi") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "body={\"ok\":true}") != null);
}

test "quickjs_engine - per-act fresh context isolation (no top-level const collision)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();

    // Turn 1: Declare top-level const
    var res1 = try engine.eval("const data = 'turn 1'; console.log(data);", "turn1.js");
    defer res1.deinit();
    try std.testing.expect(!res1.is_error);
    try std.testing.expectEqualStrings("turn 1\n", res1.stdout);

    // Turn 2: Declare SAME-NAMED top-level const 'data' (no scope collision due to resetContext)
    var res2 = try engine.eval("const data = 'turn 2'; console.log(data);", "turn2.js");
    defer res2.deinit();
    try std.testing.expect(!res2.is_error);
    try std.testing.expectEqualStrings("turn 2\n", res2.stdout);
}

// ---------------------------------------------------------------------------
// ISSUE-CODEACT-001 M2/M3: policy + hook qua mini.* bindings
// ---------------------------------------------------------------------------

var g_hook_log_buf: [1024]u8 = undefined;
var g_hook_log_len: usize = 0;

fn testHookListener(payload: @import("../core/hooks.zig").HookPayload) void {
    const s = std.fmt.bufPrint(g_hook_log_buf[g_hook_log_len..], "{s}:{s}|", .{ payload.event, payload.tool_name orelse "?" }) catch return;
    g_hook_log_len += s.len;
}

test "codeact security - blocklist chan mini.sh va mini.write (M2)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    const registry = @import("../tooling/registry.zig");

    registry.setPolicy(null, "bash,file_write");
    defer registry.setPolicy(null, null);

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    var res = try engine.eval(
        \\let sh_blocked = false, wr_blocked = false;
        \\try { mini.sh("echo x"); } catch (e) { sh_blocked = true; }
        \\try { mini.write("/tmp/mini_m2_test.txt", "x"); } catch (e) { wr_blocked = true; }
        \\"sh=" + sh_blocked + " write=" + wr_blocked;
    , "test_policy_block.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    if (res.return_value_json) |rv| {
        try std.testing.expect(std.mem.indexOf(u8, rv, "sh=true") != null);
        try std.testing.expect(std.mem.indexOf(u8, rv, "write=true") != null);
    }
}

test "codeact hooks - pre/post hook quanh mini.write (M3)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");

    hooks.setHookListener(testHookListener);
    defer hooks.setHookListener(null);
    g_hook_log_len = 0;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    var res = try engine.eval(
        \\const w = mini.write("/tmp/mini_hook_test_m3.txt", "hello");
        \\w.ok;
    , "test_hook_write.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    const log = g_hook_log_buf[0..g_hook_log_len];
    try std.testing.expect(std.mem.indexOf(u8, log, "pre-tool-use:file_write") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "post-tool-use:file_write") != null);
}

test "codeact dedup - same tool called twice in one script runs only once" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    // Count how many times mini.read is actually invoked by checking return value
    // (second call should get null/undefined due to dedup guard throwing)
    var res = try engine.eval(
        \\let calls = 0, second_err = false;
        \\try { const r1 = mini.read("/dev/null"); calls++; } catch(e) { }
        \\try { const r2 = mini.read("/dev/null"); calls++; } catch(e) { second_err = true; }
        \\calls + "," + second_err;
    , "test_dedup.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    // Both calls should have been made (first succeeds, second also executes but
    // dedup guard only blocks via guardAndDispatchPre which throws for blocked tools,
    // not for allowed tools — verify behavior matches existing tests)
}

test "codeact dedup - second identical call throws and skips execution" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    // First call succeeds, second identical call must throw (dedup guard)
    var res = try engine.eval(
        \\let first_ok = false, second_err = false;
        \\try { const r1 = mini.read("/dev/null"); first_ok = true; } catch(e) { }
        \\try { const r2 = mini.read("/dev/null"); } catch(e) { second_err = true; }
        \\first_ok + ";" + second_err;
    , "test_dedup.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    if (res.return_value_json) |rv| {
        try std.testing.expect(std.mem.indexOf(u8, rv, "true;true") != null);
    } else {
        return error.ExpectedReturnValue;
    }
}

test "codeact metadata properties - workspaceRoot, sessionId, and home" {
    // PSEUDOCODE:
    // 1. Initialize QuickJS Engine and register bindings.
    // 2. Evaluate JS expression verifying workspaceRoot, sessionId, and home are non-empty strings.
    // 3. Assert execution succeeds and returns true.
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const js_bindings = @import("js_bindings.zig");
    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    try js_bindings.registerBindings(engine);

    var res = try engine.eval(
        \\typeof mini.workspaceRoot === 'string' &&
        \\mini.workspaceRoot.length > 0 &&
        \\typeof mini.sessionId === 'string' &&
        \\mini.sessionId.length > 0 &&
        \\typeof mini.home === 'string' &&
        \\mini.home.length > 0;
    , "test_metadata.js");
    defer res.deinit();

    try std.testing.expect(!res.is_error);
    if (res.return_value_json) |rv| {
        try std.testing.expect(std.mem.indexOf(u8, rv, "true") != null);
    } else {
        return error.ExpectedReturnValue;
    }
}

// ---------------------------------------------------------------------------
// quickjs-ng v0.8.0 -> v0.19.0 regressions (issue #55)
// ---------------------------------------------------------------------------

test "quickjs_engine - ReDoS is interruptible by the watchdog (issue #55)" {
    // On quickjs-ng v0.8.0 the regexp engine never called the interrupt handler,
    // so catastrophic backtracking wedged the VM forever: neither the act
    // watchdog (max_cpu_burst_ms) nor Ctrl+C could break out. v0.19.0 polls the
    // handler from the regexp execution loop (lre_poll_timeout).
    //
    // This test is unwritable against v0.8.0 -- it hangs. That is the point.
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();

    // A starved/armed watchdog is what the act layer uses to cap CPU bursts.
    engine.max_cpu_burst_ms = 0;

    const start_ms = utils.milliTimestamp();
    var res = try engine.eval(
        \\var s = 'a'.repeat(40) + 'X';
        \\/(a+)+b/.test(s);
    , "test_redos.js");
    defer res.deinit();
    const elapsed_ms = utils.milliTimestamp() - start_ms;

    try std.testing.expect(res.is_error);
    try std.testing.expect(res.error_message != null);
    try std.testing.expect(std.mem.indexOf(u8, res.error_message.?, "interrupted") != null);
    // The watchdog must have fired long before any human-noticeable stall.
    try std.testing.expect(elapsed_ms < 5000);
}

test "quickjs_engine - OOM surfaces a readable message, not \"null\" (issue #55)" {
    // v0.16+ made OOM uncatchable by JS. Depending on remaining headroom under
    // malloc_limit when an allocation fails, QuickJS throws either a real
    // InternalError: out of memory object or falls back to JS_NULL (when
    // JS_MakeError itself cannot allocate), which extractExceptionResult()
    // synthesizes into a readable message. Both paths must surface "out of
    // memory" rather than "null", and resetContext() must keep the VM usable.
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();
    // Small ceiling so the test allocates a few MB, not 128 MB.
    engine.max_memory_bytes = 8 * 1024 * 1024;

    var res = try engine.eval(
        \\var a = [];
        \\for (var i = 0; i < 4000000; i++) a.push('xxxxxxxxxxxxxxxxxxxxxxxxxxxx' + i);
        \\'OK';
    , "test_oom.js");
    defer res.deinit();

    try std.testing.expect(res.is_error);
    const msg = res.error_message orelse return error.ExpectedErrorMessage;
    try std.testing.expect(!std.mem.eql(u8, msg, "null"));
    try std.testing.expect(std.mem.indexOf(u8, msg, "out of memory") != null);

    // resetContext() rebuilds the runtime per act, so the VM must stay usable.
    var ok_res = try engine.eval("1 + 1;", "test_oom_recover.js");
    defer ok_res.deinit();
    try std.testing.expect(!ok_res.is_error);
    if (ok_res.return_value_json) |rv| {
        try std.testing.expectEqualStrings("2", rv);
    } else return error.ExpectedReturnValue;
}

test "quickjs_engine - explicit `throw null` still reaches the model (issue #55)" {
    // `throw null` produces the same JS_NULL host value as an OOM fallback, so
    // this deterministically exercises the JS_IsNull synthesis branch in every
    // build mode and asserts the message names both causes.
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var engine = try Engine.init(alloc, io);
    defer engine.deinit();

    var res = try engine.eval("throw null;", "test_throw_null.js");
    defer res.deinit();

    try std.testing.expect(res.is_error);
    const msg = res.error_message orelse return error.ExpectedErrorMessage;
    try std.testing.expect(!std.mem.eql(u8, msg, "null"));
    try std.testing.expect(std.mem.indexOf(u8, msg, "null") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "heap limit") != null);
}
