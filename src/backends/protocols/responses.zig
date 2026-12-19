//! responses.zig — OpenAI Responses API wire protocol adapter.
//!
//! Handles request serialization and streaming SSE chunk parsing for
//! endpoints conforming to POST /v1/responses.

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

pub const endpoint_path = "/responses";

// PSEUDOCODE:
// 1. Omit reasoning if disabled or unsupported by provider profile.
// 2. Prefer explicit reasoning_effort first (omit on "none") so max_tokens metadata
//    never silently overrides a user-configured effort tier.
// 3. Fall back to reasoning_max_tokens if set (clamped <= max_tokens).
// 4. Omit "reasoning" when both effort and max_tokens are unset.
pub fn appendResponsesReasoning(
    w: *utils.BufWriter,
    disable_reasoning_effort: bool,
    reasoning_effort: ?[]const u8,
    reasoning_max_tokens: ?u32,
    max_tokens: u32,
    profile: provider.ProviderProfile,
) !void {
    if (disable_reasoning_effort or profile.reasoning_param == .unsupported) return;
    if (reasoning_effort) |effort| {
        if (!std.mem.eql(u8, effort, "none")) {
            try w.print(",\"reasoning\":{{\"effort\":\"{s}\"}}", .{effort});
        }
    } else if (reasoning_max_tokens) |rmt| {
        const guarded_rmt = @min(rmt, max_tokens);
        try w.print(",\"reasoning\":{{\"max_tokens\":{d}}}", .{guarded_rmt});
    }
}

pub fn appendResponsesTools(w: *utils.BufWriter, alloc: Allocator, tools: []const proto.ToolDefinition) !void {
    if (tools.len == 0) return;
    try w.writeAll(",\"tools\":[");
    for (tools, 0..) |td, ti| {
        if (ti > 0) try w.writeByte(',');
        const escaped_desc = try json.escape(alloc, td.description);
        defer alloc.free(escaped_desc);
        const schema = td.input_schema_json;
        try w.print(
            \\{{"type":"function","name":"{s}","description":"{s}","parameters":{s}}}
        , .{ td.name, escaped_desc, schema });
    }
    try w.writeAll("]");
}

pub fn appendResponsesContentBlock(
    w: *utils.BufWriter,
    alloc: Allocator,
    role: proto.Role,
    block: proto.ContentBlock,
    first_item: *bool,
) !void {
    switch (block) {
        .text => |t| {
            if (t.len == 0) return;
            if (!first_item.*) try w.writeByte(',');
            first_item.* = false;
            const escaped = try json.escape(alloc, t);
            defer alloc.free(escaped);
            try w.print("{{\"role\":\"{s}\",\"content\":\"{s}\"}}", .{ role.toJson(), escaped });
        },
        .tool_use => |tu| {
            if (!first_item.*) try w.writeByte(',');
            first_item.* = false;
            const args = if (proto.isValidJsonObject(tu.input_json)) tu.input_json else "{}";
            const escaped_args = try json.escape(alloc, args);
            defer alloc.free(escaped_args);
            try w.print(
                \\{{"type":"function_call","call_id":"{s}","name":"{s}","arguments":"{s}"}}
            , .{ tu.id, tu.name, escaped_args });
        },
        .tool_result => |tr| {
            // PSEUDOCODE:
            // 1. Always emit standard string output for function_call_output so OpenAI-compatible
            //    Responses gateways do not stringify array outputs into raw base64 text tokens.
            // 2. Any tr.images are emitted immediately afterward by appendResponsesImageMessage
            //    inside a `{"type":"message","role":"user","content":[{"type":"input_image",...}]}` item.
            if (!first_item.*) try w.writeByte(',');
            first_item.* = false;
            const escaped = try json.escape(alloc, tr.content);
            defer alloc.free(escaped);
            try w.print(
                \\{{"type":"function_call_output","call_id":"{s}","output":"{s}"}}
            , .{ tr.tool_use_id, escaped });
        },
        // Handled by appendResponsesImageMessage: an `input_image` is only valid
        // as a content part of a message item, never as a top-level input item.
        .image => {},
        .thinking => {},
    }
}

