//! tool_timeout.zig — Per-tool-call wall-clock timeouts (replaces the old Thread-2 watchdog).
//!
//! Every tool dispatch runs under an explicit deadline. Handlers that poll
//! (bash, MCP stdio, QuickJS, subagent) observe `CancelToken`/deadline and
//! unwind cooperatively; handlers for processes we spawned additionally get
//! TERM→grace→KILL through the registry's cancel hooks. A timeout is a
//! tool-level error (`timed_out=true`), never a turn kill.

const std = @import("std");
const json = @import("json.zig");
const utils = @import("utils.zig");

/// Fastest allowed per-call budget and the hard ceiling for any override.
pub const MIN_MS: u64 = 1_000;
pub const MAX_MS: u64 = 3_600_000; // 1h

pub const Kind = enum {
    inline_fast,
    bash,
    http,
    mcp,
    subagent,
    codeact,

    pub fn defaultMs(self: Kind) u64 {
        return switch (self) {
            .inline_fast => 30_000,
            .bash => 600_000,
            .http => 120_000,
            .mcp => 300_000,
            .subagent => 1_800_000,
            .codeact => 600_000,
        };
    }

    pub fn envSuffix(self: Kind) []const u8 {
        return switch (self) {
            .inline_fast => "INLINE",
            .bash => "BASH",
            .http => "HTTP",
            .mcp => "MCP",
            .subagent => "SUBAGENT",
            .codeact => "CODEACT",
        };
    }
};

/// How a tool call ended. Rendered into the observation so the model can tell
/// "the command really failed" apart from "the deadline cut it short".
pub const Termination = enum {
    completed,
    /// Deadline (model estimate, env override or kind default) cut the call.
    killed_by_budget,
    /// The child died from a signal instead of exiting on its own.
    signalled,
    /// Ran to completion but reported an error (non-zero exit, tool error, ...).
    failed,
};

pub fn terminationLabel(t: Termination) []const u8 {
    return switch (t) {
        .completed => "completed",
        .killed_by_budget => "killed_by_budget",
        .signalled => "signalled",
        .failed => "failed",
    };
}

/// PSEUDOCODE:
/// 1. Derive the smallest budget we accept for a kind from its sanity default.
/// 2. The model's estimate is a tuning hint, not authority to shrink a
///    long-running kind pathologically (a 4-minute build must never get a
///    15-second budget, which previously guaranteed a kill and a blind retry).
/// 3. Operator overrides (`MINI_TOOL_TIMEOUT_*` env) bypass the floor: they are
///    explicit and must stay deterministic for tests/benchmarks.
pub fn minAcceptMs(kind: Kind) u64 {
    return @max(MIN_MS, kind.defaultMs() / 2);
}

/// Exact built-in names; anything else reaching dispatch is an MCP tool.
/// This list must mirror the names that can actually reach dispatch in
/// `registry.executeToolInternalDetailed` (schema names + alias fallback
/// arms). A defined name that is missing here silently falls through to
/// the MCP default budget (300s) and the wrong env-var namespace
/// (`MINI_TOOL_TIMEOUT_MCP_MS`) — the Lean miss-case census caught exactly
/// that for `batch_invoke_subagents` and `artifact_write/read`.
const INLINE_TOOLS = [_][]const u8{
    "file_read",     "file_write",     "file_edit",
    "glob",          "grep",           "memory_read",
    "memory_write",  "memory_recall",  "memory_delete",
    "memory_forget", "save_skill",     "install_skill",
    "list_skills",   "compress_done",  "image_attach",
    "tool_search",   "skills",         "session_diagnostics",
    "artifact_save", "artifact_list",  "artifact_write",
    "artifact_read",
};

