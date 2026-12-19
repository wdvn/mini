//! adaptive.zig — Unified Adaptive Provider client.
//!
//! Normalizes backend dispatch across all four wire protocols:
//! - chat_completions (POST /chat/completions)
//! - responses (POST /responses)
//! - messages (POST /messages)
//! - decisions (POST /api/alpha/decisions)
//! Handles endpoint formatting, authentication header injection,
//! and auto-negotiation protocol fallback.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../core/protocol.zig");
const json = @import("../core/json.zig");
const http_lib = @import("../lib/http_request.zig");
const utils = @import("../core/utils.zig");
const hooks = @import("../core/hooks.zig");
const main = @import("../main.zig");
const provider = @import("provider.zig");
const protocols = @import("protocols/mod.zig");
const StreamCtx = protocols.StreamCtx;
const JsProviderAdapter = @import("js_provider.zig").JsProviderAdapter;
const ThinkingFilter = @import("thinking_filter.zig").Filter;
const capabilities = @import("capabilities.zig");

pub const ProtocolMode = provider.WireProtocol;
pub const getRootApiUrl = protocols.getRootApiUrl;
pub const sanitizeToolName = protocols.sanitizeToolName;

/// Serialize ProviderProfile to JSON for passing to JS provider select() hook.
pub fn providerProfileToJson(buf: *[512]u8, prof: provider.ProviderProfile) []const u8 {
    const proto_str = switch (prof.protocol) {
        .chat_completions => "chat_completions",
        .responses => "responses",
        .messages => "messages",
        .decisions => "decisions",
        .auto => "auto",
    };
    const rf_str = switch (prof.reasoning_field) {
        .reasoning_content => "reasoning_content",
        .reasoning => "reasoning",
        .both => "both",
    };
    const echo_str = switch (prof.echo_policy) {
        .drop => "drop",
        .echo_required => "echo_required",
        .echo_optional => "echo_optional",
    };
    const tags_str = switch (prof.thinking_tags) {
        .english_only => "english_only",
        .english_and_chinese => "english_and_chinese",
        .none => "none",
    };
    const rp_str = switch (prof.reasoning_param) {
        .top_level_effort => "top_level_effort",
        .nested_reasoning_object => "nested_reasoning_object",
        .unsupported => "unsupported",
    };
    return std.fmt.bufPrint(buf, "{{\"protocol\":\"{s}\",\"reasoning_field\":\"{s}\",\"echo_policy\":\"{s}\",\"thinking_tags\":\"{s}\",\"reasoning_param\":\"{s}\",\"supports_stream_options\":{s},\"use_completion_tokens\":{s}}}", .{
        proto_str, rf_str, echo_str, tags_str, rp_str,
        if (prof.supports_stream_options) "true" else "false",
        if (prof.use_completion_tokens) "true" else "false",
    }) catch "{}";
}

pub fn formatEndpointUrl(base_url: []const u8, protocol: provider.WireProtocol, buf: *[512]u8) []const u8 {
    if (protocol == .decisions) {
        return protocols.decisions.formatEndpointUrl(base_url, buf);
    }
    const root_url = protocols.decisions.getRootApiUrl(base_url);
    const suffix = switch (protocol) {
        .chat_completions => "chat/completions",
        .responses => "responses",
        .messages => "messages",
        .decisions => "decisions",
        .auto => "responses",
    };
    const sep = if (std.mem.endsWith(u8, root_url, "/")) "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ root_url, sep, suffix }) catch base_url;
}

pub fn formatAuthHeader(api_header: []const u8, api_key: []const u8, protocol: provider.WireProtocol, buf: *[512]u8) []const u8 {
    const api_key_str = if (api_key.len > 0) api_key else "nokey";
    if (protocol == .messages) {
        return std.fmt.bufPrint(buf, "x-api-key: {s}", .{api_key_str}) catch "x-api-key: nokey";
    }
    if (std.mem.eql(u8, api_header, "Authorization")) {
        return std.fmt.bufPrint(buf, "Authorization: Bearer {s}", .{api_key_str}) catch "Authorization: Bearer nokey";
    }
    return std.fmt.bufPrint(buf, "{s}: {s}", .{ api_header, api_key_str }) catch "Authorization: Bearer nokey";
}

