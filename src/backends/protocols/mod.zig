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
    raw_tail_ring: [RAW_TAIL_CAP]u8 = undefined,
    raw_tail_pos: usize = 0,
    raw_total_bytes: usize = 0,
    sse_error_json: ?[]u8 = null,
    event_type: [64]u8 = undefined,
    event_type_len: usize = 0,
    finish_reason_received: bool = false,
    terminal_event_received: bool = false,
    terminal_event_kind: TerminalEventKind = .none,
    tool_calls_finalized: bool = false,

    pub const RAW_TAIL_CAP: usize = 1024;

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
        if (self.sse_error_json) |e| {
            self.alloc.free(e);
            self.sse_error_json = null;
        }
    }

    /// Capture an in-stream SSE error message as canonical `{"error":{"message":"..."}}`
    /// so `journal.extractServerError()` surfaces it even when the stream exceeded 2048B.
    pub fn setSseError(self: *StreamCtx, message: []const u8) void {
        // PSEUDOCODE:
        // 1. Free any prior captured error JSON.
        // 2. Cap message at 384 bytes on a UTF-8 boundary.
        // 3. JSON-escape and store as {"error":{"message":"..."}}.
        if (self.sse_error_json) |old| {
            self.alloc.free(old);
            self.sse_error_json = null;
        }
        const trimmed = std.mem.trim(u8, message, " \t\r\n");
        if (trimmed.len == 0) return;
        var cap_len: usize = @min(trimmed.len, 384);
        var back: usize = 0;
        while (cap_len > 0 and cap_len < trimmed.len and (trimmed[cap_len] & 0xC0) == 0x80 and back < 3) : (back += 1) {
            cap_len -= 1;
        }
        const json_mod = @import("../../core/json.zig");
        const escaped = json_mod.escape(self.alloc, trimmed[0..cap_len]) catch return;
        defer self.alloc.free(escaped);
        self.sse_error_json = std.fmt.allocPrint(
            self.alloc,
            "{{\"error\":{{\"message\":\"{s}\"}}}}",
            .{escaped},
        ) catch null;
    }

    /// Capture streaming bytes into a bounded head buffer plus a trailing ring
    /// buffer so oversized SSE streams (e.g. Responses API `response.created`
    /// echoing `instructions`) still retain their final events on abort/error.
    pub fn recordRawChunk(self: *StreamCtx, chunk: []const u8) void {
        // PSEUDOCODE:
        // 1. Lazily initialize head buffer and copy up to MAX_RESPONSE_SNIPPET_LEN bytes.
        // 2. Always feed chunk bytes into the circular tail ring buffer.
        // 3. Track total bytes seen to decide verbatim vs head+tail formatting.
        if (chunk.len == 0) return;
        if (!self.raw_accum_init) {
            self.raw_accum = .empty;
            self.raw_accum_init = true;
        }
        const remaining = proto.MAX_RESPONSE_SNIPPET_LEN - @min(self.raw_accum.items.len, proto.MAX_RESPONSE_SNIPPET_LEN);
        if (remaining > 0) {
            self.raw_accum.appendSlice(self.alloc, chunk[0..@min(chunk.len, remaining)]) catch {};
        }
        for (chunk) |b| {
            self.raw_tail_ring[self.raw_tail_pos] = b;
            self.raw_tail_pos = (self.raw_tail_pos + 1) % RAW_TAIL_CAP;
        }
        self.raw_total_bytes += chunk.len;
    }

    /// Extract captured diagnostic snippet (caller owns returned slice).
    /// Always guaranteed `<= MAX_RESPONSE_SNIPPET_LEN` so journal.zig never
    /// clips off the trailing SSE event.
    pub fn takeRawDebugSnippet(self: *StreamCtx) ?[]u8 {
        // PSEUDOCODE:
        // 1. If nothing captured and no sse_error_json, return null.
        // 2. Linearize tail ring (UTF-8 safe).
        // 3. If sse_error_json is present:
        //    - return raw_accum verbatim when small and already contains "error",
        //    - otherwise lead with sse_error_json + omitted marker + bounded tail.
        // 4. For normal small payloads, return raw_accum verbatim.
        // 5. For oversized payloads, compute marker first, keep tail_slice, and
        //    fit head strictly within MAX_RESPONSE_SNIPPET_LEN - marker.len - tail.len.
        const has_raw = self.raw_accum_init and self.raw_accum.items.len > 0;
        if (!has_raw and self.sse_error_json == null) return null;
        if (!has_raw) {
            const err_json = self.sse_error_json.?;
            self.sse_error_json = null;
            return err_json;
        }
        if (self.sse_error_json) |err_json| {
            if (self.raw_total_bytes <= proto.MAX_RESPONSE_SNIPPET_LEN and
                std.mem.indexOf(u8, self.raw_accum.items, "\"error\"") != null)
            {
                return self.raw_accum.toOwnedSlice(self.alloc) catch null;
            }
            if (self.raw_total_bytes <= RAW_TAIL_CAP) {
                var tail_len = self.raw_accum.items.len;
                const avail = proto.MAX_RESPONSE_SNIPPET_LEN -| err_json.len;
                const sep = "\n";
                if (avail <= sep.len) {
                    return self.alloc.dupe(u8, err_json[0..@min(err_json.len, proto.MAX_RESPONSE_SNIPPET_LEN)]) catch null;
                }
                const max_tail = avail - sep.len;
                if (tail_len > max_tail) tail_len = max_tail;
                return std.fmt.allocPrint(self.alloc, "{s}\n{s}", .{ err_json, self.raw_accum.items[self.raw_accum.items.len - tail_len ..] }) catch null;
            }
            var tail_buf: [RAW_TAIL_CAP]u8 = undefined;
            const first_len = RAW_TAIL_CAP - self.raw_tail_pos;
            @memcpy(tail_buf[0..first_len], self.raw_tail_ring[self.raw_tail_pos..RAW_TAIL_CAP]);
            if (self.raw_tail_pos > 0) {
                @memcpy(tail_buf[first_len..RAW_TAIL_CAP], self.raw_tail_ring[0..self.raw_tail_pos]);
            }
            var marker_buf: [64]u8 = undefined;
            const prelim_marker = std.fmt.bufPrint(&marker_buf, "\n[... {d} raw bytes omitted ...]\n", .{self.raw_total_bytes}) catch "\n[...]\n";
            const max_tail = proto.MAX_RESPONSE_SNIPPET_LEN -| (err_json.len + prelim_marker.len);
            var tail_start: usize = if (RAW_TAIL_CAP > max_tail) RAW_TAIL_CAP - max_tail else 0;
            var fwd: usize = 0;
            while (tail_start < RAW_TAIL_CAP and (tail_buf[tail_start] & 0xC0) == 0x80 and fwd < 3) : (fwd += 1) {
                tail_start += 1;
            }
            const tail_slice = tail_buf[tail_start..RAW_TAIL_CAP];
            const omitted = self.raw_total_bytes -| tail_slice.len;
            const marker = std.fmt.bufPrint(&marker_buf, "\n[... {d} raw bytes omitted ...]\n", .{omitted}) catch "\n[...]\n";
            return std.fmt.allocPrint(self.alloc, "{s}{s}{s}", .{ err_json, marker, tail_slice }) catch null;
        }
        if (self.raw_total_bytes <= proto.MAX_RESPONSE_SNIPPET_LEN) {
            return self.raw_accum.toOwnedSlice(self.alloc) catch null;
        }
        var tail_buf: [RAW_TAIL_CAP]u8 = undefined;
        const first_len = RAW_TAIL_CAP - self.raw_tail_pos;
        @memcpy(tail_buf[0..first_len], self.raw_tail_ring[self.raw_tail_pos..RAW_TAIL_CAP]);
        if (self.raw_tail_pos > 0) {
            @memcpy(tail_buf[first_len..RAW_TAIL_CAP], self.raw_tail_ring[0..self.raw_tail_pos]);
        }
        var tail_skip: usize = 0;
        while (tail_skip < RAW_TAIL_CAP and (tail_buf[tail_skip] & 0xC0) == 0x80 and tail_skip < 3) {
            tail_skip += 1;
        }
        const tail_slice = tail_buf[tail_skip..RAW_TAIL_CAP];
        var marker_buf: [64]u8 = undefined;
        const prelim_marker = std.fmt.bufPrint(&marker_buf, "\n[... {d} raw bytes omitted ...]\n", .{self.raw_total_bytes}) catch "\n[...]\n";
        const max_head = proto.MAX_RESPONSE_SNIPPET_LEN -| (prelim_marker.len + tail_slice.len);
        var head_end = @min(self.raw_accum.items.len, max_head);
        var back_steps: usize = 0;
        while (head_end > 0 and head_end < self.raw_accum.items.len and (self.raw_accum.items[head_end] & 0xC0) == 0x80 and back_steps < 3) : (back_steps += 1) {
            head_end -= 1;
        }
        const kept = head_end + tail_slice.len;
        const omitted = if (self.raw_total_bytes > kept) self.raw_total_bytes - kept else 0;
        const marker = std.fmt.bufPrint(&marker_buf, "\n[... {d} raw bytes omitted ...]\n", .{omitted}) catch "\n[...]\n";
        return std.fmt.allocPrint(
            self.alloc,
            "{s}{s}{s}",
            .{ self.raw_accum.items[0..head_end], marker, tail_slice },
        ) catch null;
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
                const clean_name = sanitizeToolName(tc.name.items) orelse "";
                const name = try self.alloc.dupe(u8, clean_name);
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

test "StreamCtx raw debug snippet keeps small payload verbatim and oversized payload head+tail" {
    const alloc = std.testing.allocator;

    // Small payload stays verbatim.
    {
        var ctx = StreamCtx.init(alloc);
        defer ctx.deinit();
        const small = "{\"error\":\"bad request\"}";
        ctx.recordRawChunk(small);
        const snap = ctx.takeRawDebugSnippet() orelse return error.TestUnexpectedResult;
        defer alloc.free(snap);
        try std.testing.expectEqualStrings(small, snap);
    }

    // Oversized SSE payload with UTF-8 retains head and final tail event.
    {
        var ctx = StreamCtx.init(alloc);
        defer ctx.deinit();
        ctx.recordRawChunk("event: response.created\ndata: ");
        var i: usize = 0;
        while (i < 300) : (i += 1) {
            ctx.recordRawChunk("tiếng Việt echo ");
        }
        const tail_event = "\nevent: response.in_progress\ndata: {\"status\":\"stall_tail_marker\"}";
        ctx.recordRawChunk(tail_event);

        const snap = ctx.takeRawDebugSnippet() orelse return error.TestUnexpectedResult;
        defer alloc.free(snap);
        try std.testing.expect(snap.len <= proto.MAX_RESPONSE_SNIPPET_LEN);
        try std.testing.expect(std.unicode.utf8ValidateSlice(snap));
        try std.testing.expect(std.mem.startsWith(u8, snap, "event: response.created\ndata: "));
        try std.testing.expect(std.mem.indexOf(u8, snap, "raw bytes omitted") != null);
        try std.testing.expect(std.mem.endsWith(u8, snap, "stall_tail_marker\"}"));
    }

    // Oversized SSE payload with captured SSE error surfaces error JSON + tail within 2048B.
    {
        var ctx = StreamCtx.init(alloc);
        defer ctx.deinit();
        ctx.recordRawChunk("event: response.created\ndata: ");
        var i: usize = 0;
        while (i < 300) : (i += 1) {
            ctx.recordRawChunk("padding echo ");
        }
        ctx.recordRawChunk("\nevent: response.failed\ndata: {\"type\":\"response.failed\"}");
        ctx.setSseError("upstream rate limit");

        const snap = ctx.takeRawDebugSnippet() orelse return error.TestUnexpectedResult;
        defer alloc.free(snap);
        try std.testing.expect(snap.len <= proto.MAX_RESPONSE_SNIPPET_LEN);
        try std.testing.expect(std.unicode.utf8ValidateSlice(snap));
        try std.testing.expect(std.mem.indexOf(u8, snap, "\"message\":\"upstream rate limit\"") != null);
        try std.testing.expect(std.mem.endsWith(u8, snap, "{\"type\":\"response.failed\"}"));
    }
}

test "StreamCtx finalizeToolCalls sanitizes tool names and flags invalid names as malformed" {
    const alloc = std.testing.allocator;

    var ctx = StreamCtx.init(alloc);
    defer ctx.deinit();

    try ctx.mergeToolCallDelta(0, "c0", "codeact<｜DSML｜function_calls>", "{\"code\":\"1\"}");
    try ctx.mergeToolCallDelta(1, "c1", "bash\n", "{\"command\":\"ls\"}");
    try ctx.mergeToolCallDelta(2, "c2", "<bad>", "{}");
    ctx.terminal_event_received = true;
    ctx.response.stop_reason = .tool_use;
    ctx.response.generation_stop = .tool_call;

    try ctx.finalizeToolCalls();
    try std.testing.expectEqual(@as(usize, 3), ctx.response.content.items.len);
    try std.testing.expectEqualStrings("codeact", ctx.response.content.items[0].tool_use.name);
    try std.testing.expectEqualStrings("bash", ctx.response.content.items[1].tool_use.name);
    try std.testing.expectEqualStrings("", ctx.response.content.items[2].tool_use.name);
    try std.testing.expectEqual(proto.ResponseValidity.malformed_tool_call, proto.classifyResponse(&ctx.response, false));
}