pub fn classifyTool(name: []const u8) Kind {
    if (std.mem.eql(u8, name, "bash")) return .bash;
    if (std.mem.eql(u8, name, "sh")) return .bash;
    if (std.mem.eql(u8, name, "shell")) return .bash;
    if (std.mem.eql(u8, name, "terminal")) return .bash;
    if (std.mem.eql(u8, name, "codeact")) return .codeact;
    if (std.mem.eql(u8, name, "http_request")) return .http;
    if (std.mem.eql(u8, name, "invoke_subagent")) return .subagent;
    // Live schema + dispatch name (registry definitions / dispatch arm).
    if (std.mem.eql(u8, name, "batch_invoke_subagents")) return .subagent;
    // Legacy alias kept for any caller still using the old programmatic name.
    if (std.mem.eql(u8, name, "batch_subagent")) return .subagent;
    // LLM file/shell aliases normalized in dispatch (`normalizeToolName`):
    // classify on the RAW name so budget + env namespace match the handler
    // that will actually run. Without this they fell through to .mcp (300s).
    if (std.mem.eql(u8, name, "read")) return .inline_fast;
    if (std.mem.eql(u8, name, "read_file")) return .inline_fast;
    if (std.mem.eql(u8, name, "write")) return .inline_fast;
    if (std.mem.eql(u8, name, "write_file")) return .inline_fast;
    if (std.mem.eql(u8, name, "edit")) return .inline_fast;
    if (std.mem.eql(u8, name, "edit_file")) return .inline_fast;
    for (INLINE_TOOLS) |t| {
        if (std.mem.eql(u8, name, t)) return .inline_fast;
    }
    return .mcp;
}

pub fn clampMs(v: u64) u64 {
    if (v == 0) return 0;
    return @min(@max(v, MIN_MS), MAX_MS);
}

fn envMs(name: []const u8) ?u64 {
    var zbuf: [192]u8 = @splat(0);
    if (name.len >= zbuf.len) return null;
    @memcpy(zbuf[0..name.len], name);
    const raw = utils.getEnvSlice(zbuf[0..name.len :0].ptr) orelse return null;
    const v = std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t"), 10) catch return null;
    const c = clampMs(v);
    return if (c == 0) null else c;
}

/// Estimate the model is instructed to supply on EVERY tool call. The schema
/// injection below advertises `timeout_ms` on every tool; this is the value
/// the model itself estimates for the work it is about to start.
pub const ESTIMATE_FIELD = "timeout_ms";

/// JSON fragment injected into every tool's input schema. The model MUST
/// estimate its own budget for each call (see prompts/system.zig guidance);
/// the runtime clamps it to [MIN_MS, MAX_MS].
pub const SCHEMA_FRAGMENT =
    ",\"timeout_ms\":\"integer milliseconds the MODEL estimates this call needs (always set it; clamped 1000..3600000)\"";

/// Per-call override from the tool input JSON (the model's own estimate):
/// `timeout_ms` wins, then `timeout_s` / `timeout_secs` (seconds → ms).
/// 0/negative = no estimate supplied.
pub fn inputOverrideMs(input_json: []const u8) ?u64 {
    if (input_json.len == 0) return null;
    if (json.findInt(input_json, "timeout_ms", i64)) |v| {
        if (v > 0) return clampMs(@intCast(v));
    }
    if (json.findInt(input_json, "timeout_s", i64)) |v| {
        if (v > 0) return clampMs(@intCast(v * 1000));
    }
    if (json.findInt(input_json, "timeout_secs", i64)) |v| {
        if (v > 0) return clampMs(@intCast(v * 1000));
    }
    return null;
}

/// Whether the model itself supplied an estimate for this call.
pub fn hasModelEstimate(input_json: []const u8) bool {
    return inputOverrideMs(input_json) != null;
}

/// PSEUDOCODE:
/// 1. Explicit operator overrides win (they are the escape hatch used by tests,
///    benchmarks and users who know better): `MINI_TOOL_TIMEOUT_<KIND>_MS`,
///    then `MINI_TOOL_TIMEOUT_<TOOL>_MS`, then `MINI_TOOL_TIMEOUT_DEFAULT_MS`.
/// 2. Otherwise the model's per-call estimate, raised to the kind floor — an
///    estimate may tune a budget but may not shrink a long-running kind
///    pathologically (a 15s estimate for a 4-minute build guarantees a kill).
/// 3. Otherwise the kind default.
pub fn resolveTimeoutMs(tool_name: []const u8, input_json: []const u8) u64 {
    const kind = classifyTool(tool_name);
    if (kindEnvMs(kind)) |v| return v;
    if (toolEnvMs(tool_name)) |v| return v;
    if (envMs("MINI_TOOL_TIMEOUT_DEFAULT_MS")) |v| return v;
    if (inputOverrideMs(input_json)) |model_ms| return @max(model_ms, minAcceptMs(kind));
    return kind.defaultMs();
}

fn kindEnvMs(kind: Kind) ?u64 {
    var buf: [128]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "MINI_TOOL_TIMEOUT_{s}_MS", .{kind.envSuffix()}) catch return null;
    return envMs(name);
}

