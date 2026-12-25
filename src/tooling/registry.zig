//! registry.zig — Registry and dispatcher for the tool system.
//!
//! Central module routing tool calls from AI to corresponding handlers.
//!
//! ## Execution Flow
//! 1. Agent receives `tool_use` from AI (name + input_json)
//! 2. Agent calls `executeTool(alloc, name, input_json)`
//! 3. Registry validates policy (allowlist/blocklist)
//! 4. Dispatch to corresponding handler
//! 5. If not found → attempt MCP manager
//!
//! ## Policy
//!   - Allowlist: if set, ONLY tools in the list are allowed to execute
//!   - Blocklist: tools in the list are denied
//!   - Allowlist takes precedence over blocklist
//!
//! ## Core tools (always sent to API)
//! bash, file_read, file_write, file_edit, http_request, skills, tool_search,
//! compress_done, invoke_subagent, memory_write, memory_recall, memory_read, memory_delete
//! (glob, grep: internal dispatch only, not exposed to the model)
//!
//! ## Extended tools (sent conditionally on keyword matches)
//! See `extended_triggers` below.

const std = @import("std");
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const proto = @import("../core/protocol.zig");
const json = @import("../core/json.zig");
const utils = @import("../core/utils.zig");
const main = @import("../main.zig");
const bash_tool = @import("../tools/bash.zig");
/// Re-exported so tests can assert on the safety rules directly instead of
/// having to run a destructive command to observe them.
pub const bash_rules = bash_tool.rules;
const file_tool = @import("../tools/file.zig");
const glob_tool = @import("../tools/glob.zig");
const grep_tool = @import("../tools/grep.zig");
const http_tool = @import("../tools/http.zig");
const subagent = @import("../tools/subagent.zig");
const batch_subagent = @import("../tools/batch_subagent.zig");
const compress = @import("../tools/compress.zig");
const memory_tool = @import("../tools/memory.zig");
const artifact_tool = @import("../tools/artifact.zig");
const session_diag = @import("../tools/session_diagnostics.zig");
const mcp_mod = @import("mcp.zig");
const hooks = @import("../core/hooks.zig");
const process_manager = @import("../runtime/process_manager.zig");
const skills_mod = @import("../core/skills.zig");
const quickjs = @import("../runtime/quickjs_engine.zig");
const signals = @import("../core/signals.zig");
const tool_timeout = @import("../core/tool_timeout.zig");
const prompts_mod = @import("../core/prompts.zig");

// ---------------------------------------------------------------------------
// Global state (single-threaded)
// ---------------------------------------------------------------------------

/// Mutex protecting registry globals.
pub var g_registry_mutex = std.atomic.Mutex.unlocked;

/// MCP manager — set by main.zig after MCP initialization.
var g_mcp: ?*mcp_mod.McpClientManager = null;

/// Allowlist comma-separated. Null = unlimited.
var g_allowlist: ?[]const u8 = null;

/// Blocklist comma-separated. Null = nothing blocked.
var g_blocklist: ?[]const u8 = null;

/// Multimodal image input capability gates (shared by `file_read`, `mini.read`, and MCP).
var g_image_input_enabled: bool = true;
var g_image_max_bytes: usize = 10 * 1024 * 1024;
var g_image_max_per_turn: u8 = 5;

pub fn setImageInputEnabled(enabled: bool) void {
    while (!g_registry_mutex.tryLock()) {}
    g_image_input_enabled = enabled;
    const max_bytes = g_image_max_bytes;
    const max_per_turn = g_image_max_per_turn;
    g_registry_mutex.unlock();
    file_tool.setImageConfig(.{
        .enabled = enabled,
        .max_bytes = max_bytes,
        .max_per_turn = max_per_turn,
    });
}

pub fn setImageInputConfig(enabled: bool, max_bytes: usize, max_per_turn: u8) void {
    while (!g_registry_mutex.tryLock()) {}
    g_image_input_enabled = enabled;
    g_image_max_bytes = max_bytes;
    g_image_max_per_turn = max_per_turn;
    g_registry_mutex.unlock();
    file_tool.setImageConfig(.{
        .enabled = enabled,
        .max_bytes = max_bytes,
        .max_per_turn = max_per_turn,
    });
}

/// Configure MCP manager fallback when no built-in tool matches.
pub fn setMcpManager(m: ?*mcp_mod.McpClientManager) void {
    while (!g_registry_mutex.tryLock()) {}
    g_mcp = m;
    g_registry_mutex.unlock();
}

/// Set policy for tool execution.
/// allowlist and blocklist are pointers to config strings (not copied).
pub fn setPolicy(allowlist: ?[]const u8, blocklist: ?[]const u8) void {
    while (!g_registry_mutex.tryLock()) {}
    g_allowlist = allowlist;
    g_blocklist = blocklist;
    g_registry_mutex.unlock();
}

// ---------------------------------------------------------------------------
// Dispatch
// ---------------------------------------------------------------------------

/// Structured outcome returned by tool dispatch so callers can observe real failures.
pub const ToolExecOutcome = struct {
    output: []u8,
    is_error: bool,
    /// True when this call was cut short by its per-tool deadline (RFC tool timeout).
    timed_out: bool = false,
    /// Resolved per-tool budget in ms (0 = unknown / not resolved on this path).
    /// Threaded into journal telemetry so live bench can prove the model-set
    /// estimate (or the env/kind fallback) that actually governed the call.
    budget_ms: u64 = 0,
    /// How the call ended (A3). A deadline kill is not a failure of the work:
    /// the model must be able to tell them apart to avoid blind retries.
    termination: tool_timeout.Termination = .completed,
    /// Optional multimodal image blocks returned natively by the tool.
    images: []proto.ImageBlock = &.{},

    pub fn deinitImages(self: ToolExecOutcome, alloc: Allocator) void {
        if (self.images.len == 0) return;
        for (self.images) |img| {
            alloc.free(img.data);
            alloc.free(img.media_type);
        }
        alloc.free(self.images);
    }
};

fn okOutcome(output: []u8) ToolExecOutcome {
    return .{ .output = output, .is_error = false };
}

fn fromBashOutcome(res: bash_tool.ToolOutcome) ToolExecOutcome {
    return .{ .output = res.output, .is_error = res.is_error, .termination = res.termination };
}

fn fromFileOutcome(res: file_tool.ToolOutcome) ToolExecOutcome {
    return .{ .output = res.output, .is_error = res.is_error, .images = res.images };
}

fn fromMemoryOutcome(res: memory_tool.ToolOutcome) ToolExecOutcome {
    return .{ .output = res.output, .is_error = res.is_error };
}

fn executeToolInternalDetailed(alloc: Allocator, io: std.Io, name: []const u8, input_json: []const u8) !ToolExecOutcome {
    // Built-in tool dispatch
    if (std.mem.eql(u8, name, "bash")) return fromBashOutcome(try bash_tool.executeToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "file_read")) return fromFileOutcome(try file_tool.readToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "file_write")) return fromFileOutcome(try file_tool.writeToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "file_edit")) return fromFileOutcome(try file_tool.editToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "glob")) return okOutcome(try glob_tool.executeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "grep")) return okOutcome(try grep_tool.executeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "http_request")) return okOutcome(try http_tool.executeTool(alloc, input_json));
    if (std.mem.eql(u8, name, "invoke_subagent")) return okOutcome(try subagent.executeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "batch_invoke_subagents")) return okOutcome(try batch_subagent.executeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "artifact_write")) return okOutcome(try artifact_tool.writeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "artifact_read")) return okOutcome(try artifact_tool.readTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "artifact_list")) return okOutcome(try artifact_tool.listTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "compress_done")) return okOutcome(try compress.compressDoneTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_write")) return fromMemoryOutcome(try memory_tool.memoryWriteWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_recall")) return fromMemoryOutcome(try memory_tool.memoryRecallWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_read")) return fromMemoryOutcome(try memory_tool.memoryReadWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_delete")) return fromMemoryOutcome(try memory_tool.memoryDeleteWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "session_diagnostics")) return okOutcome(try session_diag.executeTool(alloc, io, input_json));
    if (std.mem.eql(u8, name, "skills")) return okOutcome(try executeSkills(alloc, io, input_json));
    if (std.mem.eql(u8, name, "tool_search")) return okOutcome(try executeToolSearch(alloc, input_json));
    if (std.mem.eql(u8, name, "codeact")) return executeCodeActToolDetailed(alloc, io, input_json);

    // Common LLM alias fallback normalization
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "read_file")) return fromFileOutcome(try file_tool.readToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "write_file")) return fromFileOutcome(try file_tool.writeToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "edit_file")) return fromFileOutcome(try file_tool.editToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "sh") or std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "terminal")) return fromBashOutcome(try bash_tool.executeToolWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_forget")) return fromMemoryOutcome(try memory_tool.memoryDeleteWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_search")) return fromMemoryOutcome(try memory_tool.memoryRecallWithStatus(alloc, io, input_json));
    if (std.mem.eql(u8, name, "memory_list")) return fromMemoryOutcome(try memory_tool.memoryReadWithStatus(alloc, io, input_json));

    // MCP fallback: names follow "server__toolname" format
    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    const img_enabled = g_image_input_enabled;
    const img_max_bytes = g_image_max_bytes;
    const img_max_per_turn = g_image_max_per_turn;
    g_registry_mutex.unlock();
    if (mgr) |m| {
        if (m.callToolDetailed(name, input_json, img_enabled, img_max_bytes, img_max_per_turn)) |res| {
            return .{ .output = res.output, .is_error = res.is_error, .images = res.images };
        }
    }

    return .{
        .output = try std.fmt.allocPrint(
            alloc,
            prompts_mod.tool_not_found_fmt,
            .{name},
        ),
        .is_error = true,
    };
}

