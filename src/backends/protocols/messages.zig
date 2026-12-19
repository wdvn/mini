//! messages.zig — Anthropic Messages API wire protocol adapter.
//!
//! Handles request serialization and streaming SSE chunk parsing for
//! endpoints conforming to POST /v1/messages.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../../core/protocol.zig");
const json = @import("../../core/json.zig");
const utils = @import("../../core/utils.zig");
const mod = @import("mod.zig");
const StreamCtx = mod.StreamCtx;
const TerminalEventKind = mod.TerminalEventKind;

pub const endpoint_path = "/messages";
pub const ANTHROPIC_VERSION = "2023-06-01";

pub fn appendClaudeContentBlock(w: *utils.BufWriter, alloc: Allocator, block: proto.ContentBlock) !void {
    switch (block) {
        .text => |t| {
            const e = try json.escape(alloc, t);
            defer alloc.free(e);
            try w.print("{{\"type\":\"text\",\"text\":\"{s}\"}}", .{e});
        },
        .thinking => |th| {
            const t = try json.escape(alloc, th.thinking);
            defer alloc.free(t);
            const s = try json.escape(alloc, th.signature);
            defer alloc.free(s);
            try w.print("{{\"type\":\"thinking\",\"thinking\":\"{s}\",\"signature\":\"{s}\"}}", .{ t, s });
        },
        .tool_use => |tu| {
            const args = if (proto.isValidJsonObject(tu.input_json)) tu.input_json else "{}";
            try w.print("{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":{s}}}", .{ tu.id, tu.name, args });
        },
        .tool_result => |tr| {
            // PSEUDOCODE:
            // 1. If no images, emit string content.
            // 2. If images present, emit array content with optional text + base64 image blocks.
            if (tr.images.len == 0) {
                const e = try json.escape(alloc, tr.content);
                defer alloc.free(e);
                try w.print("{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":\"{s}\",\"is_error\":{s}}}", .{ tr.tool_use_id, e, if (tr.is_error) "true" else "false" });
            } else {
                try w.print("{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":[", .{tr.tool_use_id});
                var first_part = true;
                if (tr.content.len > 0) {
                    const e = try json.escape(alloc, tr.content);
                    defer alloc.free(e);
                    try w.print("{{\"type\":\"text\",\"text\":\"{s}\"}}", .{e});
                    first_part = false;
                }
                for (tr.images) |img| {
                    if (!first_part) try w.writeByte(',');
                    first_part = false;
                    try w.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"{s}\"}}}}", .{ img.media_type, img.data });
                }
                try w.print("],\"is_error\":{s}}}", .{if (tr.is_error) "true" else "false"});
            }
        },
        .image => |img| {
            try w.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"{s}\"}}}}", .{ img.media_type, img.data });
        },
    }
}

pub fn appendClaudeSingleBlock(w: *utils.BufWriter, alloc: Allocator, block: proto.ContentBlock) !void {
    if (block == .text) {
        try w.printJsonString(block.text);
    } else {
        try w.writeByte('[');
        try appendClaudeContentBlock(w, alloc, block);
        try w.writeByte(']');
    }
}

pub fn appendClaudeMultiBlock(w: *utils.BufWriter, alloc: Allocator, content: []const proto.ContentBlock) !void {
    try w.writeByte('[');
    var first_block = true;
    for (content) |block| {
        if (block == .text and block.text.len == 0) continue;
        if (!first_block) try w.writeByte(',');
        first_block = false;
        try appendClaudeContentBlock(w, alloc, block);
    }
    try w.writeByte(']');
}

pub fn appendClaudeMessage(w: *utils.BufWriter, alloc: Allocator, msg: *const proto.Message) !void {
    try w.print("{{\"role\":\"{s}\",\"content\":", .{msg.role.toJson()});
    if (msg.content.len == 1) {
        try appendClaudeSingleBlock(w, alloc, msg.content[0]);
    } else {
        try appendClaudeMultiBlock(w, alloc, msg.content);
    }
    try w.writeByte('}');
}

pub fn appendClaudeTools(w: *utils.BufWriter, tools: []const proto.ToolDefinition) !void {
    if (tools.len == 0) return;
    try w.writeAll(",\"tools\":[");
    for (tools, 0..) |td, ti| {
        if (ti > 0) try w.writeByte(',');
        if (ti == tools.len - 1) {
            try w.print(
                \\{{"name":"{s}","description":"{s}","input_schema":{s},"cache_control":{{"type":"ephemeral"}}}}
            , .{ td.name, td.description, td.input_schema_json });
        } else {
            try w.print(
                \\{{"name":"{s}","description":"{s}","input_schema":{s}}}
            , .{ td.name, td.description, td.input_schema_json });
        }
    }
    try w.writeAll("],\"tool_choice\":{\"type\":\"auto\"}");
}