pub const Client = struct {
    alloc: Allocator,
    url: []const u8,
    api_key: []const u8,
    api_header: []const u8,
    model: []const u8,
    max_tokens: u32,
    protocol_mode: provider.WireProtocol,
    cached_protocol: ?provider.WireProtocol = null,
    profile: provider.ProviderProfile,
    provider_js_list: []const []const u8 = &.{},

    active_reasoning_effort: ?[]const u8 = null,
    active_reasoning_max_tokens: ?u32 = null,
    active_thinking_budget: ?u32 = null,
    disable_reasoning_effort: bool = false,
    disable_stream_options: bool = false,
    use_completion_tokens: bool = false,

    pub fn init(
        alloc: Allocator,
        url: []const u8,
        api_key: []const u8,
        api_header: []const u8,
        model: []const u8,
        max_tokens: u32,
        protocol_mode: provider.WireProtocol,
    ) Client {
        const prof = provider.resolveProfile(null, url);
        return initWithProfile(alloc, url, api_key, api_header, model, max_tokens, protocol_mode, prof);
    }

    pub fn initWithProvider(
        alloc: Allocator,
        url: []const u8,
        api_key: []const u8,
        api_header: []const u8,
        model: []const u8,
        max_tokens: u32,
        protocol_mode: provider.WireProtocol,
        provider_key: []const u8,
    ) Client {
        const prof = provider.resolveProfile(provider_key, url);
        return initWithProfile(alloc, url, api_key, api_header, model, max_tokens, protocol_mode, prof);
    }

    pub fn initWithProfile(
        alloc: Allocator,
        url: []const u8,
        api_key: []const u8,
        api_header: []const u8,
        model: []const u8,
        max_tokens: u32,
        protocol_mode: provider.WireProtocol,
        prof: provider.ProviderProfile,
    ) Client {
        const norm_model = capabilities.normalizeModelAlias(model);
        return .{
            .alloc = alloc,
            .url = url,
            .api_key = api_key,
            .api_header = api_header,
            .model = norm_model,
            .max_tokens = max_tokens,
            .protocol_mode = protocol_mode,
            .profile = prof,
            .disable_stream_options = !prof.supports_stream_options,
            .use_completion_tokens = prof.use_completion_tokens,
        };
    }

    pub fn setReasoningEffort(self: *Client, effort: ?[]const u8) void {
        self.active_reasoning_effort = effort;
    }

    pub fn setReasoningMaxTokens(self: *Client, max_tokens: ?u32) void {
        self.active_reasoning_max_tokens = max_tokens;
    }

    pub fn setThinkingBudget(self: *Client, budget: ?u32) void {
        self.active_thinking_budget = budget;
    }

    pub fn resolveActiveProtocol(self: *const Client) provider.WireProtocol {
        if (self.protocol_mode != .auto) return self.protocol_mode;
        if (self.cached_protocol) |cached| return cached;
        if (self.profile.protocol != .auto) return self.profile.protocol;
        return .responses;
    }

    pub fn checkProtocolFallback(
        self: *Client,
        active_protocol: *provider.WireProtocol,
        profile: provider.ProviderProfile,
        req_http_code: u32,
        raw_resp: []const u8,
        has_tools: bool,
    ) bool {
        if (self.protocol_mode != .auto or profile.protocol != .auto) return false;

        if (req_http_code == 400 and (std.mem.indexOf(u8, raw_resp, "is a decisions model") != null or
            std.mem.indexOf(u8, raw_resp, "decisions endpoint") != null))
        {
            active_protocol.* = .decisions;
            self.cached_protocol = .decisions;
            return true;
        }

        if (active_protocol.* == .chat_completions and req_http_code == 400) {
            if (std.mem.indexOf(u8, raw_resp, "responses") != null or
                std.mem.indexOf(u8, raw_resp, "unsupported_model") != null or
                (std.mem.indexOf(u8, raw_resp, "reasoning") != null and has_tools))
            {
                active_protocol.* = .responses;
                self.cached_protocol = .responses;
                return true;
            }
        }
        const responses_rejected = req_http_code == 400 and (std.mem.indexOf(u8, raw_resp, "not found") != null or
            std.mem.indexOf(u8, raw_resp, "json_parse_error") != null or
            std.mem.indexOf(u8, raw_resp, "ResponseInput") != null);
        if (active_protocol.* == .responses and (req_http_code == 404 or responses_rejected)) {
            active_protocol.* = .chat_completions;
            self.cached_protocol = .chat_completions;
            return true;
        }

        return false;
    }

    /// Map a reasoning effort tier to an Anthropic extended-thinking token budget.
    // PSEUDOCODE:
    // 1. Return null for null, "none", or "minimal" (Anthropic requires budget >= 1024).
    // 2. Map low/medium/high/xhigh/max to 1024/2048/4096/8192/16384.
    pub fn effortToAnthropicBudget(effort: ?[]const u8) ?u32 {
        const eff = effort orelse return null;
        if (std.mem.eql(u8, eff, "low")) return 1024;
        if (std.mem.eql(u8, eff, "medium")) return 2048;
        if (std.mem.eql(u8, eff, "high")) return 4096;
        if (std.mem.eql(u8, eff, "xhigh")) return 8192;
        if (std.mem.eql(u8, eff, "max")) return 16384;
        return null;
    }

    /// Pure helper mapping reasoning effort / thinking budget to base stream idle timeout (seconds).
    pub fn idleTimeoutForReasoning(effort: ?[]const u8, budget: ?u32) u32 {
        // PSEUDOCODE:
        // 1. Keep floor at >=90s so normal proxy/free-tier TTFT (35-60s) is never self-aborted.
        // 2. Give higher reasoning tiers additional silent-thinking headroom (120-180s).
        if (effort) |eff| {
            if (std.mem.eql(u8, eff, "max")) return 180;
            if (std.mem.eql(u8, eff, "xhigh")) return 150;
            if (std.mem.eql(u8, eff, "high")) return 120;
            if (std.mem.eql(u8, eff, "medium")) return 90;
            if (std.mem.eql(u8, eff, "low") or std.mem.eql(u8, eff, "minimal") or std.mem.eql(u8, eff, "none")) return 90;
        }
        if (budget) |b| {
            if (b >= 8192) return 180;
            if (b >= 4096) return 120;
            return 90;
        }
        return 90;
    }

    /// Compute effective stream idle timeout (seconds), scaling with request body size
    /// to accommodate long-context prefill while respecting env overrides.
    pub fn effectiveIdleTimeoutForBody(self: *const Client, body_len: usize) u32 {
        // PSEUDOCODE:
        // 1. Return 0 if watchdog explicitly disabled via MINI_STREAM_WATCHDOG_ENABLED.
        // 2. Honour explicit MINI_STREAM_IDLE_TIMEOUT override verbatim.
        // 3. Otherwise add +30s per 200KB of body (capped at +180s) to base tier timeout.
        if (utils.getEnvSlice("MINI_STREAM_WATCHDOG_ENABLED")) |s| {
            const v = std.mem.trim(u8, s, " \t");
            if (std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false") or std.mem.eql(u8, v, "off")) return 0;
        }
        if (utils.getEnvSlice("MINI_STREAM_IDLE_TIMEOUT")) |s| {
            return std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t"), 10) catch 0;
        }
        const base = idleTimeoutForReasoning(self.active_reasoning_effort, self.active_thinking_budget);
        const extra_u64 = (body_len / (200 * 1024)) * 30;
        const extra: u32 = @intCast(@min(@as(u64, 180), extra_u64));
        return base + extra;
    }

    pub fn effectiveIdleTimeout(self: *const Client) u32 {
        return self.effectiveIdleTimeoutForBody(0);
    }

    fn effectiveStreamTotalTimeout(self: *const Client) u32 {
        _ = self;
        // PSEUDOCODE:
        // 1. Allow env override via MINI_STREAM_TOTAL_TIMEOUT when > 0.
        // 2. Default to 600s (10 min) backstop so live reasoning generations
        //    are not cut at 120s while idle_timeout_secs catches true hangs (#42).
        if (utils.getEnvSlice("MINI_STREAM_TOTAL_TIMEOUT")) |s| {
            const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, s, " \t"), 10) catch 0;
            if (parsed > 0) return parsed;
        }
        return 600;
    }

    fn buildActiveRequestBody(
        self: *Client,
        active_protocol: provider.WireProtocol,
        profile: provider.ProviderProfile,
        system_prompt: []const u8,
        msgs: []const proto.Message,
        tools: []const proto.ToolDefinition,
    ) ![]const u8 {
        return switch (active_protocol) {
            .decisions => protocols.decisions.buildRequestBody(self.alloc, self.model, system_prompt, msgs),
            .responses => protocols.responses.buildRequestBody(
                self.alloc,
                profile,
                self.model,
                self.max_tokens,
                self.disable_reasoning_effort,
                self.active_reasoning_effort,
                self.active_reasoning_max_tokens,
                system_prompt,
                msgs,
                tools,
            ),
            .messages => blk: {
                // PSEUDOCODE:
                // 1. Respect disable_reasoning_effort and effort="none" by omitting thinking budget.
                // 2. Otherwise prefer explicit thinking_budget -> reasoning_max_tokens -> derived effort budget.
                const effort_is_none = if (self.active_reasoning_effort) |e| std.mem.eql(u8, e, "none") else false;
                const effective_budget: ?u32 = if (self.disable_reasoning_effort or effort_is_none)
                    null
                else
                    self.active_thinking_budget orelse
                        self.active_reasoning_max_tokens orelse
                        effortToAnthropicBudget(self.active_reasoning_effort);
                break :blk protocols.messages.buildRequestBody(
                    self.alloc,
                    self.model,
                    self.max_tokens,
                    effective_budget,
                    system_prompt,
                    msgs,
                    tools,
                );
            },
            .chat_completions, .auto => protocols.chat_completions.buildRequestBody(
                self.alloc,
                profile,
                self.model,
                self.max_tokens,
                self.use_completion_tokens,
                self.disable_reasoning_effort,
                self.active_reasoning_effort,
                self.active_reasoning_max_tokens,
                self.disable_stream_options,
                system_prompt,
                msgs,
                tools,
            ),
        };
    }

    const StreamDispatcher = struct {
        ctx: *StreamCtx,
        protocol: provider.WireProtocol,
        model: []const u8,

        fn onChunk(chunk: []const u8, userdata: *anyopaque) void {
            const self: *StreamDispatcher = @ptrCast(@alignCast(userdata));
            const ctx = self.ctx;
            ctx.recordRawChunk(chunk);

            for (chunk) |c| {
                if (c == '\n') {
                    self.dispatchLine(ctx.line_buf.items) catch {};
                    ctx.line_buf.clearRetainingCapacity();
                } else {
                    ctx.line_buf.append(ctx.alloc, c) catch {};
                }
            }
        }

        fn dispatchLine(self: *StreamDispatcher, line: []const u8) !void {
            switch (self.protocol) {
                .chat_completions, .auto => try protocols.chat_completions.processLine(self.ctx, line),
                .responses => try protocols.responses.processLine(self.ctx, line),
                .messages => try protocols.messages.processLine(self.ctx, line),
                .decisions => try protocols.decisions.processLine(self.ctx, line, self.model),
            }
        }
    };

    pub fn loadAdapters(self: *const Client) !struct { adapters: []*JsProviderAdapter, active: ?*JsProviderAdapter } {
        if (self.provider_js_list.len == 0) return .{ .adapters = &.{}, .active = null };
        const alloc = self.alloc;
        var list = std.ArrayListUnmanaged(*JsProviderAdapter).empty;
        errdefer {
            for (list.items) |a| a.deinit();
            list.deinit(alloc);
        }
        const profile_base = self.profile;
        var profile_json_buf: [512]u8 = undefined;
        const profile_json = providerProfileToJson(&profile_json_buf, profile_base);
        for (self.provider_js_list) |source| {
            const adapter = JsProviderAdapter.initFromSourceWithProfile(alloc, source, profile_base) catch |err| {
                main.stderrPrint("[js_provider] Failed to load adapter: {s}\n", .{@errorName(err)});
                continue;
            };
            try list.append(alloc, adapter);
        }
        if (list.items.len == 0) {
            return .{ .adapters = &.{}, .active = null };
        }
        const adapters_slice = try list.toOwnedSlice(alloc);
        errdefer alloc.free(adapters_slice);
        var active: ?*JsProviderAdapter = null;
        for (adapters_slice) |adapter| {
            if (adapter.select(alloc, self.model, self.url, profile_json)) {
                active = adapter;
                break;
            }
        }
        return .{ .adapters = adapters_slice, .active = active };
    }

    pub fn transformBody(self: *const Client, adapter: ?*JsProviderAdapter, body: []const u8) ![]const u8 {
        return if (adapter) |a| try a.transformRequest(self.alloc, body) else try self.alloc.dupe(u8, body);
    }

    pub fn sendMessage(
        self: *Client,
        system_prompt: []const u8,
        msgs: []const proto.Message,
        tools: []const proto.ToolDefinition,
        text_cb: ?*const fn ([]const u8) void,
        think_cb: ?*const fn ([]const u8) void,
    ) !proto.Response {
        const adapters_result = try self.loadAdapters();
        defer {
            for (adapters_result.adapters) |a| a.deinit();
            self.alloc.free(adapters_result.adapters);
        }
        const adapter = adapters_result.active;
        const profile = if (adapter) |a| a.profile else self.profile;
        var active_protocol = self.resolveActiveProtocol();

        var retry_count: u32 = 0;
        while (retry_count < 4) : (retry_count += 1) {
            const native_body = try self.buildActiveRequestBody(active_protocol, profile, system_prompt, msgs, tools);
            defer self.alloc.free(native_body);
            const body = try self.transformBody(adapter, native_body);
            defer self.alloc.free(body);

            var ctx = StreamCtx.init(self.alloc);
            ctx.adapter = adapter;
            ctx.text_cb = text_cb;
            ctx.think_cb = think_cb;
            ctx.filter = .{ .tags = profile.thinking_tags };
            defer ctx.deinit();

            var endpoint_buf: [512]u8 = undefined;
            const full_url = formatEndpointUrl(self.url, active_protocol, &endpoint_buf);

            var auth_buf: [512]u8 = undefined;
            const auth_hdr = formatAuthHeader(self.api_header, self.api_key, active_protocol, &auth_buf);

            var dispatcher = StreamDispatcher{
                .ctx = &ctx,
                .protocol = active_protocol,
                .model = self.model,
            };

            var idle_aborted = false;
            var deadline_exceeded = false;
            var stream_http_code: u32 = 0;
            const total_timeout_secs = self.effectiveStreamTotalTimeout();
            const idle_timeout_secs = self.effectiveIdleTimeoutForBody(body.len);
            const req_http_code = blk: {
                if (active_protocol == .messages) {
                    const headers = [_][]const u8{ auth_hdr, "anthropic-version: " ++ protocols.messages.ANTHROPIC_VERSION, "Content-Type: application/json" };
                    break :blk http_lib.postStream(self.alloc, main.g_io, .{
                        .url = full_url,
                        .headers = &headers,
                        .body = body,
                        .timeout_secs = total_timeout_secs,
                        .idle_timeout_secs = idle_timeout_secs,
                        .out_idle_aborted = &idle_aborted,
                        .out_deadline_exceeded = &deadline_exceeded,
                        .out_http_code = &stream_http_code,
                    }, StreamDispatcher.onChunk, &dispatcher) catch |e| switch (e) {
                        error.StreamIdleTimeout, error.StreamDeadlineExceeded => stream_http_code,
                        else => return e,
                    };
                } else {
                    const headers = [_][]const u8{ auth_hdr, "Content-Type: application/json" };
                    break :blk http_lib.postStream(self.alloc, main.g_io, .{
                        .url = full_url,
                        .headers = &headers,
                        .body = body,
                        .timeout_secs = total_timeout_secs,
                        .idle_timeout_secs = idle_timeout_secs,
                        .out_idle_aborted = &idle_aborted,
                        .out_deadline_exceeded = &deadline_exceeded,
                        .out_http_code = &stream_http_code,
                    }, StreamDispatcher.onChunk, &dispatcher) catch |e| switch (e) {
                        error.StreamIdleTimeout, error.StreamDeadlineExceeded => stream_http_code,
                        else => return e,
                    };
                }
            };

            if (ctx.line_buf.items.len > 0) {
                dispatcher.dispatchLine(ctx.line_buf.items) catch {};
                ctx.line_buf.clearRetainingCapacity();
            }

            const raw_resp = if (ctx.raw_accum_init) ctx.raw_accum.items else "";

            if (self.checkProtocolFallback(&active_protocol, profile, req_http_code, raw_resp, tools.len > 0)) {
                continue;
            }

            ctx.response.http_code = req_http_code;
            // Only keep the full wire request_body on failures/timeouts or when MINI_ACT_LOG_WIRE=1
            // to avoid duplicating ~600KB+ prompt payloads in RAM and act_*.json on healthy HTTP 200 acts.
            const log_wire = if (utils.getEnvSlice("MINI_ACT_LOG_WIRE")) |v|
                std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true")
            else
                false;
            if (req_http_code >= 400 or idle_aborted or deadline_exceeded or log_wire) {
                ctx.response.request_body = try self.alloc.dupe(u8, body);
            }
            ctx.response.stream_deadline_exceeded = deadline_exceeded;
            if (idle_aborted or deadline_exceeded) {
                ctx.response.stop_reason = .stream_aborted;
                ctx.response.generation_stop = .stream_aborted;
            } else if (req_http_code < 400 and ctx.response.stop_reason == .unknown) {
                ctx.response.stop_reason = if (ctx.terminal_event_received) .end_turn else .missing_terminal_event;
                ctx.response.generation_stop = proto.toGenerationStop(ctx.response.stop_reason, req_http_code);
            }

            if (ctx.takeRawDebugSnippet()) |snippet| {
                if (idle_aborted or deadline_exceeded) {
                    const header = if (deadline_exceeded)
                        try std.fmt.allocPrint(self.alloc, "[stream_aborted: wall-clock deadline {d}s, body {d}B]\n", .{ total_timeout_secs, body.len })
                    else
                        try std.fmt.allocPrint(self.alloc, "[stream_aborted: idle timeout {d}s, body {d}B]\n", .{ idle_timeout_secs, body.len });
                    defer self.alloc.free(header);
                    const combined = std.mem.concat(self.alloc, u8, &.{ header, snippet }) catch null;
                    if (combined) |c| {
                        self.alloc.free(snippet);
                        ctx.response.raw_debug_info = c;
                    } else {
                        ctx.response.raw_debug_info = snippet;
                    }
                } else {
                    ctx.response.raw_debug_info = snippet;
                }
            } else if (idle_aborted or deadline_exceeded) {
                ctx.response.raw_debug_info = if (deadline_exceeded)
                    std.fmt.allocPrint(self.alloc, "[stream_aborted: wall-clock deadline {d}s, body {d}B]\n", .{ total_timeout_secs, body.len }) catch null
                else
                    std.fmt.allocPrint(self.alloc, "[stream_aborted: idle timeout {d}s, body {d}B]\n", .{ idle_timeout_secs, body.len }) catch null;
            }

            // Transfer ownership of response to caller
            const res = ctx.response;
            ctx.response = proto.Response.init(self.alloc);
            return res;
        }

        return error.MaxRetriesExceeded;
    }
};