fn executeCodeActToolDetailed(alloc: Allocator, io: std.Io, input_json: []const u8) !ToolExecOutcome {
    const code = (try json.findStringOwned(alloc, input_json, "code")) orelse return error.MissingCodeArgument;
    defer alloc.free(code);
    const engine = try quickjs.Engine.init(alloc, io);
    defer engine.deinit();

    var res = try engine.eval(code, "agent_codeact.js");
    defer res.deinit();

    var out_buf = utils.BufWriter.init(alloc);
    defer out_buf.deinit();

    if (!res.is_error) {
        try out_buf.writeAll(prompts_mod.codeact_output_header);
        if (res.stdout.len > 0) {
            try out_buf.print("stdout:\n{s}\n", .{res.stdout});
        }
        if (res.return_value_json) |ret| {
            try out_buf.print("return value:\n{s}\n", .{ret});
        }
        if (res.stdout.len == 0 and res.return_value_json == null) {
            try out_buf.writeAll(prompts_mod.codeact_output_empty_notice);
        }
        const out_text = try alloc.dupe(u8, out_buf.list.items);
        const codeact_images = res.images;
        res.images = &.{};
        return .{ .output = out_text, .is_error = false, .images = codeact_images };
    } else {
        return .{
            .output = try std.fmt.allocPrint(
                alloc,
                prompts_mod.codeact_tool_error_fmt,
                .{ res.error_message orelse "JS execution error", res.stdout },
            ),
            .is_error = true,
        };
    }
}

/// Best-effort cancellation for a tool whose deadline expired. Only affects
/// processes the tool itself spawned (bash children, MCP stdio server);
/// cooperative handlers also observe the CancelToken/deadline directly.
fn cancelForTool(name: []const u8) void {
    switch (tool_timeout.classifyTool(name)) {
        .bash => interruptActiveBash(),
        .mcp => interruptActiveMcp(),
        else => {},
    }
}

/// Execute tool by name, returning both output string and business/execution error status.
/// Caller owns `outcome.output` and must free it.
// PSEUDOCODE:
// 1. Check policy permission; return is_error=true and post-tool-use hook if denied.
// 2. Dispatch pre-tool-use hook and run executeToolInternalDetailed.
// 3. Propagate error.Interrupted immediately; otherwise capture is_error and dispatch post-tool-use hook.
pub fn executeToolDetailed(alloc: Allocator, io: std.Io, name: []const u8, input_json: []const u8) !ToolExecOutcome {
    // Policy check
    if (!isPermitted(name)) {
        const err_msg = try std.fmt.allocPrint(alloc, prompts_mod.tool_denied_by_policy_fmt, .{name});
        hooks.dispatch(alloc, io, .{
            .event = "post-tool-use",
            .tool_name = name,
            .input_json = input_json,
            .tool_result = err_msg,
            .is_error = true,
        });
        return .{ .output = err_msg, .is_error = true };
    }

    hooks.dispatch(alloc, io, .{
        .event = "pre-tool-use",
        .tool_name = name,
        .input_json = input_json,
    });

    // Per-tool-call deadline (replaces the old Thread-2 watchdog): every
    // dispatch runs with an explicit budget. Kind-aware handlers (bash, MCP,
    // QuickJS, http) read `tool_timeout.currentDeadline()` and unwind on
    // expiry; after return we also convert a late finish into a timed_out
    // error instead of silently accepting over-budget output.
    const budget_ms = tool_timeout.resolveTimeoutMs(name, input_json);
    var cancel_token = tool_timeout.CancelToken{};
    _ = tool_timeout.enterCall(name, budget_ms, &cancel_token);
    defer tool_timeout.exitCall();

    var outcome = executeToolInternalDetailed(alloc, io, name, input_json) catch |e| blk: {
        if (e == error.Interrupted or signals.isInterrupted()) {
            return error.Interrupted;
        }
        if (tool_timeout.isCancelled()) {
            break :blk ToolExecOutcome{
                .output = try tool_timeout.formatTimeoutError(alloc, name, budget_ms),
                .is_error = true,
                .timed_out = true,
                .budget_ms = budget_ms,
                .termination = .killed_by_budget,
            };
        }
        break :blk ToolExecOutcome{
            .output = try std.fmt.allocPrint(alloc, "Tool error: {s}", .{@errorName(e)}),
            .is_error = true,
            .budget_ms = budget_ms,
            .termination = .failed,
        };
    };
    if (tool_timeout.isCancelled()) {
        // A1: the handler may have captured partial output before unwinding
        // (bash does). Keep it and only append the status; discarding it made
        // the model re-run the identical command with no new information.
        if (outcome.termination == .killed_by_budget) {
            outcome.is_error = true;
            outcome.timed_out = true;
            outcome.budget_ms = budget_ms;
            return outcome;
        }
        alloc.free(outcome.output);
        outcome.deinitImages(alloc);
        cancelForTool(name);
        return .{
            .output = try tool_timeout.formatTimeoutError(alloc, name, budget_ms),
            .is_error = true,
            .timed_out = true,
            .budget_ms = budget_ms,
            .termination = .killed_by_budget,
        };
    }
    if (signals.isInterrupted()) {
        alloc.free(outcome.output);
        outcome.deinitImages(alloc);
        return error.Interrupted;
    }

    // Tools that ran to completion without classifying their own outcome: an
    // error result is a plain failure, not a deadline kill.
    if (outcome.termination == .completed and outcome.is_error) outcome.termination = .failed;
    outcome.budget_ms = budget_ms;
    hooks.dispatch(alloc, io, .{
        .event = "post-tool-use",
        .tool_name = name,
        .input_json = input_json,
        .tool_result = outcome.output,
        .is_error = outcome.is_error,
    });

    return outcome;
}


/// Inject the model-estimated `timeout_ms` property into a tool input schema
/// so the model supplies its own budget on every call. Returns an owned
/// schema; if the schema already declares `timeout_ms` (bash/codeact do),
/// it is returned unchanged (duped). Object schemas only — anything else is
/// returned duped as-is.
pub fn withModelTimeoutSchema(alloc: Allocator, schema_json: []const u8) ![]u8 {
    if (std.mem.indexOf(u8, schema_json, "\"timeout_ms\"") != null) {
        return alloc.dupe(u8, schema_json);
    }
    const close = std.mem.lastIndexOfScalar(u8, schema_json, '}') orelse return alloc.dupe(u8, schema_json);
    const tail = std.mem.trim(u8, schema_json[close + 1 ..], " \t\n\r");
    if (tail.len != 0) return alloc.dupe(u8, schema_json);
    const empty = std.mem.trim(u8, schema_json[1..close], " \t\n\r").len == 0;
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(alloc, schema_json[0..close]);
    if (!empty) try out.append(alloc, ',');
    try out.appendSlice(alloc, "\"timeout_ms\":\"integer milliseconds the MODEL estimates this call needs (always set it; clamped 1000..3600000)\"");
    try out.append(alloc, '}');
    defer out.deinit(alloc);
    return alloc.dupe(u8, out.items);
}


/// Compile-time counterpart of `withModelTimeoutSchema`.
///
/// PSEUDOCODE:
/// 1. Already declares `timeout_ms` → return the literal unchanged.
/// 2. Not a plain JSON object (trailing bytes after the last `}`) → unchanged.
/// 3. Otherwise splice the model-budget property before the closing brace.
///
/// Everything happens at comptime, so the advertised schemas own no heap
/// memory at all. That is the point: the previous runtime injection duplicated
/// 16 schemas into the process GPA and required a `defer` in `main.zig` to free
/// them, so ANY exit path that skipped that defer (or any future entry point
/// that forgot it) made DebugAllocator report 16 leaked blocks on exit.
fn injectTimeoutSchemaAtComptime(comptime schema_json: []const u8) []const u8 {
    return comptime blk: {
        if (std.mem.indexOf(u8, schema_json, "\"timeout_ms\"") != null) break :blk schema_json;
        const close = std.mem.lastIndexOfScalar(u8, schema_json, '}') orelse break :blk schema_json;
        const tail = std.mem.trim(u8, schema_json[close + 1 ..], " \t\n\r");
        if (tail.len != 0) break :blk schema_json;
        const empty = std.mem.trim(u8, schema_json[1..close], " \t\n\r").len == 0;
        break :blk schema_json[0..close] ++
            (if (empty) "" else ",") ++
            "\"timeout_ms\":\"integer milliseconds the MODEL estimates this call needs (always set it; clamped 1000..3600000)\"" ++
            "}";
    };
}

/// Retained for callers/tests that still take the lifecycle pair, but the work
/// now happens at comptime inside `definitions`, so this is a pure no-op: no
/// allocation means no possible leak, regardless of exit path.
pub fn initSchemaInjection(alloc: Allocator) void {
    _ = alloc;
}

/// Counterpart of `initSchemaInjection`; nothing is owned, so nothing to free.
pub fn deinitSchemaInjection(alloc: Allocator) void {
    _ = alloc;
}

/// Execute tool by name.
/// Returns string result. Caller must free.
pub fn executeTool(alloc: Allocator, io: std.Io, name: []const u8, input_json: []const u8) ![]u8 {
    const out = try executeToolDetailed(alloc, io, name, input_json);
    out.deinitImages(alloc);
    return out.output;
}

// ---------------------------------------------------------------------------
// Tool metadata
// ---------------------------------------------------------------------------

