//! chat_completions.zig — OpenAI Chat Completions API wire protocol adapter.
//!
//! Handles request serialization and streaming SSE chunk parsing for
//! endpoints conforming to POST /v1/chat/completions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../../core/protocol.zig");
const json = @import("../../core/json.zig");
const utils = @import("../../core/utils.zig");
const provider = @import("../provider.zig");
const capabilities = @import("../capabilities.zig");
const mod = @import("mod.zig");
const StreamCtx = mod.StreamCtx;
const TerminalEventKind = mod.TerminalEventKind;

pub const endpoint_path = "/chat/completions";

const ChatChoiceDeltaToolCallFunction = struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null };
const ChatChoiceDeltaToolCall = struct { index: ?u32 = null, id: ?[]const u8 = null, type: ?[]const u8 = null, function: ?ChatChoiceDeltaToolCallFunction = null };
const ChatChoiceDeltaDetail = struct { reasoning_content: ?[]const u8 = null, reasoning: ?[]const u8 = null };
const ChatChoiceDelta = struct {
    content: ?[]const u8 = null,
    reasoning_content: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    detail: ?ChatChoiceDeltaDetail = null,
    details: ?ChatChoiceDeltaDetail = null,
    tool_calls: ?[]ChatChoiceDeltaToolCall = null,
};
const ChatChoice = struct { index: ?u32 = null, delta: ?ChatChoiceDelta = null, finish_reason: ?[]const u8 = null };
const ChatUsagePromptDetails = struct { cached_tokens: ?u64 = null };
const ChatUsageCompletionDetails = struct { reasoning_tokens: ?u64 = null };
const ChatUsageJson = struct {
    prompt_tokens: ?u64 = null,
    completion_tokens: ?u64 = null,
    total_tokens: ?u64 = null,
    prompt_tokens_details: ?ChatUsagePromptDetails = null,
    completion_tokens_details: ?ChatUsageCompletionDetails = null,
    prompt_cache_hit_tokens: ?u64 = null,
};
const ChatChunk = struct {
    choices: ?[]ChatChoice = null,
    usage: ?ChatUsageJson = null,
};

// PSEUDOCODE:
// 1. Return empty if disabled or unsupported by provider profile.
// 2. Prefer explicit reasoning_effort first (return empty on "none") so max_tokens
//    never silently overrides a configured effort tier.
// 3. Otherwise emit nested reasoning.max_tokens only for .nested_reasoning_object
//    profiles (top_level_effort providers reject nested reasoning objects).
pub fn resolveReasoningEffortStr(
    profile: provider.ProviderProfile,
    disable_reasoning_effort: bool,
    reasoning_effort: ?[]const u8,
    reasoning_max_tokens: ?u32,
    max_tokens: u32,
    buf: *[64]u8,
) []const u8 {
    if (disable_reasoning_effort or profile.reasoning_param == .unsupported) return "";
    if (reasoning_effort) |effort| {
        if (std.mem.eql(u8, effort, "none")) return "";
        return switch (profile.reasoning_param) {
            .top_level_effort => std.fmt.bufPrint(buf, "\"reasoning_effort\":\"{s}\",", .{effort}) catch "",
            .nested_reasoning_object => std.fmt.bufPrint(buf, "\"reasoning\":{{\"effort\":\"{s}\"}},", .{effort}) catch "",
            .unsupported => "",
        };
    }
    if (reasoning_max_tokens) |rmt| {
        const guarded_rmt = @min(rmt, max_tokens);
        return switch (profile.reasoning_param) {
            .nested_reasoning_object => std.fmt.bufPrint(buf, "\"reasoning\":{{\"max_tokens\":{d}}},", .{guarded_rmt}) catch "",
            .top_level_effort, .unsupported => "",
        };
    }
    return "";
}

pub fn appendChatTools(w: *utils.BufWriter, alloc: Allocator, tools: []const proto.ToolDefinition) !void {
    if (tools.len == 0) return;
    try w.writeAll(",\"tools\":[");
    for (tools, 0..) |td, ti| {
        if (ti > 0) try w.writeByte(',');
        const escaped_desc = try json.escape(alloc, td.description);
        defer alloc.free(escaped_desc);
        const schema = td.input_schema_json;
        try w.print(
            \\{{"type":"function","function":{{"name":"{s}","description":"{s}","parameters":{s}}}}}
        , .{ td.name, escaped_desc, schema });
    }
    try w.writeAll("],\"tool_choice\":\"auto\"");
}

