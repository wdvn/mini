//! history/append.zig — Message appending and truncation operations for History.

const std = @import("std");
const proto = @import("../protocol.zig");
const types = @import("types.zig");
const prompts_mod = @import("../prompts.zig");
const History = types.History;

/// Appends user message.
/// `text` is copied into memory owned by History.
pub fn addUser(self: *History, text: []const u8) !void {
    const text_copy = try self.alloc.dupe(u8, text);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = text_copy };
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

/// Appends user message with image attachments.
pub fn addUserWithImages(self: *History, text: []const u8, images: []const proto.ImageBlock) !void {
    const has_text = text.len > 0;
    const total_blocks = (if (has_text) @as(usize, 1) else 0) + images.len;
    if (total_blocks == 0) return;
    const blocks = try self.alloc.alloc(proto.ContentBlock, total_blocks);
    var offset: usize = 0;
    if (has_text) {
        blocks[0] = .{ .text = try self.alloc.dupe(u8, text) };
        offset = 1;
    }
    for (images, 0..) |img, idx| {
        blocks[offset + idx] = .{ .image = .{
            .data = try self.alloc.dupe(u8, img.data),
            .media_type = try self.alloc.dupe(u8, img.media_type),
        } };
    }
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

/// Appends assistant message (text response).
pub fn addAssistantText(self: *History, text: []const u8) !void {
    // PSEUDOCODE:
    // 1. If self.drop_thinking is true, strip thinking tags from text.
    // 2. Otherwise dupe text directly into History.
    // 3. Allocate a ContentBlock and append assistant message.
    const text_copy = if (self.drop_thinking)
        try proto.stripThinkingTags(self.alloc, text)
    else
        try self.alloc.dupe(u8, text);
    errdefer self.alloc.free(text_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = text_copy };
    try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .recent });
}