/// Static tool table. `timeout_ms` is injected at comptime (see
/// `injectTimeoutSchemaAtComptime`), so the advertised schemas never own heap
/// memory and there is nothing to free at exit.
pub var definitions = blk: {
    @setEvalBranchQuota(4_000_000);
    var defs = [_]proto.ToolDefinition{
    .{
        .name = "codeact",
        .description = "Execute JavaScript in an embedded CodeAct QuickJS VM with direct access to the global `mini` object.\n" ++
            "Execution is synchronous (no top-level await, no Promises). Use console.log(...) to output findings into the observation (REQUIRED to receive data).\n" ++
            "Batch multiple operations into a single script whenever possible.\n\n" ++
            "Available global `mini` APIs:\n" ++
            "- File Operations: mini.read(path, offset?, limit?), mini.write(path, content), mini.patch(path, oldStr, newStr, opts?), mini.exists(path), mini.stat(path)\n" ++
            "- Search: mini.glob(pattern, basePath?), mini.grep(pattern, path?, opts?)\n" ++
            "- Shell & Jobs: mini.sh(command), mini.shBackground(command), mini.jobStatus(jobId), mini.jobLogs(jobId, lines?), mini.jobKill(jobId, signal?)\n" ++
            "- Network: mini.http(method, url, opts?) -> { status, body, headers }\n" ++
            "- Reasoning: mini.setThinking(\"low\"|\"medium\"|\"high\"|\"none\"|tokens)\n" ++
            "- Artifacts & Skills: mini.artifact(name, content), mini.skill(name, file_path?), mini.env(name)\n" ++
            "- Memory (MemAct): mini.memoryWrite(content, opts?), mini.memoryRecall(query, opts?), mini.memoryRead(opts?), mini.memoryDelete(id)\n" ++
            "- Metadata & Reflection: mini.workspaceRoot, mini.sessionId, mini.home, mini.sessions(), mini.sessionDetail(pid)",
        .input_schema_json =
        \\{"type":"object","properties":{"code":{"type":"string","description":"JavaScript code to execute synchronously in the CodeAct VM. Must use console.log(...) to return outputs in the observation. Accesses the global mini.* API."},"timeout_ms":{"type":"integer","description":"Optional per-call timeout in milliseconds for the whole script."}},"required":["code"]}
        ,
    },
    .{
        .name = "bash",
        .description = "Execute shell commands via bash (falls back to /bin/sh). Returns stdout and stderr. CWD is the project root. Dangerous commands (rm -rf /, dd, shutdown...) are blocked.",
        .input_schema_json =
        \\{"type":"object","properties":{"command":{"type":"string","description":"The exact shell command to execute. Must be a non-empty string.","minLength":1},"timeout_ms":{"type":"integer","description":"Optional per-call timeout in milliseconds (default 600000, clamped 1000..3600000)."}},"required":["command"]}
        ,
    },
    // NOTE: file_read removed from exposed tool list — force the model to use
    // bash (cat/sed/awk) or CodeAct (mini.read) instead. Internal dispatch is kept.
    .{
        .name = "file_write",
        .description = "Write or overwrite entire file content. Automatically creates parent directories if needed. Do NOT use for small partial edits (use file_edit).",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"File path to write"},"content":{"type":"string","description":"Full file content"}},"required":["path","content"]}
        ,
    },
    .{
        .name = "file_edit",
        .description = "Edit part of a file by replacing old_string with new_string. old_string must be unique in the file. Prefer file_edit/file_write over bash scripts when modifying files so edits are tracked in CAS snapshots.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"File path to edit"},"old_string":{"type":"string","description":"Exact substring to replace"},"new_string":{"type":"string","description":"Replacement text"}},"required":["path","old_string","new_string"]}
        ,
    },
    // NOTE: glob and grep removed from exposed tool list — force the model to
    // use bash (find/rg) or CodeAct (mini.glob/mini.grep) instead. Internal
    // dispatch is kept.
    .{
        .name = "http_request",
        .description = "Send HTTP/HTTPS requests. Supports GET, POST, PUT, DELETE, PATCH. Returns status code, headers, and response body.",
        .input_schema_json =
        \\{"type":"object","properties":{"url":{"type":"string","description":"Full URL (e.g. https://api.example.com/data)"},"method":{"type":"string","enum":["GET","POST","PUT","DELETE","PATCH"],"description":"HTTP method (default: GET)"},"headers":{"type":"object","description":"JSON object with headers (e.g. {\"Content-Type\": \"application/json\"})"},"body":{"type":"string","description":"Request body (for POST, PUT, PATCH)"}},"required":["url"]}
        ,
    },
    .{
        .name = "invoke_subagent",
        .description = "Spawn a subagent to perform a complex task (divide-and-conquer). Best for directory exploration, multifile refactorings, or long action sequences.",
        .input_schema_json =
        \\{"type":"object","properties":{"task":{"type":"string","description":"Detailed task for subagent"}},"required":["task"]}
        ,
    },
    .{
        .name = "batch_invoke_subagents",
        .description = "Spawn multiple subagents in parallel to process independent tasks. Ideal for batch processing workflows.",
        .input_schema_json =
        \\{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"string"},"description":"List of tasks for parallel subagents"}},"required":["tasks"]}
        ,
    },
    .{
        .name = "compress_done",
        .description = "Run Layer 3 context compaction after completing a self-contained phase: offloads older messages to disk and replaces them with a structured summary incorporating your phase note.",
        .input_schema_json =
        \\{"type":"object","properties":{"summary":{"type":"string","description":"Concise summary of what the finished phase accomplished and key outputs/paths."}},"required":["summary"]}
        ,
    },
    .{
        .name = "memory_write",
        .description = "Persist ONE durable fact worth surviving this session: an architecture decision and why, a binding user constraint, a failing-test pattern, or an important file path. The harness applies dedup, a per-entry token cap, and a per-session write cap. Do NOT write verbatim tool output, temporary reasoning, or anything containing credentials/keys.",
        .input_schema_json =
        \\{"type":"object","properties":{"content":{"type":"string","description":"The fact to remember, self-contained (a future reader has no access to this conversation)."},"kind":{"type":"string","description":"Optional label: decision|constraint|failing_test|file_state|semantic|episodic|project_state."},"keywords":{"type":"array","items":{"type":"string"},"description":"Optional retrieval keywords (up to 8)."},"supersedes":{"type":"string","description":"Optional active memory ID to supersede with this updated fact."}},"required":["content"]}
        ,
    },
    .{
        .name = "memory_recall",
        .description = "Search active project memories stored in MemAct using BM25 ranking (with ASCII case-insensitive substring fallback) and recency decay.",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Search query or keywords to match against stored memories."},"limit":{"type":"integer","description":"Maximum number of entries to return (default: memact_top_k, clamped 1..50)."},"type":{"type":"string","enum":["semantic","episodic","project_state"],"description":"Optional memory type filter."}},"required":["query"]}
        ,
    },
    .{
        .name = "memory_read",
        .description = "Read a specific active MemAct memory entry by ID, or list active project memories newest-first with optional type filtering and pagination.",
        .input_schema_json =
        \\{"type":"object","properties":{"id":{"type":"string","description":"Optional memory ID (e.g. mem_...) to read full details."},"type":{"type":"string","enum":["semantic","episodic","project_state"],"description":"Optional memory type filter when listing."},"limit":{"type":"integer","description":"Maximum entries to list (default: 20, clamped 1..100)."},"offset":{"type":"integer","description":"Zero-based offset when listing newest-first (default: 0)."}},"required":[]}
        ,
    },
    .{
        .name = "memory_delete",
        .description = "Delete an active MemAct memory entry by ID using an event-sourced tombstone record (preserves JSONL audit trail).",
        .input_schema_json =
        \\{"type":"object","properties":{"id":{"type":"string","description":"Active memory ID to delete."}},"required":["id"]}
        ,
    },
    .{
        .name = "skills",
        .description = "Inspect available skills (global and project) and tools. operation=\"list\" lists all, operation=\"search\" matches skills by keyword (query, limit), operation=\"detail\" with name=<skill|tool> shows details (optional file_path loads sub-resources under references/, templates/, scripts/).",
        .input_schema_json =
        \\{"type":"object","properties":{"operation":{"type":"string","enum":["list","search","detail"],"description":"list, search, or detail"},"name":{"type":"string","description":"Skill or tool name (for detail)"},"query":{"type":"string","description":"Keyword to match skill names and descriptions (for search)"},"limit":{"type":"integer","description":"Max matches to return (for search, default 10)"},"file_path":{"type":"string","description":"Optional sub-path relative to skill folder (e.g. 'references/api.md', 'templates/spec.md')"}},"required":[]}
        ,
    },
    .{
        .name = "session_diagnostics",
        .description = "Diagnose previous run issues, inspect session logs (~/.mini/sessions/journal_<pid>.jsonl), query process status, and read aggregate telemetry. Use operation=\"list\" to list past and active sessions with error counts, operation=\"detail\" with pid=<pid> to get root cause, HTTP errors, and journal events, or operation=\"stats\" for fleet-wide totals, latency percentiles, slowest tools and provider errors from the metrics store.",
        .input_schema_json =
        \\{"type":"object","properties":{"operation":{"type":"string","enum":["list","detail","kill","stats"],"description":"list (session list), detail (session detail by PID), kill (stop process), stats (aggregate telemetry from the metrics store)"},"pid":{"type":"integer","description":"PID of mini-agent or subagent process (detail, kill)"},"signal":{"type":"string","description":"Signal for kill (default: SIGTERM or SIGKILL)"},"since":{"type":"string","description":"stats only: time window such as 7d, 24h, 90m (default: all retained history)"},"model":{"type":"string","description":"stats only: filter by model name"},"tool":{"type":"string","description":"stats only: filter by tool name"},"project_hash":{"type":"integer","description":"stats only: filter by project (fnv1a_64 of the workspace root)"}},"required":["operation"]}
        ,
    },
    .{
        .name = "artifact_write",
        .description = "Create or update an independent artifact (plan, walkthrough, markdown, html, svg, code diff, mockup). Automatically saves to session artifacts and triggers live preview hooks.",
        .input_schema_json =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Artifact filename (e.g., plan.md, walkthrough.md, preview.html, diagram.svg)"},"content":{"type":"string","description":"Artifact content"},"title":{"type":"string","description":"Short title for artifact"},"type":{"type":"string","enum":["markdown","html","svg","code","diff","text"],"description":"Artifact type (default: markdown)"},"summary":{"type":"string","description":"Brief summary of artifact content"},"user_facing":{"type":"string","enum":["true","false"],"description":"true if intended for user presentation"}},"required":["name","content"]}
        ,
    },
    .{
        .name = "artifact_read",
        .description = "Read content of a saved artifact in the current session by name.",
        .input_schema_json =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Name of artifact to read (e.g., plan.md)"}},"required":["name"]}
        ,
    },
    .{
        .name = "artifact_list",
        .description = "List all artifacts along with metadata and paths in the current session.",
        .input_schema_json =
        \\{"type":"object","properties":{},"required":[]}
        ,
    },
    .{
        .name = "file_read",
        .description = "Read a local file. For text files, returns line-numbered content (optional offset/limit). For local image files (PNG, JPEG, GIF, and other supported raster formats), returns the image natively as multimodal content.",
        .input_schema_json =
        \\{"type":"object","properties":{"path":{"type":"string","description":"Path to local text or image file"},"offset":{"type":"integer","description":"1-based starting line offset for text files (default: 0)"},"limit":{"type":"integer","description":"Maximum lines to read for text files (default: 2000)"}},"required":["path"]}
        ,
    },
    // Meta-tool that materializes deferred tool schemas on demand.
    .{
        .name = "tool_search",
        .description = "Search currently hidden tool schemas by name or keyword. Returns full definitions (name, description, input_schema) of matching deferred tools, which stay visible for the rest of the session. Use this to discover MCP tools, file_read (for local files/images), subagent/artifact tools before calling them.",
        .input_schema_json =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Tool name or keyword to match against hidden tool names and descriptions"},"limit":{"type":"integer","description":"Max matches to return (default 10)"}},"required":["query"]}
        ,
    },
    };
    for (&defs) |*td| td.input_schema_json = injectTimeoutSchemaAtComptime(td.input_schema_json);
    break :blk defs;
};