fn toolEnvMs(tool_name: []const u8) ?u64 {
    var ubuf: [160]u8 = undefined;
    var nbuf: [192]u8 = undefined;
    if (tool_name.len >= ubuf.len) return null;
    const uname = ubuf[0..tool_name.len];
    for (uname, tool_name) |*dst, src| {
        dst.* = if (src == '-') '_' else std.ascii.toUpper(src);
    }
    const name = std.fmt.bufPrint(&nbuf, "MINI_TOOL_TIMEOUT_{s}_MS", .{uname}) catch return null;
    return envMs(name);
}

/// Atomic cancel flag shared with a running handler.
pub const CancelToken = struct {
    flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn cancel(self: *CancelToken) void {
        self.flag.store(true, .release);
    }
    pub fn isCancelled(self: *const CancelToken) bool {
        return self.flag.load(.acquire);
    }
    pub fn reset(self: *CancelToken) void {
        self.flag.store(false, .release);
    }
};

/// Monotonic wall-clock deadline (ms epoch from `milliTimestamp`).
pub const Deadline = struct {
    end_ms: i64,
    budget_ms: u64,

    pub fn fromNowMs(budget_ms: u64) Deadline {
        const now = utils.milliTimestamp();
        return .{ .end_ms = now + @as(i64, @intCast(@min(budget_ms, MAX_MS))), .budget_ms = budget_ms };
    }
    pub fn remainingMs(self: Deadline) i64 {
        return self.end_ms - utils.milliTimestamp();
    }
    pub fn expired(self: Deadline) bool {
        return self.remainingMs() <= 0;
    }
    /// Remaining budget in whole seconds (ceil, min 1 when not expired) for
    /// APIs that take `timeout_s`.
    pub fn remainingSecs(self: Deadline) u32 {
        const r = self.remainingMs();
        if (r <= 0) return 0;
        const s = @divTrunc(r + 999, 1000);
        return @intCast(@min(s, MAX_MS / 1000));
    }
};

/// Thread-local current call context, set by the registry around dispatch so
/// leaf handlers (bash/mcp/quickjs) can read the same deadline/token without
/// threading a new parameter through every tool signature.
const Ctx = struct {
    var deadline: ?Deadline = null;
    var token: ?*CancelToken = null;
    var tool: []const u8 = "";
};

pub fn enterCall(tool_name: []const u8, budget_ms: u64, token: *CancelToken) Deadline {
    const d = Deadline.fromNowMs(budget_ms);
    Ctx.deadline = d;
    Ctx.token = token;
    Ctx.tool = tool_name;
    return d;
}

pub fn exitCall() void {
    Ctx.deadline = null;
    Ctx.token = null;
    Ctx.tool = "";
}

/// Push a nested call context (e.g. a CodeAct `mini.sh` operation inside an
/// outer `codeact` dispatch) and return the previous context for restore.
/// The nested budget is clamped to the outer deadline's remaining time so a
/// model estimate can never extend beyond the enclosing tool budget.
pub const SavedCtx = struct {
    deadline: ?Deadline,
    token: ?*CancelToken,
    tool: []const u8,
};

pub fn enterNestedCall(tool_name: []const u8, budget_ms: u64, token: *CancelToken) SavedCtx {
    const saved: SavedCtx = .{ .deadline = Ctx.deadline, .token = Ctx.token, .tool = Ctx.tool };
    var eff_ms = budget_ms;
    if (Ctx.deadline) |outer| {
        const rem = outer.remainingMs();
        const rem_u: u64 = if (rem <= 0) 0 else @intCast(rem);
        eff_ms = @min(eff_ms, rem_u);
        // Keep the outer end instant when nested budget is tighter/equal:
        // installing eff_ms from now lands <= outer end either way.
    }
    _ = enterCall(tool_name, eff_ms, token);
    return saved;
}

pub fn restoreCtx(saved: SavedCtx) void {
    Ctx.deadline = saved.deadline;
    Ctx.token = saved.token;
    Ctx.tool = saved.tool;
}

pub fn currentDeadline() ?Deadline {
    return Ctx.deadline;
}

pub fn currentToken() ?*CancelToken {
    return Ctx.token;
}

pub fn currentTool() []const u8 {
    return Ctx.tool;
}

/// True when the active call's deadline has passed or its token was cancelled.
pub fn isCancelled() bool {
    if (Ctx.token) |t| {
        if (t.isCancelled()) return true;
    }
    if (Ctx.deadline) |d| {
        if (d.expired()) return true;
    }
    return false;
}

