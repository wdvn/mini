//! mod.zig — Adaptive backend wire protocols.
//!
//! Provides protocol adapters and shared streaming context for:
//! - chat_completions: OpenAI Chat Completions API (POST /chat/completions)
//! - responses: OpenAI Responses API (POST /responses)
//! - messages: Anthropic Messages API (POST /messages)
//! - decisions: OpenRouter Decision Models API (POST /api/alpha/decisions)

const std = @import("std");
const proto = @import("../../core/protocol.zig");
const json = @import("../../core/json.zig");
const ThinkingFilter = @import("../thinking_filter.zig").Filter;
const hooks = @import("../../core/hooks.zig");
const JsProviderAdapter = @import("../js_provider.zig").JsProviderAdapter;

pub const chat_completions = @import("chat_completions.zig");
pub const responses = @import("responses.zig");
pub const decisions = @import("decisions.zig");
pub const messages = @import("messages.zig");

pub const TerminalEventKind = enum {
    none,
    done_marker,
    finish_reason,
    response_completion,
    stream_aborted,
    missing_terminal_event,
};

pub const PartialToolCall = struct {
    id: std.ArrayListUnmanaged(u8) = .empty,
    item_id: std.ArrayListUnmanaged(u8) = .empty,
    name: std.ArrayListUnmanaged(u8) = .empty,
    args: std.ArrayListUnmanaged(u8) = .empty,
    output_index: ?u32 = null,

    pub fn init() PartialToolCall {
        return .{
            .id = .empty,
            .item_id = .empty,
            .name = .empty,
            .args = .empty,
            .output_index = null,
        };
    }

    pub fn deinit(self: *PartialToolCall, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.id = .empty;
        self.item_id.deinit(alloc);
        self.item_id = .empty;
        self.name.deinit(alloc);
        self.name = .empty;
        self.args.deinit(alloc);
        self.args = .empty;
    }
};