/// Core tool names (always sent to API in eager mode).
/// glob / grep intentionally excluded: the model must use bash (find/rg) or
/// CodeAct (mini.glob/mini.grep) instead. Internal dispatch is still supported.
const core_tools = [_][]const u8{
    "codeact",        "bash",                "file_write",
    "file_edit",      "http_request",        "invoke_subagent",
    "batch_invoke_subagents", "skills",      "session_diagnostics",
    "artifact_write", "artifact_read",       "artifact_list",
    "compress_done",  "memory_write",        "memory_recall",
    "memory_read",    "memory_delete",       "file_read",
};

/// Tools always sent in deferred mode (never hidden behind tool_search).
/// Includes context-management primitives (`invoke_subagent`, `compress_done`,
/// `memory_write`, `memory_recall`, `memory_read`, `memory_delete`)
/// and `file_read` so reading files/images never mutates the tool prefix mid-session.
const essential_tools = [_][]const u8{
    "bash",          "file_read",     "file_write",    "file_edit",
    "http_request",  "skills",        "tool_search",
    "compress_done", "invoke_subagent", "memory_write",
    "memory_recall", "memory_read",   "memory_delete",
};

/// Built-in tools that are hidden until promoted.
/// MUST stay disjoint from `essential_tools`: a tool in both tiers is sent
/// unconditionally AND reported as "hidden" by tool_search, and
/// promoteTool() silently no-ops for it (essential tools are never promoted),
/// so `isToolPromoted` can never become true for its name.
const deferred_tools = [_][]const u8{
    "codeact",         "batch_invoke_subagents",
    "session_diagnostics", "artifact_write",  "artifact_read",
    "artifact_list",
};

/// Grow-only session promotion set, stored in a static buffer.
/// Names are copied inline so the set has no allocator ownership and never
/// outlives the process (callers pass per-turn arenas, which are freed).
const MAX_PROMOTED_TOOLS = 64;
const MAX_PROMOTED_NAME_LEN = 96;
var promoted_tools: [MAX_PROMOTED_TOOLS][MAX_PROMOTED_NAME_LEN]u8 = undefined;
var promoted_tools_len: [MAX_PROMOTED_TOOLS]usize = undefined;
var promoted_count: usize = 0;

/// Deferred tool loading enabled by default (MINI_DEFERRED_TOOLS=0 opts out).
var g_deferred_enabled: bool = true;

/// Enable/disable deferred tool loading for this process.
pub fn setDeferredToolsEnabled(enabled: bool) void {
    while (!g_registry_mutex.tryLock()) {}
    g_deferred_enabled = enabled;
    g_registry_mutex.unlock();
}

/// Current deferred tool loading state.
pub fn isDeferredToolsEnabled() bool {
    while (!g_registry_mutex.tryLock()) {}
    const v = g_deferred_enabled;
    g_registry_mutex.unlock();
    return v;
}

/// Reset the promotion set (tests / fresh session).
pub fn resetPromotedTools() void {
    while (!g_registry_mutex.tryLock()) {}
    promoted_count = 0;
    g_registry_mutex.unlock();
}

/// Number of promoted tools (diagnostics/tests).
pub fn promotedCount() usize {
    while (!g_registry_mutex.tryLock()) {}
    const n = promoted_count;
    g_registry_mutex.unlock();
    return n;
}

/// Promote a tool so its schema stays visible for later acts.
/// Grow-only: repeated or out-of-order calls never reorder or remove entries.
pub fn promoteTool(name: []const u8) void {
    if (name.len == 0 or name.len >= MAX_PROMOTED_NAME_LEN) return;
    const norm = normalizeToolName(name);
    if (norm.len == 0 or norm.len >= MAX_PROMOTED_NAME_LEN) return;
    // Already-visible tools need no promotion entry (keeps the sent list compact).
    if (isEssentialTool(norm)) return;

    while (!g_registry_mutex.tryLock()) {}
    defer g_registry_mutex.unlock();
    for (promoted_tools[0..promoted_count], promoted_tools_len[0..promoted_count]) |buf, len| {
        if (std.mem.eql(u8, buf[0..len], norm)) return;
    }
    if (promoted_count >= MAX_PROMOTED_TOOLS) return;
    @memcpy(promoted_tools[promoted_count][0..norm.len], norm);
    promoted_tools_len[promoted_count] = norm.len;
    promoted_count += 1;
}

/// Pre-promote all tools already invoked in a restored history before Act 1
/// so resumed sessions send a stable `tools[]` prefix across subsequent acts.
// PSEUDOCODE:
// 1. Walk messages and their content blocks.
// 2. For every `.tool_use` block, call `promoteTool(tu.name)` (deduped & skips essential tools).
pub fn promoteFromHistory(msgs: []const proto.Message) void {
    for (msgs) |msg| {
        for (msg.content) |block| {
            if (block == .tool_use) {
                promoteTool(block.tool_use.name);
            }
        }
    }
}

/// True when the tool was already promoted this session.
pub fn isToolPromoted(name: []const u8) bool {
    const norm = normalizeToolName(name);
    while (!g_registry_mutex.tryLock()) {}
    defer g_registry_mutex.unlock();
    for (promoted_tools[0..promoted_count], promoted_tools_len[0..promoted_count]) |buf, len| {
        if (std.mem.eql(u8, buf[0..len], norm)) return true;
    }
    return false;
}

/// Tool definitions sent to the model in deferred mode.
/// Essential core first, then promoted tools in first-promotion order (stable prefix).
/// Caller owns the returned slice.
pub fn resolveDeferredTools(alloc: Allocator) []proto.ToolDefinition {
    // PSEUDOCODE:
    // 1. Append permitted essential tools in definition order (stable prefix).
    // 2. Snapshot the promotion set under the registry lock, then release it.
    // 3. Append promoted built-in tools, then promoted MCP tools, both in
    //    first-promotion order so earlier entries are never rewritten.
    var list = std.ArrayListUnmanaged(proto.ToolDefinition).empty;
    errdefer list.deinit(alloc);

    for (definitions) |td| {
        if (!isEssentialTool(td.name)) continue;
        if (!isPermitted(td.name)) continue;
        list.append(alloc, td) catch return &.{};
    }

    var promoted = std.ArrayListUnmanaged([]const u8).empty;
    defer promoted.deinit(alloc);
    while (!g_registry_mutex.tryLock()) {}
    var i: usize = 0;
    while (i < promoted_count) : (i += 1) {
        promoted.append(alloc, promoted_tools[i][0..promoted_tools_len[i]]) catch {};
    }
    const mgr = g_mcp;
    g_registry_mutex.unlock();

    for (promoted.items) |name| {
        var found = false;
        for (definitions) |td| {
            if (std.mem.eql(u8, td.name, name) and isPermitted(td.name)) {
                list.append(alloc, td) catch return &.{};
                found = true;
                break;
            }
        }
        if (found) continue;
        if (mgr) |m| {
            const mcp_tools = m.getToolDefinitions(alloc);
            defer if (mcp_tools.len > 0) alloc.free(mcp_tools);
            for (mcp_tools) |mt| {
                if (std.mem.eql(u8, mt.name, name)) {
                    list.append(alloc, mt) catch return &.{};
                    break;
                }
            }
        }
    }
    return list.toOwnedSlice(alloc) catch &.{};
}

/// True when a tool belongs to the always-sent tier.
pub fn isEssentialTool(name: []const u8) bool {
    for (essential_tools) |et| {
        if (std.mem.eql(u8, name, et)) return true;
    }
    return false;
}

/// True when a built-in tool is hidden behind tool_search.
pub fn isDeferredTool(name: []const u8) bool {
    for (deferred_tools) |dt| {
        if (std.mem.eql(u8, name, dt)) return true;
    }
    return false;
}

/// A scored `tool_search` candidate. `visible` records whether the tool is
/// already in the caller's tool list (promoted earlier in the session): such a
/// tool still matches the query but has nothing left to materialize.
const ToolSearchHit = struct { def: proto.ToolDefinition, score: ToolScore, visible: bool };