pub fn appendChatToolResultMessages(w: *utils.BufWriter, alloc: Allocator, msg: proto.Message, first_msg: *bool) !bool {
    // PSEUDOCODE:
    // 1. Scan for tool_result blocks, other non-tool blocks, and images nested in tool results.
    // 2. Emit one role="tool" message per tool_result with its string content.
    // 3. Return true if non-tool blocks or nested tool images remain to be emitted as a user message.
    var has_tool_results = false;
    var has_other_blocks = false;
    var has_tool_images = false;
    for (msg.content) |block| {
        if (block == .tool_result) {
            has_tool_results = true;
            if (block.tool_result.images.len > 0) has_tool_images = true;
        } else {
            has_other_blocks = true;
        }
    }
    if (!has_tool_results) return true;

    for (msg.content) |block| {
        if (block == .tool_result) {
            if (!first_msg.*) try w.writeByte(',');
            first_msg.* = false;
            const tr = block.tool_result;
            const escaped = try json.escape(alloc, tr.content);
            defer alloc.free(escaped);
            try w.print(
                \\{{"role":"tool","tool_call_id":"{s}","content":"{s}"}}
            , .{ tr.tool_use_id, escaped });
        }
    }
    return has_other_blocks or has_tool_images;
}

pub fn appendChatContentBlocks(w: *utils.BufWriter, alloc: Allocator, content: []const proto.ContentBlock) !void {
    try w.writeAll("\"content\":[");
    var first_cb = true;
    for (content) |block| {
        switch (block) {
            .text => |t| {
                if (t.len == 0) continue;
                if (!first_cb) try w.writeByte(',');
                first_cb = false;
                const escaped = try json.escape(alloc, t);
                defer alloc.free(escaped);
                try w.print("{{\"type\":\"text\",\"text\":\"{s}\"}}", .{escaped});
            },
            .image => |img| {
                if (!first_cb) try w.writeByte(',');
                first_cb = false;
                try w.print(
                    \\{{"type":"image_url","image_url":{{"url":"data:{s};base64,{s}"}}}}
                , .{ img.media_type, img.data });
            },
            .tool_result => |tr| {
                for (tr.images) |img| {
                    if (!first_cb) try w.writeByte(',');
                    first_cb = false;
                    try w.print(
                        \\{{"type":"image_url","image_url":{{"url":"data:{s};base64,{s}"}}}}
                    , .{ img.media_type, img.data });
                }
            },
            else => {},
        }
    }
    try w.writeByte(']');
}

pub fn appendChatTextContent(w: *utils.BufWriter, alloc: Allocator, content: []const proto.ContentBlock) !void {
    for (content) |block| {
        if (block == .text) {
            const escaped = try json.escape(alloc, block.text);
            defer alloc.free(escaped);
            return try w.print("\"content\":\"{s}\"", .{escaped});
        }
    }
    return try w.print("\"content\":null", .{});
}

pub fn appendChatToolCalls(w: *utils.BufWriter, alloc: Allocator, content: []const proto.ContentBlock) !void {
    var has_tool_calls = false;
    for (content) |b| if (b == .tool_use) {
        has_tool_calls = true;
        break;
    };
    if (!has_tool_calls) return;

    try w.print(",\"tool_calls\":[", .{});
    var first_tc = true;
    for (content) |block| {
        if (block == .tool_use) {
            const tu = block.tool_use;
            if (!first_tc) try w.writeByte(',');
            first_tc = false;
            const args = if (proto.isValidJsonObject(tu.input_json)) tu.input_json else "{}";
            const escaped_args = try json.escape(alloc, args);
            defer alloc.free(escaped_args);
            try w.print(
                \\{{"type":"function","id":"{s}","function":{{"name":"{s}","arguments":"{s}"}}}}
            , .{ tu.id, tu.name, escaped_args });
        }
    }
    try w.writeByte(']');
}

pub fn appendChatMessage(
    w: *utils.BufWriter,
    alloc: Allocator,
    profile: provider.ProviderProfile,
    msg: proto.Message,
    first_msg: *bool,
) !void {
    const has_remaining = try appendChatToolResultMessages(w, alloc, msg, first_msg);
    if (!has_remaining) return;

    if (!first_msg.*) try w.writeByte(',');
    first_msg.* = false;
    try w.print("{{\"role\":\"{s}\",", .{msg.role.toJson()});

    var has_images = false;
    var reasoning_text: ?[]const u8 = null;
    for (msg.content) |b| {
        if (b == .image or (b == .tool_result and b.tool_result.images.len > 0)) has_images = true else if (b == .thinking) reasoning_text = b.thinking.thinking;
    }

    if (has_images) {
        try appendChatContentBlocks(w, alloc, msg.content);
    } else {
        try appendChatTextContent(w, alloc, msg.content);
    }

    if (msg.role == .assistant and reasoning_text != null) {
        if (profile.echo_policy == .echo_required or profile.echo_policy == .echo_optional) {
            const escaped_rt = try json.escape(alloc, reasoning_text.?);
            defer alloc.free(escaped_rt);
            try w.print(",\"reasoning_content\":\"{s}\"", .{escaped_rt});
        }
    }

    try appendChatToolCalls(w, alloc, msg.content);
    try w.writeByte('}');
}