/// Emits all image blocks of a message (both top-level `.image` blocks and
/// `.tool_result.images`) as one `message` item whose content is an array of
/// `input_image` parts.
///
/// The Responses API rejects a bare top-level `input_image` item with HTTP 400
/// (invalid_union: "expected string, received array"), because a top-level input
/// item must be a message, reasoning, or function_call/output. Images must be
/// nested inside a message's `content` array.
pub fn appendResponsesImageMessage(
    w: *utils.BufWriter,
    role: proto.Role,
    content: []const proto.ContentBlock,
    first_item: *bool,
) !void {
    var image_count: usize = 0;
    for (content) |block| {
        switch (block) {
            .image => image_count += 1,
            .tool_result => |tr| image_count += tr.images.len,
            else => {},
        }
    }
    if (image_count == 0) return;

    if (!first_item.*) try w.writeByte(',');
    first_item.* = false;
    try w.print("{{\"type\":\"message\",\"role\":\"{s}\",\"content\":[", .{role.toJson()});
    var first_part = true;
    for (content) |block| {
        switch (block) {
            .image => |img| {
                if (!first_part) try w.writeByte(',');
                first_part = false;
                try w.print(
                    \\{{"type":"input_image","image_url":"data:{s};base64,{s}"}}
                , .{ img.media_type, img.data });
            },
            .tool_result => |tr| {
                for (tr.images) |img| {
                    if (!first_part) try w.writeByte(',');
                    first_part = false;
                    try w.print(
                        \\{{"type":"input_image","image_url":"data:{s};base64,{s}"}}
                    , .{ img.media_type, img.data });
                }
            },
            else => {},
        }
    }
    try w.writeAll("]}");
}

pub fn appendResponsesInput(w: *utils.BufWriter, alloc: Allocator, msgs: []const proto.Message) !void {
    try w.writeAll(",\"input\":[");
    var first_item = true;
    for (msgs) |msg| {
        for (msg.content) |block| {
            try appendResponsesContentBlock(w, alloc, msg.role, block, &first_item);
        }
        try appendResponsesImageMessage(w, msg.role, msg.content, &first_item);
    }
    try w.writeAll("]}");
}

pub fn buildRequestBody(
    alloc: Allocator,
    profile: provider.ProviderProfile,
    model: []const u8,
    max_tokens: u32,
    disable_reasoning_effort: bool,
    reasoning_effort: ?[]const u8,
    reasoning_max_tokens: ?u32,
    system_prompt: []const u8,
    msgs: []const proto.Message,
    tools: []const proto.ToolDefinition,
) ![]u8 {
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    const w = &buf;

    try w.print("{{\"model\":\"{s}\",\"stream\":true", .{model});
    if (max_tokens > 0) {
        try w.print(",\"max_output_tokens\":{d}", .{max_tokens});
    }
    const norm_effort: ?[]const u8 = capabilities.normalizeEffortForModel(model, reasoning_effort);
    try appendResponsesReasoning(w, disable_reasoning_effort, norm_effort, reasoning_max_tokens, max_tokens, profile);

    if (system_prompt.len > 0) {
        const escaped_sys = try json.escape(alloc, system_prompt);
        defer alloc.free(escaped_sys);
        try w.print(",\"instructions\":\"{s}\"", .{escaped_sys});
    }

    try appendResponsesTools(w, alloc, tools);
    try appendResponsesInput(w, alloc, msgs);
    return buf.toOwnedSlice();
}

fn parseResponsesUsage(ctx: *StreamCtx, data: []const u8) void {
    // The Responses API reports usage on the terminal event, nested either
    // directly on the payload or under a "response" object. Unlike
    // chat_completions there is no separate final chunk, so if this is not
    // parsed here the whole token count for the act is lost.
    const usage_scope = json.findObject(data, "response") orelse data;
    if (json.findObject(usage_scope, "usage")) |u| {
        const in_tok = json.findInt(u, "input_tokens", u64) orelse 0;
        const out_tok = json.findInt(u, "output_tokens", u64) orelse 0;
        const total_tok = json.findInt(u, "total_tokens", u64) orelse 0;
        const cached_tok = if (json.findObject(u, "input_tokens_details")) |d|
            (json.findInt(d, "cached_tokens", u64) orelse 0)
        else
            0;
        const reasoning_tok = if (json.findObject(u, "output_tokens_details")) |d|
            (json.findInt(d, "reasoning_tokens", u64) orelse 0)
        else
            0;
        ctx.response.usage = .{
            .prompt_tokens = in_tok,
            .completion_tokens = out_tok,
            .total_tokens = total_tok,
            .cached_tokens = cached_tok,
            .reasoning_tokens = reasoning_tok,
        };
    }
}