test "adaptive idleTimeoutForReasoning handles effort tiers and budget boundary" {
    try std.testing.expectEqual(@as(u32, 180), Client.idleTimeoutForReasoning("max", 4096));
    try std.testing.expectEqual(@as(u32, 150), Client.idleTimeoutForReasoning("xhigh", 4096));
    try std.testing.expectEqual(@as(u32, 120), Client.idleTimeoutForReasoning("high", 4096));
    try std.testing.expectEqual(@as(u32, 90), Client.idleTimeoutForReasoning("medium", 2048));
    try std.testing.expectEqual(@as(u32, 90), Client.idleTimeoutForReasoning("low", 1024));
    try std.testing.expectEqual(@as(u32, 120), Client.idleTimeoutForReasoning(null, 4096));
    try std.testing.expectEqual(@as(u32, 180), Client.idleTimeoutForReasoning(null, 8192));
    try std.testing.expectEqual(@as(u32, 90), Client.idleTimeoutForReasoning(null, 1024));
    try std.testing.expectEqual(@as(u32, 90), Client.idleTimeoutForReasoning(null, null));
}

test "adaptive effectiveIdleTimeoutForBody scales with body size up to +180s cap" {
    var c = Client.init(std.testing.allocator, "https://example.com/v1", "", "Authorization", "m", 4096, .responses);
    c.setReasoningEffort("low");
    try std.testing.expectEqual(@as(u32, 90), c.effectiveIdleTimeoutForBody(0));
    try std.testing.expectEqual(@as(u32, 150), c.effectiveIdleTimeoutForBody(400 * 1024));
    try std.testing.expectEqual(@as(u32, 270), c.effectiveIdleTimeoutForBody(2 * 1024 * 1024));
}