/// Search hidden tool schemas (built-in deferred + MCP tools).
/// Returns a JSON array of full definitions ranked by relevance; matched tools are
/// promoted. When nothing matches, returns a JSON object with a hint and a short
/// list of closest tool names. When everything that matches is already promoted,
/// returns a names-only object: repeating a schema the caller already holds is
/// pointless, but claiming "no match" for it is wrong.
fn executeToolSearch(alloc: Allocator, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Read query / limit from input JSON.
    // 2. Collect candidate definitions: built-in deferred tools not sent yet, then MCP tools.
    // 3. Score every candidate (name hit > description hit; word-boundary beats substring;
    //    more matched tokens and an earlier hit rank higher); drop zero scores.
    // 4. Rank hidden matches first, cap by limit, and promote what is emitted.
    // 5. Zero matches -> hint + closest-candidate tool names (CI Levenshtein <= 3 on names).
    // 6. Matches that are all already promoted -> names only, never a bogus no_match.
    const query = json.findString(input_json, "query") orelse "";
    const limit = parseSearchLimit(input_json);

    var cands: std.ArrayListUnmanaged(proto.ToolDefinition) = .empty;
    defer cands.deinit(alloc);
    var matches: std.ArrayListUnmanaged(ToolSearchHit) = .empty;
    defer matches.deinit(alloc);

    for (definitions) |td| {
        if (!isDeferredTool(td.name)) continue;
        cands.append(alloc, td) catch break;
        const score = toolQueryScore(td, query);
        if (score.points > 0) matches.append(alloc, .{
            .def = td,
            .score = score,
            .visible = isToolPromoted(td.name),
        }) catch break;
    }

    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    g_registry_mutex.unlock();
    if (mgr) |m| {
        m.ensureServersForSearch(query);
        const mcp_tools = m.getToolDefinitions(alloc);
        defer if (mcp_tools.len > 0) alloc.free(mcp_tools);
        for (mcp_tools) |mt| {
            cands.append(alloc, mt) catch break;
            const score = toolQueryScore(mt, query);
            if (score.points > 0) matches.append(alloc, .{
                .def = mt,
                .score = score,
                .visible = isToolPromoted(mt.name),
            }) catch break;
        }
    }

    if (matches.items.len == 0) {
        return toolSearchNoMatch(alloc, query, cands.items, mgr);
    }

    // Rank: hidden matches before already-promoted ones (only the hidden ones
    // are actionable and worth materializing), then best match first with name
    // asc as the final stable tie-break (insertion sort; lists are short).
    // Ordering by name while several tools tie on score makes the cap evict the
    // strongest match, so the score carries the hit count and the hit position.
    for (1..matches.items.len) |i| {
        var j = i;
        while (j > 0) : (j -= 1) {
            const a = matches.items[j - 1];
            const b = matches.items[j];
            const better = if (b.visible != a.visible)
                !b.visible
            else
                toolScoreBetter(b.score, b.def.name, a.score, a.def.name);
            if (!better) break;
            const tmp = matches.items[j];
            matches.items[j] = matches.items[j - 1];
            matches.items[j - 1] = tmp;
        }
    }

    // A promoted tool is already in the tool list the model is reading, so
    // repeating its schema would only duplicate the largest payload in the tool
    // set. It still counts as a match though: answering "no_match" for a tool
    // the model already has is a lie that sends it off to scrape instead.
    var hidden: usize = 0;
    while (hidden < matches.items.len and !matches.items[hidden].visible) hidden += 1;
    if (hidden == 0) return toolSearchAlreadyVisible(alloc, query, matches.items);

    const keep = @min(hidden, limit);

    for (matches.items[0..keep]) |sm| promoteTool(sm.def.name);

    var out = utils.BufWriter.init(alloc);
    defer out.deinit();
    try out.writeAll("[");
    for (matches.items[0..keep], 0..) |sm, i| {
        const mt = sm.def;
        if (i > 0) try out.writeAll(",");
        const e_name = try json.escape(alloc, mt.name);
        defer alloc.free(e_name);
        const e_desc = try json.escape(alloc, mt.description);
        defer alloc.free(e_desc);
        try out.print(
            "{{\"name\":\"{s}\",\"description\":\"{s}\",\"input_schema\":{s}}}",
            .{ e_name, e_desc, mt.input_schema_json },
        );
    }
    try out.writeAll("]");
    return alloc.dupe(u8, out.list.items);
}

/// Response when every match is already visible to the caller.
/// PSEUDOCODE:
/// 1. Emit the matched names so the model stops searching and calls them.
/// 2. Say explicitly that no new schema is attached, so a missing `input_schema`
///    is not read as "the tool is broken".
fn toolSearchAlreadyVisible(alloc: Allocator, query: []const u8, matches: []const ToolSearchHit) ![]u8 {
    var out = utils.BufWriter.init(alloc);
    defer out.deinit();
    try out.writeAll("{\"already_visible\":true,\"hint\":\"");
    try out.print(
        prompts_mod.tool_search_already_visible_hint_fmt,
        .{query},
    );
    try out.writeAll("\",\"names\":[");
    const show = @min(matches.len, 5);
    for (matches[0..show], 0..) |m, i| {
        if (i > 0) try out.writeAll(",");
        try out.printJsonString(m.def.name);
    }
    try out.writeAll("]}");
    return alloc.dupe(u8, out.list.items);
}

/// Default and ceiling for the `limit` argument of the search sub-tools.
const default_search_limit: usize = 10;
/// Cap kept low on purpose: one match materializes a full tool schema, so an
/// unbounded `limit` would let a single call blow up the caller's context.
const max_search_limit: usize = 50;

/// Read the `limit` argument shared by `tool_search` and the skills search.
/// PSEUDOCODE:
/// 1. Read the value as an integer: both schemas declare `"type":"integer"`,
///    and a quoted-string reader would silently drop every value the caller
///    sends because a JSON number is not a quoted string.
/// 2. Missing/garbage -> default.
/// 3. Clamp to the ceiling so a large request cannot dump unlimited schemas.
fn parseSearchLimit(input_json: []const u8) usize {
    const requested = json.findInt(input_json, "limit", usize) orelse default_search_limit;
    return @min(requested, max_search_limit);
}

/// Quality of a query match. `points` alone cannot order two tools that score
/// the same, which is the whole bug: `web_search` and `web_fetch` both score 80
/// for the query "web search" even though only one matches both tokens.
const ToolScore = struct {
    /// 100 = whole query inside the name, 80 = token on a name word boundary,
    /// 60 = token inside a name word, 20 = token only in the description.
    points: usize = 0,
    /// Distinct query tokens matched in the name: "web search" hits both
    /// tokens of `web_search`, only one of `web_fetch`.
    name_hits: usize = 0,
    /// Byte offset of the first name hit relative to the name body (the
    /// `server__` prefix stripped), so a leading intent word outranks a
    /// trailing one: `web_search` (0) before `search_vertical` (7).
    name_offset: usize = std.math.maxInt(usize),
};

/// True when candidate `b` ranks before candidate `a`.
/// PSEUDOCODE:
/// 1. Higher points first.
/// 2. Then more distinct name tokens matched.
/// 3. Then an earlier hit in the name body.
/// 4. Then the shorter name (fewer noise segments).
/// 5. Then alphabetical, so the order stays deterministic between runs.
fn toolScoreBetter(b: ToolScore, b_name: []const u8, a: ToolScore, a_name: []const u8) bool {
    if (b.points != a.points) return b.points > a.points;
    if (b.name_hits != a.name_hits) return b.name_hits > a.name_hits;
    if (b.name_offset != a.name_offset) return b.name_offset < a.name_offset;
    if (b_name.len != a_name.len) return b_name.len < a_name.len;
    return std.mem.lessThan(u8, b_name, a_name);
}

/// Relevance of a tool for the query (`points == 0` means no match).
/// PSEUDOCODE:
/// 1. Whole query case-insensitive substring in the name -> points 100.
/// 2. Otherwise split the query into tokens and score each token against the
///    name (word boundary 80 > substring 60) or the description (20); the
///    strongest token becomes `points`.
/// 3. Count the distinct tokens that hit the name and keep the offset of the
///    earliest hit so ranking can separate a two-token match from a one-token
///    match that merely shares a suffix.
fn toolQueryScore(td: proto.ToolDefinition, query: []const u8) ToolScore {
    var result = ToolScore{};
    if (query.len == 0) return result;

    if (containsCI(td.name, query)) {
        result.points = 100;
        result.name_hits = 1;
        result.name_offset = nameOffset(td.name, query);
        return result;
    }

    // Counting needs "have I already seen this token?", and the token list comes
    // from the caller's own JSON string (tiny). A fixed-size stack set keeps the
    // scorer free of allocator plumbing; more tokens than this simply stop
    // counting extras, which only affects over-long queries.
    var seen: [16][]const u8 = undefined;
    var seen_len: usize = 0;

    // Token hits are measured on the name body, never on the `server__` prefix:
    // "web search" would otherwise match both tokens on every sibling of the
    // `websearch` server (the prefix itself contains `search`), which is the
    // exact tie that let the cap evict the best match.
    const body = toolNameBody(td.name);

    var tok_it = std.mem.tokenizeAny(u8, query, " \t_");
    while (tok_it.next()) |tok| {
        if (tok.len == 0) continue;
        var s: usize = 0;
        if (containsCI(body, tok)) {
            s = if (tokenAtWordBoundaryCI(body, tok)) 80 else 60;
            var counted = false;
            for (seen[0..seen_len]) |prev| {
                if (std.ascii.eqlIgnoreCase(prev, tok)) counted = true;
            }
            if (!counted) {
                if (seen_len < seen.len) {
                    seen[seen_len] = tok;
                    seen_len += 1;
                }
                result.name_hits += 1;
            }
            const off = nameOffset(td.name, tok);
            if (off < result.name_offset) result.name_offset = off;
        } else if (containsCI(td.name, tok)) {
            // Only the server prefix matched (e.g. tool "websearch", query
            // "search"): keep it findable, but rank it below any tool whose own
            // name carries the word.
            s = 40;
        } else if (containsCI(td.description, tok)) {
            s = 20;
        }
        if (s > result.points) result.points = s;
    }
    return result;
}

/// Name with the `server__` MCP prefix removed, so an MCP tool and a built-in
/// tool are scored on the same intent string.
fn toolNameBody(name: []const u8) []const u8 {
    const sep = std.mem.indexOf(u8, name, "__") orelse return name;
    return name[sep + 2 ..];
}