pub fn buildRequestBody(
    alloc: Allocator,
    profile: provider.ProviderProfile,
    model: []const u8,
    max_tokens: u32,
    use_completion_tokens: bool,
    disable_reasoning_effort: bool,
    reasoning_effort: ?[]const u8,
    reasoning_max_tokens: ?u32,
    disable_stream_options: bool,
    system_prompt: []const u8,
    msgs: []const proto.Message,
    tools: []const proto.ToolDefinition,
) ![]u8 {
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    const w = &buf;

    var reasoning_buf: [64]u8 = undefined;
    const norm_effort = capabilities.normalizeEffortForModel(model, reasoning_effort);
    const reasoning_effort_str = resolveReasoningEffortStr(profile, disable_reasoning_effort, norm_effort, reasoning_max_tokens, max_tokens, &reasoning_buf);
    const effective_stream_opts = !disable_stream_options and profile.supports_stream_options;
    const stream_opts_str = if (effective_stream_opts) ",\"stream_options\":{\"include_usage\":true}" else "";

    const tok_field = if (use_completion_tokens or profile.use_completion_tokens) "max_completion_tokens" else "max_tokens";
    try w.print("{{\"model\":\"{s}\",\"{s}\":{d},{s}\"stream\":true{s}", .{
        model, tok_field, max_tokens, reasoning_effort_str, stream_opts_str,
    });

    try appendChatTools(w, alloc, tools);
    try w.writeAll(",\"messages\":[");

    if (system_prompt.len > 0) {
        const escaped_sys = try json.escape(alloc, system_prompt);
        defer alloc.free(escaped_sys);
        try w.print("{{\"role\":\"system\",\"content\":\"{s}\"}}", .{escaped_sys});
        if (msgs.len > 0) try w.writeByte(',');
    }

    var first_msg = true;
    for (msgs) |msg| {
        try appendChatMessage(w, alloc, profile, msg, &first_msg);
    }

    try w.writeByte(']');
    try w.writeByte('}');
    return buf.toOwnedSlice();
}

pub fn applyFinishReason(ctx: *StreamCtx, reason: []const u8) void {
    ctx.finish_reason_received = true;
    ctx.terminal_event_received = true;
    ctx.terminal_event_kind = .finish_reason;
    if (std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "function")) {
        ctx.response.stop_reason = .tool_use;
        ctx.response.generation_stop = .tool_call;
    } else if (std.mem.eql(u8, reason, "stop")) {
        ctx.response.stop_reason = .end_turn;
        ctx.response.generation_stop = .natural_end;
    } else if (std.mem.eql(u8, reason, "length")) {
        ctx.response.stop_reason = .max_tokens;
        ctx.response.generation_stop = .max_tokens;
    } else if (std.mem.eql(u8, reason, "content_filter")) {
        ctx.response.stop_reason = .content_filter;
        ctx.response.generation_stop = .content_filter;
    }
}

pub fn processLine(ctx: *StreamCtx, line: []const u8) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;

    if (!std.mem.startsWith(u8, trimmed, "data: ")) return;
    const data = trimmed["data: ".len..];

    if (std.mem.eql(u8, data, "[DONE]")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .done_marker;
        try ctx.finalizeToolCalls();
        return;
    }

    const parsed = std.json.parseFromSlice(ChatChunk, ctx.alloc, data, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();

    if (parsed.value.choices) |choices| {
        for (choices) |choice| {
            if (choice.delta) |delta| {
                const detail_reasoning = if (delta.detail) |d| (d.reasoning_content orelse d.reasoning) else if (delta.details) |d| (d.reasoning_content orelse d.reasoning) else null;
                const reasoning = delta.reasoning_content orelse delta.reasoning orelse detail_reasoning;
                if (reasoning) |r| {
                    if (r.len > 0) try ctx.emitNormalized(r, true);
                }
                if (delta.content) |content| {
                    if (content.len > 0) try ctx.feedText(content);
                }
                if (delta.tool_calls) |tool_calls| {
                    for (tool_calls) |tc_obj| {
                        const fname = if (tc_obj.function) |f| f.name else null;
                        const fargs = if (tc_obj.function) |f| f.arguments else null;
                        try ctx.mergeToolCallDelta(tc_obj.index, tc_obj.id, fname, fargs);
                    }
                }
            }
            if (choice.finish_reason) |reason| {
                applyFinishReason(ctx, reason);
            }
        }
    }

    if (parsed.value.usage) |u| {
        const cached = if (u.prompt_tokens_details) |ptd| (ptd.cached_tokens orelse 0) else (u.prompt_cache_hit_tokens orelse 0);
        const reasoning_tok = if (u.completion_tokens_details) |ctd| (ctd.reasoning_tokens orelse 0) else 0;
        ctx.response.usage = .{
            .prompt_tokens = u.prompt_tokens orelse 0,
            .completion_tokens = u.completion_tokens orelse 0,
            .total_tokens = u.total_tokens orelse 0,
            .cached_tokens = cached,
            .reasoning_tokens = reasoning_tok,
        };
    }
}