/// Appends full AI response (may contain text + tool_use).
/// Content blocks are deeply copied into History. Returns true if message was added.
pub fn addAssistantResponse(self: *History, response: *const proto.Response) !bool {
    // PSEUDOCODE:
    // 1. Return false if response has no content items.
    // 2. If self.drop_thinking is false, deep-clone all blocks as-is and append.
    // 3. If self.drop_thinking is true:
    //    - Drop all .thinking blocks.
    //    - For .text blocks, strip thinking tags via proto.stripThinkingTags.
    //    - If a stripped text block is empty and there are other blocks (e.g. tool_use), omit it.
    //    - If all blocks were thinking-only (no text, no tool_use), keep an empty text block so the assistant turn is recorded.
    //    - Append the filtered blocks to self.msgs.
    if (response.content.items.len == 0) return false;

    if (!self.drop_thinking) {
        const blocks = try self.alloc.alloc(proto.ContentBlock, response.content.items.len);
        errdefer self.alloc.free(blocks);
        var allocated_count: usize = 0;
        errdefer {
            for (blocks[0..allocated_count]) |b| {
                switch (b) {
                    .text => |t| self.alloc.free(t),
                    .thinking => |th| {
                        if (th.thinking.len > 0) self.alloc.free(th.thinking);
                        if (th.signature.len > 0) self.alloc.free(th.signature);
                    },
                    .tool_use => |tu| {
                        self.alloc.free(tu.id);
                        self.alloc.free(tu.name);
                        self.alloc.free(tu.input_json);
                    },
                    .tool_result => |tr| {
                        self.alloc.free(tr.tool_use_id);
                        self.alloc.free(tr.content);
                        types.History.freeImages(self.alloc, tr.images);
                    },
                    .image => |img| {
                        self.alloc.free(img.data);
                        self.alloc.free(img.media_type);
                    },
                }
            }
        }
        for (response.content.items, 0..) |block, i| {
            blocks[i] = switch (block) {
                .text => |t| .{ .text = try self.alloc.dupe(u8, t) },
                .thinking => |th| .{ .thinking = .{
                    .thinking = try self.alloc.dupe(u8, th.thinking),
                    .signature = try self.alloc.dupe(u8, th.signature),
                } },
                .tool_use => |tu| .{ .tool_use = .{
                    .id = try self.alloc.dupe(u8, tu.id),
                    .name = try self.alloc.dupe(u8, tu.name),
                    .input_json = try self.alloc.dupe(u8, tu.input_json),
                } },
                .tool_result => |tr| blk: {
                    const tr_id = try self.alloc.dupe(u8, tr.tool_use_id);
                    errdefer self.alloc.free(tr_id);
                    const tr_content = try self.alloc.dupe(u8, tr.content);
                    errdefer self.alloc.free(tr_content);
                    const tr_images = try types.History.cloneImages(self.alloc, tr.images);
                    break :blk .{ .tool_result = .{
                        .tool_use_id = tr_id,
                        .content = tr_content,
                        .is_error = tr.is_error,
                        .images = tr_images,
                    } };
                },
                .image => |img| .{ .image = .{
                    .data = try self.alloc.dupe(u8, img.data),
                    .media_type = try self.alloc.dupe(u8, img.media_type),
                } },
            };
            allocated_count += 1;
        }
        try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .recent });
        return true;
    }

    var list: std.ArrayListUnmanaged(proto.ContentBlock) = .empty;
    defer list.deinit(self.alloc);
    errdefer {
        for (list.items) |b| {
            switch (b) {
                .text => |t| self.alloc.free(t),
                .thinking => |th| {
                    if (th.thinking.len > 0) self.alloc.free(th.thinking);
                    if (th.signature.len > 0) self.alloc.free(th.signature);
                },
                .tool_use => |tu| {
                    self.alloc.free(tu.id);
                    self.alloc.free(tu.name);
                    self.alloc.free(tu.input_json);
                },
                .tool_result => |tr| {
                    self.alloc.free(tr.tool_use_id);
                    self.alloc.free(tr.content);
                },
                .image => |img| {
                    self.alloc.free(img.data);
                    self.alloc.free(img.media_type);
                },
            }
        }
    }

    var has_other_blocks = false;
    for (response.content.items) |block| {
        if (block == .tool_use or block == .tool_result or block == .image or (block == .thinking and self.echo_reasoning)) {
            has_other_blocks = true;
            break;
        }
    }

    for (response.content.items) |block| {
        switch (block) {
            .thinking => {
                if (self.echo_reasoning) {
                    const th_block = try types.History.cloneContentBlock(self.alloc, block);
                    errdefer types.History.freeContentBlocks(self.alloc, &.{th_block});
                    try list.append(self.alloc, th_block);
                }
            },
            .text => |t| {
                const stripped = try proto.stripThinkingTags(self.alloc, t);
                errdefer self.alloc.free(stripped);
                if (stripped.len == 0 and has_other_blocks) {
                    // Omit empty text block if tool_use or other content is present
                    self.alloc.free(stripped);
                } else {
                    try list.append(self.alloc, .{ .text = stripped });
                }
            },
            .tool_use => |tu| {
                const tu_id = try self.alloc.dupe(u8, tu.id);
                errdefer self.alloc.free(tu_id);
                const tu_name = try self.alloc.dupe(u8, tu.name);
                errdefer self.alloc.free(tu_name);
                const tu_input = try self.alloc.dupe(u8, tu.input_json);
                errdefer self.alloc.free(tu_input);
                try list.append(self.alloc, .{ .tool_use = .{
                    .id = tu_id,
                    .name = tu_name,
                    .input_json = tu_input,
                } });
            },
            .tool_result => |tr| {
                const tr_id = try self.alloc.dupe(u8, tr.tool_use_id);
                errdefer self.alloc.free(tr_id);
                const tr_content = try self.alloc.dupe(u8, tr.content);
                errdefer self.alloc.free(tr_content);
                const tr_images = try types.History.cloneImages(self.alloc, tr.images);
                errdefer types.History.freeImages(self.alloc, tr_images);
                try list.append(self.alloc, .{ .tool_result = .{
                    .tool_use_id = tr_id,
                    .content = tr_content,
                    .is_error = tr.is_error,
                    .images = tr_images,
                } });
            },
            .image => |img| {
                const img_data = try self.alloc.dupe(u8, img.data);
                errdefer self.alloc.free(img_data);
                const img_type = try self.alloc.dupe(u8, img.media_type);
                errdefer self.alloc.free(img_type);
                try list.append(self.alloc, .{ .image = .{
                    .data = img_data,
                    .media_type = img_type,
                } });
            },
        }
    }

    // If all blocks were thinking-only and got dropped, retain a single empty text block
    if (list.items.len == 0) {
        const empty_text = try self.alloc.dupe(u8, "");
        errdefer self.alloc.free(empty_text);
        try list.append(self.alloc, .{ .text = empty_text });
    }

    const blocks = try list.toOwnedSlice(self.alloc);
    try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .recent });
    return true;
}