/// Byte offset of the first case-insensitive `needle` in the name body, else
/// maxInt. Falls back to the full name when the body does not contain it.
fn nameOffset(name: []const u8, needle: []const u8) usize {
    const body = toolNameBody(name);
    var i: usize = 0;
    while (i + needle.len <= body.len) : (i += 1) {
        if (containsCI(body[i .. i + needle.len], needle)) return i;
    }
    i = 0;
    while (i + needle.len <= name.len) : (i += 1) {
        if (containsCI(name[i .. i + needle.len], needle)) return i;
    }
    return std.math.maxInt(usize);
}

/// True when the token starts at a word boundary inside text (case-insensitive).
/// Boundaries are positions preceded by a non-alphanumeric char (e.g. "_", "-").
fn tokenAtWordBoundaryCI(text: []const u8, token: []const u8) bool {
    if (token.len >= text.len) return containsCI(text, token);
    var i: usize = 0;
    while (i + token.len <= text.len) : (i += 1) {
        if (!containsCI(text[i .. i + token.len], token)) continue;
        const at_start = i == 0;
        const preceded_by_sep = i > 0 and !std.ascii.isAlphanumeric(text[i - 1]);
        if (at_start or preceded_by_sep) return true;
    }
    return false;
}

/// Zero-match response for tool_search: a JSON object with a recovery hint and a
/// short list of closest tool names (case-insensitive Levenshtein distance <= 3).
fn toolSearchNoMatch(alloc: Allocator, query: []const u8, candidates: []const proto.ToolDefinition, mgr: ?*mcp_mod.McpClientManager) ![]u8 {
    // PSEUDOCODE:
    // 1. Rank candidate tool names by CI Levenshtein distance to the query.
    // 2. Keep names within distance 3 (at most 5).
    // 3. Emit {"no_match":true, "hint":"...", "closest_names":[...]} JSON.
    var ranked: std.ArrayListUnmanaged(struct { name: []const u8, dist: u32 }) = .empty;
    defer ranked.deinit(alloc);
    for (candidates) |cd| {
        const d = try levenshteinCICapped(alloc, cd.name, query, 4);
        if (d <= 3) {
            try ranked.append(alloc, .{ .name = cd.name, .dist = d });
        }
    }
    // Insertion sort by (dist, name); skip when list has 0/1 items
    // (1..0 underflows on usize).
    if (ranked.items.len > 1) {
        for (1..ranked.items.len) |i| {
            var j = i;
            while (j > 0) : (j -= 1) {
                const a = ranked.items[j - 1];
                const b = ranked.items[j];
                if (b.dist < a.dist or (b.dist == a.dist and std.mem.lessThan(u8, b.name, a.name))) {
                    const tmp = ranked.items[j];
                    ranked.items[j] = ranked.items[j - 1];
                    ranked.items[j - 1] = tmp;
                } else break;
            }
        }
    }

    var out = utils.BufWriter.init(alloc);
    defer out.deinit();
    try out.writeAll("{\"no_match\":true,\"hint\":\"");
    try out.print(prompts_mod.tool_search_no_match_hint_fmt, .{query});
    try out.writeAll("\",\"closest_names\":[");
    const show = @min(ranked.items.len, 5);
    for (ranked.items[0..show], 0..) |r, i| {
        if (i > 0) try out.writeAll(",");
        try out.printJsonString(r.name);
    }
    try out.writeAll("]");
    if (mgr) |m| {
        const lazy = m.lazyServerNames(alloc);
        defer if (lazy.len > 0) alloc.free(lazy);
        if (lazy.len > 0) {
            try out.writeAll(",\"unloaded_mcp_servers\":[");
            for (lazy, 0..) |sname, i| {
                if (i > 0) try out.writeAll(",");
                try out.printJsonString(sname);
            }
            try out.writeAll("]");
        }
    }
    try out.writeAll("}");
    return alloc.dupe(u8, out.list.items);
}

/// PSEUDOCODE:
/// 1. Fast reject: distance is always >= |a.len - b.len|; if that exceeds cap, return cap + 1.
/// 2. Two-row Levenshtein DP over the two inputs, comparing chars case-insensitively
///    (rows allocated on the heap: both inputs are user-free-text and unbounded).
/// 3. Early-exit as soon as the row minimum exceeds cap (ranking bound only).
fn levenshteinCICapped(alloc: Allocator, a: []const u8, b: []const u8, cap: u32) Allocator.Error!u32 {
    // PSEUDOCODE:
    // 1. If |a.len - b.len| > cap, distance > cap by construction.
    const big = if (a.len >= b.len) a.len else b.len;
    const small = if (a.len >= b.len) b.len else a.len;
    if (big - small > cap) return cap + 1;

    const n = b.len;
    var prev = try alloc.alloc(u32, n + 1);
    defer alloc.free(prev);
    var cur = try alloc.alloc(u32, n + 1);
    defer alloc.free(cur);
    for (0..(n + 1)) |i| prev[i] = @intCast(i);
    var rows: usize = 1;
    while (rows <= a.len) : (rows += 1) {
        cur[0] = @intCast(rows);
        var row_min = cur[0];
        for (1..(n + 1)) |j| {
            const cost: u32 = if (std.ascii.toLower(a[rows - 1]) == std.ascii.toLower(b[j - 1])) 0 else 1;
            const v = @min(@min(prev[j] + 1, cur[j - 1] + 1), prev[j - 1] + cost);
            cur[j] = v;
            if (v < row_min) row_min = v;
        }
        if (row_min > cap) return cap + 1;
        const t = prev;
        prev = cur;
        cur = t;
    }
    return if (prev[n] > cap) cap + 1 else prev[n];
}

/// Keyword triggers for extended tools (sent conditionally).
const Trigger = struct {
    tool: []const u8,
    keywords: []const []const u8,
};

const extended_triggers = [_]Trigger{
    // None in this minimal version.
    // Add here when introducing new extended tools.
};

// ---------------------------------------------------------------------------
// Tool selection
// ---------------------------------------------------------------------------

/// Buffer for filtered tool list (module-level, single-threaded safe).
var filtered_buf: [definitions.len + 64]proto.ToolDefinition = undefined;

/// Return all tool definitions (built-ins already carry `timeout_ms` after
/// `initSchemaInjection`).
pub fn getDefinitions() []const proto.ToolDefinition {
    return &definitions;
}

/// Return tool definitions relevant to user message.
/// Core tools are always included. Extended tools are added on keyword match.
/// MCP tools are appended if McpManager is available.
pub fn getRelevantDefinitions(alloc: Allocator, user_text: []const u8) []const proto.ToolDefinition {
    var count: usize = 0;

    // Core tools (subject to policy)
    for (&definitions) |*td| {
        if (!isCoreTool(td.name)) continue;
        if (!isPermitted(td.name)) continue;
        filtered_buf[count] = td.*;
        count += 1;
    }

    // Extended tools by keyword
    for (&extended_triggers) |*t| {
        for (t.keywords) |kw| {
            if (containsCI(user_text, kw)) {
                // Find definition
                for (&definitions) |*td| {
                    if (std.mem.eql(u8, td.name, t.tool) and isPermitted(td.name)) {
                        filtered_buf[count] = td.*;
                        count += 1;
                        break;
                    }
                }
                break;
            }
        }
    }

    // MCP tools
    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    g_registry_mutex.unlock();
    if (mgr) |m| {
        const mcp_tools = m.getToolDefinitions(alloc);
        defer if (mcp_tools.len > 0) alloc.free(mcp_tools);
        for (mcp_tools) |mt| {
            if (count >= filtered_buf.len) break;
            filtered_buf[count] = mt;
            count += 1;
        }
    }

    return filtered_buf[0..count];
}

pub fn isCoreTool(name: []const u8) bool {
    for (&core_tools) |ct| {
        if (std.mem.eql(u8, name, ct)) return true;
    }
    return false;
}

// PSEUDOCODE:
// 1. Normalize tool name
// 2. Return true if tool is in exploration tool set (file_read, read, grep, glob, skills)
// 3. Otherwise return false

/// Check if a tool is an exploration tool that should always remain available.
pub fn isExplorationTool(name: []const u8) bool {
    const norm = normalizeToolName(name);
    return std.mem.eql(u8, norm, "file_read") or
        std.mem.eql(u8, norm, "grep") or
        std.mem.eql(u8, norm, "glob") or
        std.mem.eql(u8, norm, "skills");
}

/// Match policy entry (trimmed) with tool name.
/// Entry ending in '*' -> wildcard prefix match on prefix before '*'.
/// Regular entry -> exact match.
fn matchesEntry(entry_trimmed: []const u8, name: []const u8) bool {
    // Wildcard prefix: entry = "mcp*" matches all names starting with "mcp"
    if (entry_trimmed.len > 0 and entry_trimmed[entry_trimmed.len - 1] == '*') {
        return std.mem.startsWith(u8, name, entry_trimmed[0 .. entry_trimmed.len - 1]);
    }
    return std.mem.eql(u8, entry_trimmed, name);
}

pub fn normalizeToolName(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "read_file")) return "file_read";
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "write_file")) return "file_write";
    if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "edit_file")) return "file_edit";
    if (std.mem.eql(u8, name, "sh") or std.mem.eql(u8, name, "shell") or std.mem.eql(u8, name, "terminal")) return "bash";
    if (std.mem.eql(u8, name, "memory_forget")) return "memory_delete";
    if (std.mem.eql(u8, name, "memory_search")) return "memory_recall";
    if (std.mem.eql(u8, name, "memory_list")) return "memory_read";
    return name;
}

/// Check if a name is a known built-in tool or recognized alias.
pub fn isBuiltinTool(name: []const u8) bool {
    const norm = normalizeToolName(name);
    if (std.mem.eql(u8, norm, "file_read") or
        std.mem.eql(u8, norm, "glob") or
        std.mem.eql(u8, norm, "grep"))
    {
        return true;
    }
    for (definitions) |td| {
        if (std.mem.eql(u8, norm, td.name)) return true;
    }
    return false;
}