pub fn processLine(ctx: *StreamCtx, line: []const u8) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) {
        ctx.event_type_len = 0;
        return;
    }

    if (std.mem.startsWith(u8, trimmed, "event: ")) {
        const ev = trimmed["event: ".len..];
        const n = @min(ev.len, ctx.event_type.len);
        @memcpy(ctx.event_type[0..n], ev[0..n]);
        ctx.event_type_len = n;
        return;
    }

    if (!std.mem.startsWith(u8, trimmed, "data: ")) return;
    const data = trimmed["data: ".len..];

    var ev: []const u8 = ctx.event_type[0..ctx.event_type_len];
    if (json.findString(data, "type")) |t| {
        if (std.mem.startsWith(u8, t, "response.") or std.mem.eql(u8, t, "error")) ev = t;
    }

    if (std.mem.eql(u8, data, "[DONE]") or std.mem.eql(u8, ev, "response.done") or std.mem.eql(u8, ev, "response.completed")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .response_completion;
        ctx.response.stop_reason = .end_turn;
        ctx.response.generation_stop = .natural_end;
        parseResponsesUsage(ctx, data);
        try ctx.finalizeToolCalls();
        return;
    }

    if (std.mem.eql(u8, ev, "response.failed") or std.mem.eql(u8, ev, "error")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .response_completion;
        ctx.response.stop_reason = .provider_error;
        ctx.response.generation_stop = .provider_error;
        const resp_scope = json.findObject(data, "response") orelse data;
        const raw_msg = if (json.findObject(resp_scope, "error")) |err_obj|
            (json.findString(err_obj, "message") orelse json.findString(err_obj, "code"))
        else
            json.findString(data, "message");
        if (raw_msg) |msg| {
            const unescaped = json.unescape(ctx.alloc, msg) catch msg;
            defer if (unescaped.ptr != msg.ptr) ctx.alloc.free(unescaped);
            ctx.setSseError(unescaped);
        }
        parseResponsesUsage(ctx, data);
        try ctx.finalizeToolCalls();
        return;
    }

    if (std.mem.eql(u8, ev, "response.incomplete")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .response_completion;
        const resp_scope = json.findObject(data, "response") orelse data;
        const reason = if (json.findObject(resp_scope, "incomplete_details")) |inc|
            json.findString(inc, "reason")
        else
            null;
        if (reason) |r| {
            if (std.mem.eql(u8, r, "max_output_tokens")) {
                ctx.response.stop_reason = .max_tokens;
                ctx.response.generation_stop = .max_tokens;
            } else if (std.mem.eql(u8, r, "content_filter")) {
                ctx.response.stop_reason = .content_filter;
                ctx.response.generation_stop = .content_filter;
            } else {
                ctx.response.stop_reason = .missing_terminal_event;
                ctx.response.generation_stop = .missing_terminal_event;
            }
        } else {
            ctx.response.stop_reason = .max_tokens;
            ctx.response.generation_stop = .max_tokens;
        }
        parseResponsesUsage(ctx, data);
        try ctx.finalizeToolCalls();
        return;
    }

    if (std.mem.eql(u8, ev, "response.output_text.delta") or std.mem.eql(u8, ev, "response.text.delta")) {
        if (json.findString(data, "delta")) |delta_text| {
            if (delta_text.len > 0) {
                const unescaped = json.unescape(ctx.alloc, delta_text) catch delta_text;
                defer if (unescaped.ptr != delta_text.ptr) ctx.alloc.free(unescaped);
                try ctx.feedText(unescaped);
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "response.reasoning_text.delta") or
        std.mem.eql(u8, ev, "response.reasoning.delta") or
        std.mem.eql(u8, ev, "response.reasoning_summary_text.delta"))
    {
        if (json.findString(data, "delta")) |delta_text| {
            if (delta_text.len > 0) {
                const unescaped = json.unescape(ctx.alloc, delta_text) catch delta_text;
                defer if (unescaped.ptr != delta_text.ptr) ctx.alloc.free(unescaped);
                try ctx.emitNormalized(unescaped, true);
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "response.output_item.added")) {
        if (json.findObject(data, "item")) |item_obj| {
            const item_type = json.findString(item_obj, "type") orelse "";
            if (std.mem.eql(u8, item_type, "function_call") or std.mem.eql(u8, item_type, "tool_call")) {
                const call_id = (try json.findStringOwned(ctx.alloc, item_obj, "call_id")) orelse (try json.findStringOwned(ctx.alloc, item_obj, "id"));
                defer if (call_id) |cid| ctx.alloc.free(cid);
                const item_id = try json.findStringOwned(ctx.alloc, item_obj, "id");
                defer if (item_id) |iid| ctx.alloc.free(iid);
                const name = try json.findStringOwned(ctx.alloc, item_obj, "name");
                defer if (name) |n| ctx.alloc.free(n);
                const args = try json.findStringOwned(ctx.alloc, item_obj, "arguments");
                defer if (args) |a| ctx.alloc.free(a);
                const index = json.findInt(data, "output_index", u32);
                try ctx.mergeToolCallDeltaExtended(index, call_id, item_id, name, args);
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "response.tool_call.delta") or std.mem.eql(u8, ev, "response.function_call_arguments.delta")) {
        const index = json.findInt(data, "output_index", u32) orelse json.findInt(data, "index", u32);
        const call_id = (try json.findStringOwned(ctx.alloc, data, "call_id")) orelse (try json.findStringOwned(ctx.alloc, data, "id"));
        defer if (call_id) |cid| ctx.alloc.free(cid);
        const item_id = try json.findStringOwned(ctx.alloc, data, "item_id");
        defer if (item_id) |iid| ctx.alloc.free(iid);
        const name = try json.findStringOwned(ctx.alloc, data, "name");
        defer if (name) |n| ctx.alloc.free(n);
        const args = (try json.findStringOwned(ctx.alloc, data, "delta")) orelse (try json.findStringOwned(ctx.alloc, data, "arguments"));
        defer if (args) |a| ctx.alloc.free(a);
        try ctx.mergeToolCallDeltaExtended(index, call_id, item_id, name, args);
        return;
    }

    if (std.mem.eql(u8, ev, "response.function_call_arguments.done")) {
        const index = json.findInt(data, "output_index", u32) orelse json.findInt(data, "index", u32);
        const item_id = try json.findStringOwned(ctx.alloc, data, "item_id");
        defer if (item_id) |iid| ctx.alloc.free(iid);
        const name = try json.findStringOwned(ctx.alloc, data, "name");
        defer if (name) |n| ctx.alloc.free(n);
        const args = try json.findStringOwned(ctx.alloc, data, "arguments");
        defer if (args) |a| ctx.alloc.free(a);
        try ctx.setToolCallComplete(index, null, item_id, name, args);
        return;
    }

    if (std.mem.eql(u8, ev, "response.output_item.done")) {
        if (json.findObject(data, "item")) |item_obj| {
            const item_type = json.findString(item_obj, "type") orelse "";
            if (std.mem.eql(u8, item_type, "function_call") or std.mem.eql(u8, item_type, "tool_call")) {
                const call_id = (try json.findStringOwned(ctx.alloc, item_obj, "call_id")) orelse (try json.findStringOwned(ctx.alloc, item_obj, "id"));
                defer if (call_id) |cid| ctx.alloc.free(cid);
                const item_id = try json.findStringOwned(ctx.alloc, item_obj, "id");
                defer if (item_id) |iid| ctx.alloc.free(iid);
                const name = try json.findStringOwned(ctx.alloc, item_obj, "name");
                defer if (name) |n| ctx.alloc.free(n);
                const args = try json.findStringOwned(ctx.alloc, item_obj, "arguments");
                defer if (args) |a| ctx.alloc.free(a);
                const index = json.findInt(data, "output_index", u32);
                try ctx.setToolCallComplete(index, call_id, item_id, name, args);
            }
        }
        return;
    }
}