/// Appends tool execution results to history (as user message with tool_result blocks).
pub fn addToolResults(self: *History, results: []const proto.ToolResult) !void {
    // PSEUDOCODE:
    // 1. Return immediately if empty.
    // 2. Allocate ContentBlock slice and deep-clone tool_use_id, content, and images for each result.
    // 3. On OOM free all previously initialized blocks and the slice.
    if (results.len == 0) return;
    const blocks = try self.alloc.alloc(proto.ContentBlock, results.len);
    var initialized: usize = 0;
    errdefer {
        for (blocks[0..initialized]) |b| {
            self.alloc.free(b.tool_result.tool_use_id);
            self.alloc.free(b.tool_result.content);
            types.History.freeImages(self.alloc, b.tool_result.images);
        }
        self.alloc.free(blocks);
    }
    for (results, 0..) |r, i| {
        const id_copy = try self.alloc.dupe(u8, r.tool_use_id);
        errdefer self.alloc.free(id_copy);
        const content_copy = try self.alloc.dupe(u8, r.content);
        errdefer self.alloc.free(content_copy);
        const images_copy = try types.History.cloneImages(self.alloc, r.images);
        blocks[i] = .{ .tool_result = .{
            .tool_use_id = id_copy,
            .content = content_copy,
            .is_error = r.is_error,
            .images = images_copy,
        } };
        initialized += 1;
    }
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

/// Removes the last message from history.
pub fn popLast(self: *History) void {
    if (self.msgs.items.len == 0) return;
    const last = self.msgs.items[self.msgs.items.len - 1];
    types.History.freeContentBlocks(self.alloc, last.content);
    self.msgs.items.len -= 1;
}

/// Truncates messages starting from the specified index (Rollback).
pub fn truncate(self: *History, target_len: usize) void {
    if (target_len >= self.msgs.items.len) return;
    for (self.msgs.items[target_len..]) |msg| {
        types.History.freeContentBlocks(self.alloc, msg.content);
    }
    self.msgs.items.len = target_len;
    if (self.active_turn_start >= self.msgs.items.len) {
        self.active_turn_start = 0;
    }
}

/// Appends a system error observation from Agent.
pub fn addSystemErrorObservation(self: *History, err_msg: []const u8) !void {
    const text_copy = try self.alloc.dupe(u8, err_msg);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = text_copy };
    // Must be .user so LLM can read as an observation
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

// PSEUDOCODE:
// 1. Wrap `text` in <system-event> ... </system-event> markers.
// 2. Append the wrapped text as a single .text block under `.role = .user`
//    so OpenAI-compat backends (e.g. DeepSeek) treat it as a user-side
//    observation instead of an assistant-prefix continuation.
pub fn addSystemEventObservation(self: *History, text: []const u8) !void {
    const wrapped = try std.fmt.allocPrint(self.alloc, prompts_mod.system_event_envelope_fmt, .{text});
    errdefer self.alloc.free(wrapped);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = wrapped };
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

pub fn addAssistantObservation(self: *History, text: []const u8) !void {
    const text_copy = try self.alloc.dupe(u8, text);
    errdefer self.alloc.free(text_copy);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    errdefer self.alloc.free(blocks);
    blocks[0] = .{ .text = text_copy };
    try self.msgs.append(self.alloc, .{ .role = .assistant, .content = blocks, .tier = .recent });
}

test "addSystemEventObservation appends a user-role system-event block" {
    const alloc = std.testing.allocator;
    var history = History.init(alloc);
    defer history.deinit();

    try history.addSystemEventObservation("retrying after transient error");
    try std.testing.expectEqual(@as(usize, 1), history.msgs.items.len);
    const msg = history.msgs.items[0];
    try std.testing.expectEqual(proto.Role.user, msg.role);
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    const text = msg.content[0].text;
    try std.testing.expect(std.mem.startsWith(u8, text, "<system-event>"));
    try std.testing.expect(std.mem.endsWith(u8, text, "</system-event>"));
    try std.testing.expect(std.mem.indexOf(u8, text, "retrying after transient error") != null);
}