pub fn formatTimeoutError(alloc: std.mem.Allocator, tool_name: []const u8, budget_ms: u64) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "Error: tool '{s}' killed_by_budget after {d}ms. No output was captured before the deadline. Estimate a larger \"timeout_ms\" only if this work legitimately needs longer; otherwise narrow the command.",
        .{ tool_name, budget_ms },
    );
}

/// Status line appended AFTER whatever a tool managed to capture before its
/// deadline, so the model keeps the partial payload instead of re-running the
/// same command blind (it used to be discarded, which caused retry loops).
pub fn appendBudgetStatus(w: anytype, tool_name: []const u8, budget_ms: u64, termination: Termination) !void {
    try w.print(
        "\n\n[{s}] {s} after {d}ms budget. The output above is PARTIAL: it was captured before the deadline, the command did not finish. Re-estimate \"timeout_ms\" larger only if this work legitimately needs longer; otherwise narrow the command or inspect the partial result.",
        .{ tool_name, terminationLabel(termination), budget_ms },
    );
}

test "classifyTool maps built-ins and falls back to mcp" {
    try std.testing.expectEqual(Kind.bash, classifyTool("bash"));
    try std.testing.expectEqual(Kind.codeact, classifyTool("codeact"));
    try std.testing.expectEqual(Kind.http, classifyTool("http_request"));
    try std.testing.expectEqual(Kind.subagent, classifyTool("invoke_subagent"));
    try std.testing.expectEqual(Kind.subagent, classifyTool("batch_subagent"));
    // Live batch schema/dispatch name (was falling through to .mcp 300s).
    try std.testing.expectEqual(Kind.subagent, classifyTool("batch_invoke_subagents"));
    // LLM aliases dispatch to file/bash handlers; they must classify alike,
    // not fall through to the MCP default (300s).
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("read"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("read_file"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("write"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("write_file"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("edit"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("edit_file"));
    try std.testing.expectEqual(Kind.bash, classifyTool("sh"));
    try std.testing.expectEqual(Kind.bash, classifyTool("shell"));
    try std.testing.expectEqual(Kind.bash, classifyTool("terminal"));
    // artifact tools are plain local file IO (like artifact_list): 30s class.
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("artifact_write"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("artifact_read"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("artifact_list"));
    try std.testing.expectEqual(Kind.inline_fast, classifyTool("file_read"));
    try std.testing.expectEqual(Kind.mcp, classifyTool("ocypode__save_news_markdown"));
    try std.testing.expectEqual(Kind.mcp, classifyTool("some_unknown_tool"));
}

test "inputOverrideMs reads timeout_ms then seconds, ignores zero" {
    try std.testing.expectEqual(@as(?u64, 5000), inputOverrideMs("{\"command\":\"x\",\"timeout_ms\":5000}"));
    try std.testing.expectEqual(@as(?u64, 42_000), inputOverrideMs("{\"timeout_s\":42}"));
    try std.testing.expectEqual(@as(?u64, 7_000), inputOverrideMs("{\"timeout_secs\":7}"));
    try std.testing.expectEqual(@as(?u64, 9_000), inputOverrideMs("{\"timeout_ms\":9000,\"timeout_s\":1}"));
    try std.testing.expectEqual(@as(?u64, null), inputOverrideMs("{\"timeout_ms\":0}"));
    try std.testing.expectEqual(@as(?u64, null), inputOverrideMs("{\"command\":\"echo hi\"}"));
    try std.testing.expectEqual(@as(?u64, null), inputOverrideMs(""));
}

test "clampMs bounds overrides" {
    try std.testing.expectEqual(@as(u64, 0), clampMs(0));
    try std.testing.expectEqual(MIN_MS, clampMs(5));
    try std.testing.expectEqual(MAX_MS, clampMs(std.math.maxInt(u64)));
}

test "resolveTimeoutMs honours per-call override over kind default" {
    // A2: a model estimate below the kind floor is raised (12s bash build is
    // not a budget); inside a fast kind the same estimate is above its floor.
    try std.testing.expectEqual(minAcceptMs(.bash), resolveTimeoutMs("bash", "{\"timeout_ms\":12345}"));
    // Same estimate on a fast kind: 12s is below its 15s floor, 45s passes through.
    try std.testing.expectEqual(minAcceptMs(.inline_fast), resolveTimeoutMs("file_read", "{\"timeout_ms\":12345}"));
    try std.testing.expectEqual(@as(u64, 45_000), resolveTimeoutMs("file_read", "{\"timeout_ms\":45000}"));
    try std.testing.expectEqual(Kind.bash.defaultMs(), resolveTimeoutMs("bash", "{}"));
    try std.testing.expectEqual(Kind.inline_fast.defaultMs(), resolveTimeoutMs("file_read", "{}"));
}

test "A2: model estimates below the kind floor are raised, env overrides are not" {
    // A 15s estimate for a 4-minute build used to be accepted verbatim, which
    // guaranteed a kill + blind retry. It must now be raised to the bash floor.
    try std.testing.expectEqual(minAcceptMs(.bash), resolveTimeoutMs("bash", "{\"timeout_ms\":15000}"));
    try std.testing.expectEqual(minAcceptMs(.bash), resolveTimeoutMs("bash", "{\"timeout_ms\":1000}"));
    try std.testing.expectEqual(@as(u64, 300_000), minAcceptMs(.bash));
    try std.testing.expectEqual(@as(u64, 15_000), minAcceptMs(.inline_fast));
    try std.testing.expectEqual(@as(u64, 60_000), minAcceptMs(.http));
    try std.testing.expectEqual(@as(u64, 150_000), minAcceptMs(.mcp));
    try std.testing.expectEqual(@as(u64, 900_000), minAcceptMs(.subagent));

    // An estimate at or above the floor passes through untouched.
    try std.testing.expectEqual(@as(u64, 300_000), resolveTimeoutMs("bash", "{\"timeout_ms\":300000}"));
    try std.testing.expectEqual(@as(u64, 400_000), resolveTimeoutMs("bash", "{\"timeout_ms\":400000}"));
    // A tiny estimate on a fast kind still gets that kind's (smaller) floor.
    try std.testing.expectEqual(minAcceptMs(.inline_fast), resolveTimeoutMs("file_read", "{\"timeout_ms\":1200}"));
}

/// libc bindings for the env-override test (std 0.16 exposes no setenv; the
/// runtime reads this namespace through `utils.getEnvSlice`/`getenv`).
extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;

test "A2: operator env override bypasses the kind floor" {
    // PSEUDOCODE:
    // 1. Export MINI_TOOL_TIMEOUT_BASH_MS=3000 for this process.
    // 2. The env value must win over the kind floor: it is explicit operator
    //    intent and the only way tests/benchmarks can exercise short budgets.
    // 3. Unset it again (defer) so later tests keep kind defaults.
    try std.testing.expectEqual(@as(c_int, 0), setenv("MINI_TOOL_TIMEOUT_BASH_MS", "3000", 1));
    defer _ = unsetenv("MINI_TOOL_TIMEOUT_BASH_MS");
    try std.testing.expectEqual(@as(u64, 3000), resolveTimeoutMs("bash", "{\"timeout_ms\":3000}"));
    // The floor still applies to the model path once the override is gone.
}

test "deadline expires and remainingSecs behaves" {
    const past = Deadline{ .end_ms = utils.milliTimestamp() - 10, .budget_ms = 5 };
    try std.testing.expect(past.expired());
    try std.testing.expectEqual(@as(u32, 0), past.remainingSecs());
    const future = Deadline.fromNowMs(60_000);
    try std.testing.expect(!future.expired());
    try std.testing.expect(future.remainingSecs() >= 59 and future.remainingSecs() <= 60);
    try std.testing.expect(future.remainingMs() > 0);
}

test "cancel token flips" {
    var tok = CancelToken{};
    try std.testing.expect(!tok.isCancelled());
    tok.cancel();
    try std.testing.expect(tok.isCancelled());
    tok.reset();
    try std.testing.expect(!tok.isCancelled());
}

test "model-estimate helpers: schema fragment + hasModelEstimate" {
    try std.testing.expect(std.mem.indexOf(u8, SCHEMA_FRAGMENT, ESTIMATE_FIELD) != null);
    try std.testing.expect(hasModelEstimate("{\"command\":\"x\",\"timeout_ms\":45000}"));
    try std.testing.expect(!hasModelEstimate("{\"command\":\"x\"}"));
    try std.testing.expect(!hasModelEstimate("{}"));
    try std.testing.expect(!hasModelEstimate("{\"timeout_ms\":0}"));
}