pub fn isPermitted(name: []const u8) bool {
    // Block subagent calls if depth limit reached to avoid infinite recursion (Leaf Worker Pattern)
    if (std.mem.eql(u8, name, "invoke_subagent") or std.mem.eql(u8, name, "batch_invoke_subagents")) {
        const cur_depth = subagent.getCurrentDepth();
        const max_depth = subagent.getMaxDepth();
        if (cur_depth >= max_depth) return false;
    }

    const norm_name = normalizeToolName(name);

    while (!g_registry_mutex.tryLock()) {}
    const allow_list = g_allowlist;
    g_registry_mutex.unlock();
    if (allow_list) |l| {
        // Allowlist: ONLY allow listed tools
        var it = std.mem.splitScalar(u8, l, ',');
        while (it.next()) |entry| {
            const tr = std.mem.trim(u8, entry, " \t");
            const norm_entry = normalizeToolName(tr);
            if (matchesEntry(tr, name) or matchesEntry(norm_entry, norm_name)) return true;
        }
        return false; // not in allowlist
    }
    while (!g_registry_mutex.tryLock()) {}
    const block_list = g_blocklist;
    g_registry_mutex.unlock();
    if (block_list) |bl| {
        var it = std.mem.splitScalar(u8, bl, ',');
        while (it.next()) |entry| {
            const tr = std.mem.trim(u8, entry, " \t");
            const norm_entry = normalizeToolName(tr);
            if (matchesEntry(tr, name) or matchesEntry(norm_entry, norm_name)) return false;
        }
    }
    return true;
}

fn containsCI(text: []const u8, kw: []const u8) bool {
    if (kw.len > text.len) return false;
    var i: usize = 0;
    while (i + kw.len <= text.len) : (i += 1) {
        var match = true;
        for (0..kw.len) |j| {
            if (std.ascii.toLower(text[i + j]) != std.ascii.toLower(kw[j])) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Skills tool (lists skills from ~/.mini/skills + tools)
// ---------------------------------------------------------------------------

/// Read SKILL.md (or sub-resource) of a skill.
/// Returns null if unable to read.
fn readSkillFile(alloc: Allocator, io: std.Io, skill_path: []const u8) ?[]u8 {
    const cwd = std.Io.Dir.cwd();
    const file = cwd.openFile(io, skill_path, .{}) catch return null;
    defer file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.size == 0 or stat.size > skills_mod.MAX_SKILL_FILE) return null;
    const buf = alloc.alloc(u8, @intCast(stat.size)) catch return null;
    const n = utils.readAll(io, file, buf) catch {
        alloc.free(buf);
        return null;
    };
    return buf[0..n];
}

fn appendSubdirFiles(w: *utils.BufWriter, io: std.Io, dir_path: []const u8, sub: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var parent = cwd.openDir(io, dir_path, .{}) catch return;
    defer parent.close(io);
    var child = parent.openDir(io, sub, .{ .iterate = true }) catch return;
    defer child.close(io);

    var it = child.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .file) {
            try w.print("  - `{s}/{s}`\n", .{ sub, entry.name });
        }
    }
}

fn formatSkillDetail(alloc: Allocator, io: std.Io, s: *const skills_mod.SkillInfo, content: []const u8) ![]u8 {
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();

    try buf.print("## Skill: {s}\n\nPath: `{s}`\n", .{ s.name, s.path });
    if (s.version) |v| try buf.print("Version: {s}\n", .{v});
    if (s.author) |a| try buf.print("Author: {s}\n", .{a});
    if (s.platforms) |p| try buf.print("Platforms: {s}\n", .{p});
    if (s.requires_tools) |rt| try buf.print("Requires Tools: {s}\n", .{rt});
    try buf.writeAll("\n");

    if (s.has_references or s.has_templates or s.has_scripts) {
        try buf.writeAll("### Available Sub-Resources:\n");
        if (s.has_references) try appendSubdirFiles(&buf, io, s.dir_path, "references");
        if (s.has_templates) try appendSubdirFiles(&buf, io, s.dir_path, "templates");
        if (s.has_scripts) try appendSubdirFiles(&buf, io, s.dir_path, "scripts");
        try buf.writeAll(prompts_mod.skills_subresource_hint);
    }

    try buf.writeAll(content);
    return buf.toOwnedSlice();
}

fn executeSkillDetail(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Extract required 'name' argument and optional 'file_path'.
    // 2. Search matched skill in skills_mod.
    // 3. If file_path provided, sanitize sub-path and return sub-resource content.
    // 4. If file_path omitted, return SKILL.md content + sub-resource manifest.
    // 5. Fallback to tool definitions in registry.
    const name = json.findString(input_json, "name") orelse
        return std.fmt.allocPrint(alloc, "Error: 'name' field required for detail operation", .{});
    const file_path = json.findString(input_json, "file_path");

    if (skills_mod.getSkills()) |skills| {
        for (skills) |*s| {
            if (std.mem.eql(u8, s.name, name)) {
                if (file_path) |sub| {
                    if (sub.len > 0) {
                        const target_path = skills_mod.sanitizeSkillSubPath(alloc, s.dir_path, sub) catch {
                            return std.fmt.allocPrint(alloc, "Security error: invalid or unauthorized sub-path '{s}'", .{sub});
                        };
                        defer alloc.free(target_path);
                        if (readSkillFile(alloc, io, target_path)) |content| {
                            defer alloc.free(content);
                            return std.fmt.allocPrint(
                                alloc,
                                "## Skill Resource: {s} ({s})\n\n{s}",
                                .{ s.name, sub, content },
                            );
                        }
                        return std.fmt.allocPrint(alloc, "Resource '{s}' not found in skill '{s}'.", .{ sub, s.name });
                    }
                }
                if (readSkillFile(alloc, io, s.path)) |content| {
                    defer alloc.free(content);
                    return formatSkillDetail(alloc, io, s, content);
                }
                return std.fmt.allocPrint(alloc, "Skill '{s}' exists but could not read `{s}`.", .{ s.name, s.path });
            }
        }
    }

    for (&definitions) |*td| {
        if (std.mem.eql(u8, td.name, name)) {
            const schema = withModelTimeoutSchema(alloc, td.input_schema_json) catch td.input_schema_json;
            defer if (schema.ptr != td.input_schema_json.ptr) alloc.free(schema);
            return std.fmt.allocPrint(
                alloc,
                "## Tool: {s}\n\n{s}\n\n**Schema:**\n```json\n{s}\n```",
                .{ td.name, td.description, schema },
            );
        }
    }
    return std.fmt.allocPrint(alloc, "Skill or tool '{s}' not found.", .{name});
}


fn appendMcpToolsList(w: *utils.BufWriter) !void {
    // PSEUDOCODE: Lock registry mutex, inspect registered MCP tools, and print active list.
    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    g_registry_mutex.unlock();

    if (mgr) |m| {
        if (m.servers.items.len > 0) {
            try w.writeAll("\n## MCP Tools\n\n");
            for (m.servers.items) |*server| {
                for (server.tools.items) |t| {
                    try w.print("  ✓ **{s}** — {s}\n", .{ t.prefixed_name, t.description });
                }
            }
        }
    }
}

fn executeSkillList(alloc: Allocator) ![]u8 {
    // PSEUDOCODE:
    // 1. Print discovered skills from ~/.mini/skills.
    // 2. Print built-in tools with permission status.
    // 3. Print MCP tools via appendMcpToolsList.
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    const w = &buf;

    if (skills_mod.getSkills()) |skills| {
        try w.writeAll("## Skills (~/.mini/skills)\n\n");
        for (skills) |s| {
            try w.print("  📄 **{s}** — {s}\n  ↳ `{s}`\n", .{ s.name, s.description, s.path });
        }
        try w.writeAll("\n");
    }

    try w.writeAll("## Tools\n\n");
    for (&definitions) |*td| {
        const permitted = isPermitted(td.name);
        const status = if (permitted) "✓" else "✗";
        try w.print("  {s} **{s}** — {s}\n", .{ status, td.name, td.description });
    }
    try appendMcpToolsList(w);
    return buf.toOwnedSlice();
}

fn skillQueryScore(s: *const skills_mod.SkillInfo, query: []const u8) usize {
    // PSEUDOCODE: empty query matches all (score 1); name hit (100) beats description hit (30); 0 = no match.
    if (query.len == 0) return 1;
    if (containsCI(s.name, query)) return 100;
    if (containsCI(s.description, query)) return 30;
    return 0;
}

fn executeSkillSearch(alloc: Allocator, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Read query / limit from input JSON.
    // 2. Score every skill (name > description); drop zero scores.
    // 3. Insertion sort by score desc; cap by limit.
    // 4. Emit JSON array [{name, description, path}]; zero matches -> no_match hint object.
    const query = json.findString(input_json, "query") orelse "";
    const limit = parseSearchLimit(input_json);

    const Scored = struct { name: []const u8, desc: []const u8, path: []const u8, score: usize };
    var matches = std.ArrayListUnmanaged(Scored).empty;
    defer matches.deinit(alloc);

    if (skills_mod.getSkills()) |list| {
        for (list) |*s| {
            const sc = skillQueryScore(s, query);
            if (sc > 0) {
                matches.append(alloc, .{ .name = s.name, .desc = s.description, .path = s.path, .score = sc }) catch break;
            }
        }
    }

    if (matches.items.len == 0) {
        return std.fmt.allocPrint(
            alloc,
            prompts_mod.skills_search_no_match_fmt,
            .{query},
        );
    }

    // Insertion sort by score desc (list is short; stable enough for a top-N view).
    for (1..matches.items.len) |i| {
        var j = i;
        while (j > 0 and matches.items[j].score > matches.items[j - 1].score) : (j -= 1) {
            const tmp = matches.items[j];
            matches.items[j] = matches.items[j - 1];
            matches.items[j - 1] = tmp;
        }
    }

    var out = utils.BufWriter.init(alloc);
    defer out.deinit();
    try out.writeAll("[");
    const keep = @min(matches.items.len, limit);
    for (matches.items[0..keep], 0..) |m, i| {
        if (i > 0) try out.writeAll(",");
        const en = try json.escape(alloc, m.name);
        defer alloc.free(en);
        const ed = try json.escape(alloc, m.desc);
        defer alloc.free(ed);
        const ep = try json.escape(alloc, m.path);
        defer alloc.free(ep);
        try out.print(
            "{{\"name\":\"{s}\",\"description\":\"{s}\",\"path\":\"{s}\"}}",
            .{ en, ed, ep },
        );
    }
    try out.writeAll("]");
    return alloc.dupe(u8, out.list.items);
}