pub fn buildRequestBody(
    alloc: Allocator,
    model: []const u8,
    max_tokens: u32,
    thinking_budget: ?u32,
    system_prompt: []const u8,
    msgs: []const proto.Message,
    tools: []const proto.ToolDefinition,
) ![]u8 {
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    const w = &buf;

    const escaped_sys = try json.escape(alloc, system_prompt);
    defer alloc.free(escaped_sys);

    var effective_max_tokens = max_tokens;
    var thinking_str_buf: [128]u8 = undefined;
    const thinking_str: []const u8 = blk: {
        if (thinking_budget) |budget| {
            if (budget >= 1024) {
                if (effective_max_tokens <= budget) effective_max_tokens = budget + 4096;
                break :blk std.fmt.bufPrint(&thinking_str_buf, ",\"thinking\":{{\"type\":\"enabled\",\"budget_tokens\":{d}}}", .{budget}) catch "";
            }
        }
        break :blk "";
    };

    try w.print(
        \\{{"model":"{s}","max_tokens":{d},"stream":true{s},"system":[{{"type":"text","text":"{s}","cache_control":{{"type":"ephemeral"}}}}],"messages":[
    , .{ model, effective_max_tokens, thinking_str, escaped_sys });

    for (msgs, 0..) |*msg, mi| {
        try appendClaudeMessage(w, alloc, msg);
        if (mi + 1 < msgs.len) try w.writeByte(',');
    }
    try w.writeByte(']');

    try appendClaudeTools(w, tools);
    try w.writeByte('}');
    return buf.toOwnedSlice();
}

pub fn parseClaudeStopReason(s: []const u8) proto.StopReason {
    if (std.mem.eql(u8, s, "end_turn")) return .end_turn;
    if (std.mem.eql(u8, s, "tool_use")) return .tool_use;
    if (std.mem.eql(u8, s, "max_tokens")) return .max_tokens;
    if (std.mem.eql(u8, s, "stop_sequence")) return .stop_sequence;
    return .unknown;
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
    const ev = ctx.event_type[0..ctx.event_type_len];

    if (std.mem.eql(u8, ev, "content_block_start")) {
        if (json.findObject(data, "content_block")) |cb| {
            const block_type = json.findString(cb, "type") orelse "";
            if (std.mem.eql(u8, block_type, "tool_use")) {
                const id = json.findString(cb, "id");
                const name = json.findString(cb, "name");
                const index = json.findInt(data, "index", u32);
                try ctx.mergeToolCallDelta(index, id, name, null);
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "content_block_delta")) {
        if (json.findObject(data, "delta")) |delta_obj| {
            const delta_type = json.findString(delta_obj, "type") orelse "";
            if (std.mem.eql(u8, delta_type, "text_delta") or std.mem.eql(u8, delta_type, "text")) {
                if (json.findString(delta_obj, "text")) |text| {
                    if (text.len > 0) {
                        const unescaped = json.unescape(ctx.alloc, text) catch text;
                        defer if (unescaped.ptr != text.ptr) ctx.alloc.free(unescaped);
                        try ctx.feedText(unescaped);
                    }
                }
            } else if (std.mem.eql(u8, delta_type, "thinking_delta") or std.mem.eql(u8, delta_type, "thinking")) {
                if (json.findString(delta_obj, "thinking")) |th| {
                    if (th.len > 0) {
                        const unescaped = json.unescape(ctx.alloc, th) catch th;
                        defer if (unescaped.ptr != th.ptr) ctx.alloc.free(unescaped);
                        try ctx.emitNormalized(unescaped, true);
                    }
                }
            } else if (std.mem.eql(u8, delta_type, "input_json_delta")) {
                if (json.findString(delta_obj, "partial_json")) |pj| {
                    const index = json.findInt(data, "index", u32);
                    try ctx.mergeToolCallDelta(index, null, null, pj);
                }
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "content_block_stop")) {
        return;
    }

    if (std.mem.eql(u8, ev, "message_delta")) {
        if (json.findObject(data, "delta")) |delta_obj| {
            if (json.findString(delta_obj, "stop_reason")) |reason| {
                ctx.response.stop_reason = parseClaudeStopReason(reason);
                ctx.response.generation_stop = proto.toGenerationStop(ctx.response.stop_reason, 200);
            }
        }
        if (json.findObject(data, "usage")) |u| {
            if (json.findInt(u, "output_tokens", u64)) |ot| {
                ctx.response.usage.completion_tokens = ot;
            }
        }
        return;
    }

    if (std.mem.eql(u8, ev, "message_stop") or std.mem.eql(u8, data, "[DONE]")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .response_completion;
        if (ctx.response.stop_reason == .unknown) {
            ctx.response.stop_reason = .end_turn;
            ctx.response.generation_stop = .natural_end;
        }
        try ctx.finalizeToolCalls();
        return;
    }
}
