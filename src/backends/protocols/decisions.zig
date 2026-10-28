//! decisions.zig — OpenRouter Decision Models API wire protocol adapter.
//!
//! Handles request serialization and decision response formatting for
//! endpoints conforming to POST /api/alpha/decisions.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../../core/protocol.zig");
const json = @import("../../core/json.zig");
const utils = @import("../../core/utils.zig");
const mod = @import("mod.zig");
const StreamCtx = mod.StreamCtx;

pub const endpoint_path = "/api/alpha/decisions";

/// Strip standard OpenAI/Anthropic/Decision endpoint suffixes to find the API root URL.
pub fn getRootApiUrl(url: []const u8) []const u8 {
    var trimmed = std.mem.trimEnd(u8, url, "/");
    const suffixes = [_][]const u8{
        "/chat/completions",
        "/responses",
        "/response",
        "/messages",
        "/decisions",
        "/alpha/decisions",
    };
    for (suffixes) |suffix| {
        if (std.mem.endsWith(u8, trimmed, suffix)) {
            trimmed = trimmed[0 .. trimmed.len - suffix.len];
            return std.mem.trimEnd(u8, trimmed, "/");
        }
    }
    return trimmed;
}

/// Format the decisions API endpoint URL.
pub fn formatEndpointUrl(base_url: []const u8, buf: *[512]u8) []const u8 {
    const root_url = getRootApiUrl(base_url);
    if (std.mem.endsWith(u8, root_url, "/v1")) {
        const prefix = std.mem.trimEnd(u8, root_url[0 .. root_url.len - 3], "/");
        return std.fmt.bufPrint(buf, "{s}/alpha/decisions", .{prefix}) catch base_url;
    }
    if (std.mem.endsWith(u8, root_url, "/alpha")) {
        return std.fmt.bufPrint(buf, "{s}/decisions", .{root_url}) catch base_url;
    }
    const sep = if (std.mem.endsWith(u8, root_url, "/")) "" else "/";
    return std.fmt.bufPrint(buf, "{s}{s}decisions", .{ root_url, sep }) catch base_url;
}

/// Build request body for Decision Models (POST /api/alpha/decisions).
pub fn buildRequestBody(
    alloc: Allocator,
    model: []const u8,
    system_prompt: []const u8,
    msgs: []const proto.Message,
) ![]u8 {
    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    const w = &buf;

    try w.print("{{\"model\":\"{s}\",\"state\":{{", .{model});

    var first_prop = true;
    if (system_prompt.len > 0) {
        const escaped_sys = try json.escape(alloc, system_prompt);
        defer alloc.free(escaped_sys);
        try w.print("\"instructions\":\"{s}\"", .{escaped_sys});
        first_prop = false;
    }

    var latest_user_text: []const u8 = "";
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        if (msgs[i].role == .user) {
            for (msgs[i].content) |block| {
                if (block == .text and block.text.len > 0) {
                    latest_user_text = block.text;
                    break;
                }
            }
            if (latest_user_text.len > 0) break;
        }
    }

    if (latest_user_text.len > 0) {
        if (!first_prop) try w.writeByte(',');
        const escaped_user = try json.escape(alloc, latest_user_text);
        defer alloc.free(escaped_user);
        try w.print("\"query\":\"{s}\"", .{escaped_user});
        first_prop = false;
    }

    try w.writeAll(
        \\},"questions":{
        \\"action":{"type":"choice","instructions":"Select the primary action to handle this request","criteria":{"final_answer":"Deliver direct resolution or answer","continue":"Requires subsequent multi-turn execution","stalled":"Cannot proceed"}},
        \\"actionable":{"type":"noul","instructions":"Is this request clear and actionable?","criteria":{"true":"Clear and actionable","false":"Ambiguous or requires clarification"}}
        \\}}
    );

    return buf.toOwnedSlice();
}

/// Parse OpenRouter decision model JSON response into readable agent text block.
pub fn parseDecisionsResponse(ctx: *StreamCtx, raw_json: []const u8, model: []const u8) !void {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    if (trimmed.len == 0) return;

    var parsed = std.json.parseFromSlice(std.json.Value, ctx.alloc, trimmed, .{}) catch return;
    defer parsed.deinit();

    if (parsed.value != .object) return;

    var out = utils.BufWriter.init(ctx.alloc);
    errdefer out.deinit();

    try out.print("[Decision Model Output: {s}]\n", .{model});

    if (parsed.value.object.get("error")) |err_val| {
        if (err_val == .object) {
            if (err_val.object.get("message")) |msg| {
                if (msg == .string) {
                    try out.print("Error: {s}\n", .{msg.string});
                }
            }
        }
    }

    const dec_obj = blk: {
        if (parsed.value.object.get("answers")) |a| {
            if (a == .object) break :blk a.object;
        }
        if (parsed.value.object.get("decisions")) |d| {
            if (d == .object) break :blk d.object;
        }
        if (parsed.value.object.get("choices")) |c| {
            if (c == .object) break :blk c.object;
        }
        break :blk parsed.value.object;
    };

    var it = dec_obj.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "model") or
            std.mem.eql(u8, entry.key_ptr.*, "id") or
            std.mem.eql(u8, entry.key_ptr.*, "object") or
            std.mem.eql(u8, entry.key_ptr.*, "error") or
            std.mem.eql(u8, entry.key_ptr.*, "usage") or
            std.mem.eql(u8, entry.key_ptr.*, "provider")) continue;

        switch (entry.value_ptr.*) {
            .string => |s| {
                try out.print("- {s}: {s}\n", .{ entry.key_ptr.*, s });
            },
            .bool => |b| {
                try out.print("- {s}: {s}\n", .{ entry.key_ptr.*, if (b) "true" else "false" });
            },
            .integer => |i| {
                try out.print("- {s}: {d}\n", .{ entry.key_ptr.*, i });
            },
            .float => |f| {
                try out.print("- {s}: {d:.2}\n", .{ entry.key_ptr.*, f });
            },
            .object => |obj| {
                if (obj.get("choice")) |ch| {
                    if (ch == .string) {
                        try out.print("- {s}: {s}", .{ entry.key_ptr.*, ch.string });
                        if (obj.get("confidence")) |conf| {
                            if (conf == .float) {
                                try out.print(" (confidence: {d:.2})", .{conf.float});
                            }
                        }
                        try out.print("\n", .{});
                    }
                } else if (obj.get("noul")) |nl| {
                    if (nl == .float) {
                        try out.print("- {s}: {d:.2}\n", .{ entry.key_ptr.*, nl.float });
                    }
                }
            },
            else => {},
        }
    }

    try out.writeAll("\n(Decision model executed in structured evaluation mode)");

    const text_dup = try out.toOwnedSlice();
    try ctx.response.content.append(ctx.alloc, .{ .text = text_dup });
    ctx.response.stop_reason = .end_turn;
    ctx.response.generation_stop = .natural_end;
    ctx.terminal_event_received = true;
    ctx.terminal_event_kind = .response_completion;
}

pub fn processLine(ctx: *StreamCtx, line: []const u8, model: []const u8) !void {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return;

    var data = trimmed;
    if (std.mem.startsWith(u8, trimmed, "data: ")) {
        data = trimmed["data: ".len..];
    }

    if (std.mem.eql(u8, data, "[DONE]")) {
        ctx.terminal_event_received = true;
        ctx.terminal_event_kind = .done_marker;
        return;
    }

    if (std.mem.startsWith(u8, data, "{")) {
        try parseDecisionsResponse(ctx, data, model);
    }
}