pub fn executeSkills(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Determine requested operation (detail vs search vs list).
    // 2. Dispatch to dedicated sub-handler.
    const operation = json.findString(input_json, "operation") orelse "list";
    if (std.mem.eql(u8, operation, "detail")) {
        return executeSkillDetail(alloc, io, input_json);
    }
    if (std.mem.eql(u8, operation, "search")) {
        return executeSkillSearch(alloc, input_json);
    }
    return executeSkillList(alloc);
}

/// Interrupt active bash process (called on tool deadline or SIGINT).
pub fn interruptActiveBash() void {
    bash_tool.interruptCurrent();
}

/// Force kill active bash process group with SIGKILL (called on deadline escalation).
pub fn forceKillActiveBash() void {
    bash_tool.forceKillCurrent();
}

/// Interrupt active MCP server (called on tool deadline or SIGINT).
///
/// Thread-safety: this may run on the SIGINT thread while the agent
/// worker thread is blocked in readStreaming on the child's pipe fds.
/// Therefore we only signal the child process here; the pipe fds and
/// child.stdin/stdout are NOT touched cross-thread. The worker's read loop
/// bails via signals.isInterrupted() and the pipes are closed exactly once,
/// under the per-server mutex, from shutdown on the owning thread.
pub fn interruptActiveMcp() void {
    signals.setInterrupted(true);
    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    g_registry_mutex.unlock();
    if (mgr) |m| {
        for (m.servers.items) |srv| {
            if (comptime builtin.os.tag != .windows) {
                if (srv.child_pid) |pid| {
                    if (pid > 0) _ = process_manager.signalProcessPid(@intCast(pid), .TERM);
                }
            }
        }
    }
}

/// Force kill active MCP server process group with SIGKILL (called on deadline escalation).
///
/// Thread-safety: same as interruptActiveMcp — only signal the child from
/// this thread; never touch the pipe fds or child.stdin/stdout cross-thread.
pub fn forceKillActiveMcp() void {
    signals.setInterrupted(true);
    while (!g_registry_mutex.tryLock()) {}
    const mgr = g_mcp;
    g_registry_mutex.unlock();
    if (mgr) |m| {
        for (m.servers.items) |srv| {
            if (comptime builtin.os.tag != .windows) {
                if (srv.child_pid) |pid| {
                    if (pid > 0) _ = process_manager.signalProcessPid(@intCast(pid), .KILL);
                }
            }
        }
    }
}

test "codeact as native tool: codeact in registry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Verify codeact definition exists in built-in definitions
    var found_def = false;
    for (definitions) |td| {
        if (std.mem.eql(u8, td.name, "codeact")) {
            found_def = true;
            try std.testing.expect(std.mem.indexOf(u8, td.description, "CodeAct") != null);
            break;
        }
    }
    try std.testing.expect(found_def);

    // Test executeTool with codeact
    const input_json =
        \\{"code":"console.log('Hello from codeact native tool'); 10 + 20;"}
    ;

    const output = try executeTool(alloc, io, "codeact", input_json);
    defer alloc.free(output);

    try std.testing.expect(std.mem.indexOf(u8, output, "[CodeAct Execution Output]") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Hello from codeact native tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "30") != null);
}

test "registry: subagent depth limit permission" {
    // Depth 0: allow invoke_subagent
    try std.testing.expect(isPermitted("invoke_subagent"));
    try std.testing.expect(isPermitted("batch_invoke_subagents"));

    // Set depth = 2 (max): automatically block
    const env_map = main.getEnvironMap();
    if (env_map == null) return error.SkipZigTest;

    const em = env_map.?;
    const prev_depth = em.get("MINI_SUBAGENT_DEPTH");
    const prev_max = em.get("MINI_MAX_SUBAGENT_DEPTH");

    em.put("MINI_SUBAGENT_DEPTH", "2") catch {};
    em.put("MINI_MAX_SUBAGENT_DEPTH", "2") catch {};
    defer {
        if (prev_depth) |v| em.put("MINI_SUBAGENT_DEPTH", v) catch {} else em.put("MINI_SUBAGENT_DEPTH", "0") catch {};
        if (prev_max) |v| em.put("MINI_MAX_SUBAGENT_DEPTH", v) catch {} else em.put("MINI_MAX_SUBAGENT_DEPTH", "0") catch {};
    }

    try std.testing.expect(!isPermitted("invoke_subagent"));
    try std.testing.expect(!isPermitted("batch_invoke_subagents"));
}

test "registry: executeSkills sub-resource resolution and path traversal" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "skills/test-subres/references");
    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/test-subres/SKILL.md",
        .data =
            \\---
            \\name: test-subres
            \\description: Testing sub resources
            \\---
            \\# Main Guide
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "skills/test-subres/references/spec.md",
        .data = "# Reference Specification Content",
    });

    const real_tmp_path = try tmp.dir.realPathFileAlloc(io, "skills", alloc);
    defer alloc.free(real_tmp_path);

    var env_map = std.process.Environ.Map.init(alloc);
    defer env_map.deinit();
    try env_map.put("MINI_HOME", real_tmp_path[0 .. real_tmp_path.len - "/skills".len]);

    const loaded = skills_mod.loadSkills(alloc, io, &env_map);
    defer skills_mod.deinitSkills();
    try std.testing.expect(loaded >= 1);

    // 1. Query with valid file_path
    const query_valid = "{\"operation\":\"detail\",\"name\":\"test-subres\",\"file_path\":\"references/spec.md\"}";
    const out_valid = try executeSkills(alloc, io, query_valid);
    defer alloc.free(out_valid);
    try std.testing.expect(std.mem.indexOf(u8, out_valid, "Reference Specification Content") != null);

    // 2. Query with path traversal attack
    const query_bad = "{\"operation\":\"detail\",\"name\":\"test-subres\",\"file_path\":\"../secret.txt\"}";
    const out_bad = try executeSkills(alloc, io, query_bad);
    defer alloc.free(out_bad);
    try std.testing.expect(std.mem.indexOf(u8, out_bad, "Security error") != null);
}

test "registry: executeToolDetailed reports bash exit!=0 and unknown tool as errors" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const fail_bash = try executeToolDetailed(alloc, io, "bash", "{\"command\":\"exit 2\"}");
    defer alloc.free(fail_bash.output);
    try std.testing.expect(fail_bash.is_error);

    const ok_bash = try executeToolDetailed(alloc, io, "bash", "{\"command\":\"true\"}");
    defer alloc.free(ok_bash.output);
    try std.testing.expect(!ok_bash.is_error);

    const unknown = try executeToolDetailed(alloc, io, "nonexistent_tool_xyz", "{}");
    defer alloc.free(unknown.output);
    try std.testing.expect(unknown.is_error);

    const removed_attach = try executeToolDetailed(alloc, io, "image_attach", "{\"path\":\"/tmp/x.png\"}");
    defer alloc.free(removed_attach.output);
    try std.testing.expect(removed_attach.is_error);
}

test "registry: file_read is essential by default while image_attach is removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    setPolicy(null, null);
    setMcpManager(null);
    setDeferredToolsEnabled(true);
    resetPromotedTools();

    for (definitions) |td| {
        try std.testing.expect(!std.mem.eql(u8, td.name, "image_attach"));
    }

    try std.testing.expect(isEssentialTool("file_read"));
    try std.testing.expect(!isDeferredTool("file_read"));
    const defs = resolveDeferredTools(alloc);
    var found_file_read = false;
    for (defs) |td| {
        if (std.mem.eql(u8, td.name, "file_read")) found_file_read = true;
    }
    try std.testing.expect(found_file_read);
    resetPromotedTools();
}

test "registry: timeout_ms schemas are comptime-owned (no allocation = no exit leak)" {
    // PSEUDOCODE:
    // 1. Snapshot the advertised schema pointers/text.
    // 2. Call the lifecycle pair (init/deinit) with an allocator that FAILS on
    //    the first allocation: they must not allocate at all, otherwise an exit
    //    path that misses the defer would leak again.
    // 3. Every advertised schema must already carry timeout_ms, and pointers
    //    must be identical before/after — proof of comptime ownership.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const failing_alloc = failing.allocator();

    var before: [definitions.len][*]const u8 = undefined;
    for (&definitions, 0..) |*td, i| before[i] = td.input_schema_json.ptr;

    initSchemaInjection(failing_alloc);
    for (definitions) |td| {
        try std.testing.expect(std.mem.indexOf(u8, td.input_schema_json, "\"timeout_ms\"") != null);
    }
    deinitSchemaInjection(failing_alloc);

    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
    try std.testing.expectEqual(@as(usize, 0), failing.deallocations);
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes);

    for (&definitions, 0..) |*td, i| {
        try std.testing.expectEqual(before[i], td.input_schema_json.ptr);
    }
}

test "registry: withModelTimeoutSchema still injects for runtime (MCP/dynamic) schemas" {
    const alloc = std.testing.allocator;

    const injected = try withModelTimeoutSchema(alloc, "{\"type\":\"object\",\"properties\":{}}");
    defer alloc.free(injected);
    try std.testing.expect(std.mem.indexOf(u8, injected, "\"timeout_ms\"") != null);

    const empty_obj = try withModelTimeoutSchema(alloc, "{}");
    defer alloc.free(empty_obj);
    try std.testing.expectEqualStrings(
        "{\"timeout_ms\":\"integer milliseconds the MODEL estimates this call needs (always set it; clamped 1000..3600000)\"}",
        empty_obj,
    );

    // Idempotent: an already-injected schema is returned unchanged.
    const again = try withModelTimeoutSchema(alloc, injected);
    defer alloc.free(again);
    try std.testing.expectEqualStrings(injected, again);
}