pub const StreamCtx = struct {
    alloc: std.mem.Allocator,
    response: proto.Response,
    adapter: ?*JsProviderAdapter = null,
    filter: ThinkingFilter = .{},

    text_cb: ?*const fn ([]const u8) void = null,
    think_cb: ?*const fn ([]const u8) void = null,
    line_buf: std.ArrayListUnmanaged(u8) = .empty,
    tool_calls: std.ArrayListUnmanaged(PartialToolCall) = .empty,
    text_accum: std.ArrayListUnmanaged(u8) = .empty,
    text_accum_init: bool = false,
    think_accum: std.ArrayListUnmanaged(u8) = .empty,
    think_accum_init: bool = false,
    raw_accum: std.ArrayListUnmanaged(u8) = .empty,
    raw_accum_init: bool = false,
    event_type: [64]u8 = undefined,
    event_type_len: usize = 0,
    finish_reason_received: bool = false,
    terminal_event_received: bool = false,
    terminal_event_kind: TerminalEventKind = .none,
    tool_calls_finalized: bool = false,

    pub fn init(alloc: std.mem.Allocator) StreamCtx {
        return .{
            .alloc = alloc,
            .response = proto.Response.init(alloc),
            .line_buf = .empty,
            .tool_calls = .empty,
        };
    }

    pub fn deinit(self: *StreamCtx) void {
        self.response.deinit();
        self.line_buf.deinit(self.alloc);
        self.line_buf = .empty;
        for (self.tool_calls.items) |*tc| {
            tc.deinit(self.alloc);
        }
        self.tool_calls.deinit(self.alloc);
        self.tool_calls = .empty;
        self.tool_calls_finalized = false;
        if (self.think_accum_init) {
            self.think_accum.deinit(self.alloc);
            self.think_accum_init = false;
        }
        if (self.text_accum_init) {
            self.text_accum.deinit(self.alloc);
            self.text_accum_init = false;
        }
        if (self.raw_accum_init) {
            self.raw_accum.deinit(self.alloc);
            self.raw_accum_init = false;
        }
    }

    pub fn emitNormalized(self: *StreamCtx, text: []const u8, thinking: bool) !void {
        if (text.len == 0) return;
        if (thinking) {
            if (!self.think_accum_init) {
                self.think_accum = .empty;
                self.think_accum_init = true;
            }
            try self.think_accum.appendSlice(self.alloc, text);
            hooks.recordStreamProgress(.think, text.len, text);
            if (self.think_cb) |cb| cb(text);
        } else {
            if (!self.text_accum_init) {
                self.text_accum = .empty;
                self.text_accum_init = true;
            }
            try self.text_accum.appendSlice(self.alloc, text);
            hooks.recordStreamProgress(.text, text.len, text);
            if (self.text_cb) |cb| cb(text);
        }
    }

    pub fn feedText(self: *StreamCtx, text: []const u8) !void {
        // PSEUDOCODE:
        // 1. If thinking tag filtering is active, feed chunk into filter.
        // 2. Otherwise emit directly as normalized content.
        if (self.filter.tags != .none) {
            try self.filter.feed(text, self);
        } else {
            try self.emitNormalized(text, false);
        }
    }

    pub fn mergeToolCallDelta(self: *StreamCtx, index: ?u32, id: ?[]const u8, name: ?[]const u8, args: ?[]const u8) !void {
        try self.mergeToolCallDeltaExtended(index, id, null, name, args);
    }

    pub fn mergeToolCallDeltaExtended(
        self: *StreamCtx,
        index: ?u32,
        id: ?[]const u8,
        item_id: ?[]const u8,
        name: ?[]const u8,
        args: ?[]const u8,
    ) !void {
        // ISSUE-04: tool_call deltas also count as LLM stream progress.
        const delta_bytes: usize = (if (name) |n| n.len else 0) + (if (args) |a| a.len else 0);
        if (delta_bytes > 0) {
            hooks.recordStreamProgress(.tool, delta_bytes, args orelse name orelse "");
        }
        var slot: ?usize = null;
        if (id) |tcid| {
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.id.items.len > 0 and std.mem.eql(u8, tc.id.items, tcid)) {
                    slot = i;
                    break;
                }
            }
        }
        if (slot == null and item_id != null) {
            const iid = item_id.?;
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.item_id.items.len > 0 and std.mem.eql(u8, tc.item_id.items, iid)) {
                    slot = i;
                    break;
                }
            }
        }
        if (slot == null and index != null) {
            const idx = index.?;
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.output_index != null and tc.output_index.? == idx) {
                    slot = i;
                    break;
                }
            }
            if (slot == null and idx < self.tool_calls.items.len and self.tool_calls.items[idx].output_index == null) {
                slot = idx;
            }
        }
        if (slot == null and index == null and id == null and item_id == null and self.tool_calls.items.len > 0) {
            slot = self.tool_calls.items.len - 1;
        }

        if (slot == null) {
            var tc = PartialToolCall.init();
            errdefer tc.deinit(self.alloc);
            tc.output_index = index;
            if (id) |tcid| try tc.id.appendSlice(self.alloc, tcid);
            if (item_id) |iid| try tc.item_id.appendSlice(self.alloc, iid);
            if (name) |n| try tc.name.appendSlice(self.alloc, n);
            if (args) |a| try tc.args.appendSlice(self.alloc, a);
            try self.tool_calls.append(self.alloc, tc);
        } else {
            const tc = &self.tool_calls.items[slot.?];
            if (index != null and tc.output_index == null) tc.output_index = index;
            if (id) |tcid| {
                if (tc.id.items.len == 0) try tc.id.appendSlice(self.alloc, tcid);
            }
            if (item_id) |iid| {
                if (tc.item_id.items.len == 0) try tc.item_id.appendSlice(self.alloc, iid);
            }
            if (name) |n| {
                if (tc.name.items.len == 0) try tc.name.appendSlice(self.alloc, n);
            }
            if (args) |a| {
                try tc.args.appendSlice(self.alloc, a);
            }
        }
    }

    pub fn setToolCallComplete(
        self: *StreamCtx,
        index: ?u32,
        id: ?[]const u8,
        item_id: ?[]const u8,
        name: ?[]const u8,
        arguments: ?[]const u8,
    ) !void {
        var slot: ?usize = null;
        if (id) |tcid| {
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.id.items.len > 0 and std.mem.eql(u8, tc.id.items, tcid)) {
                    slot = i;
                    break;
                }
            }
        }
        if (slot == null and item_id != null) {
            const iid = item_id.?;
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.item_id.items.len > 0 and std.mem.eql(u8, tc.item_id.items, iid)) {
                    slot = i;
                    break;
                }
            }
        }
        if (slot == null and index != null) {
            const idx = index.?;
            for (self.tool_calls.items, 0..) |tc, i| {
                if (tc.output_index != null and tc.output_index.? == idx) {
                    slot = i;
                    break;
                }
            }
        }
        if (slot == null) {
            var tc = PartialToolCall.init();
            errdefer tc.deinit(self.alloc);
            tc.output_index = index;
            if (id) |tcid| try tc.id.appendSlice(self.alloc, tcid);
            if (item_id) |iid| try tc.item_id.appendSlice(self.alloc, iid);
            if (name) |n| try tc.name.appendSlice(self.alloc, n);
            if (arguments) |a| try tc.args.appendSlice(self.alloc, a);
            try self.tool_calls.append(self.alloc, tc);
        } else {
            const tc = &self.tool_calls.items[slot.?];
            if (id) |tcid| {
                if (tc.id.items.len == 0) try tc.id.appendSlice(self.alloc, tcid);
            }
            if (item_id) |iid| {
                if (tc.item_id.items.len == 0) try tc.item_id.appendSlice(self.alloc, iid);
            }
            if (name) |n| {
                if (tc.name.items.len == 0) try tc.name.appendSlice(self.alloc, n);
            }
            if (arguments) |a| {
                if (tc.args.items.len == 0 and a.len > 0) {
                    try tc.args.appendSlice(self.alloc, a);
                }
            }
        }
    }

    pub fn finalizeToolCalls(self: *StreamCtx) !void {
        if (self.tool_calls_finalized) return;
        self.tool_calls_finalized = true;
        try self.filter.finish(self);
        if (self.think_accum_init and self.think_accum.items.len > 0) {
            const think_text = try self.alloc.dupe(u8, self.think_accum.items);
            try self.response.content.append(self.alloc, .{ .thinking = .{ .thinking = think_text, .signature = "" } });
            self.think_accum.clearRetainingCapacity();
        }
        if (self.text_accum_init and self.text_accum.items.len > 0) {
            const text = try self.alloc.dupe(u8, self.text_accum.items);
            try self.response.content.append(self.alloc, .{ .text = text });
            self.text_accum.clearRetainingCapacity();
        }
        if (self.response.stop_reason == .unknown) {
            self.response.stop_reason = if (self.terminal_event_received) .end_turn else .missing_terminal_event;
        }
        if (self.terminal_event_received) {
            for (self.tool_calls.items, 0..) |*tc, ti| {
                if (tc.name.items.len == 0) continue;
                const id = if (tc.id.items.len > 0)
                    try self.alloc.dupe(u8, tc.id.items)
                else
                    try std.fmt.allocPrint(self.alloc, "call_{d}", .{ti});
                errdefer self.alloc.free(id);
                const name = try self.alloc.dupe(u8, tc.name.items);
                errdefer self.alloc.free(name);
                const args = if (tc.args.items.len > 0)
                    try self.alloc.dupe(u8, tc.args.items)
                else
                    "";
                errdefer if (args.len > 0) self.alloc.free(args);
                try self.response.content.append(self.alloc, .{ .tool_use = .{
                    .id = id,
                    .name = name,
                    .input_json = args,
                } });
            }
        }
        if (self.tool_calls.items.len > 0 and self.terminal_event_received and self.response.stop_reason != .tool_use) {
            self.response.stop_reason = .tool_use;
        }
    }
};

pub const getRootApiUrl = decisions.getRootApiUrl;

/// Sanitize raw tool name from streaming chunks:
/// Strips trailing XML/DSML tags (`<...`), newlines, and non-identifier characters.
/// Returns null if name is empty or completely malformed.
pub fn sanitizeToolName(raw: []const u8) ?[]const u8 {
    var name = raw;
    if (std.mem.indexOfScalar(u8, name, '<')) |idx| {
        name = name[0..idx];
    }
    if (std.mem.indexOfScalar(u8, name, '\n')) |idx| {
        name = name[0..idx];
    }
    name = std.mem.trim(u8, name, " \t\r");
    if (name.len == 0) return null;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
    }
    return name;
}
