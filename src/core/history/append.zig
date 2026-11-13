//! history/append.zig — Message appending and truncation operations for History.

const std = @import("std");
const proto = @import("../protocol.zig");
const types = @import("types.zig");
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
                .tool_result => |tr| .{ .tool_result = .{
                    .tool_use_id = try self.alloc.dupe(u8, tr.tool_use_id),
                    .content = try self.alloc.dupe(u8, tr.content),
                    .is_error = tr.is_error,
                } },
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
                try list.append(self.alloc, .{ .tool_result = .{
                    .tool_use_id = tr_id,
                    .content = tr_content,
                    .is_error = tr.is_error,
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
    if (results.len == 0) return;
    const blocks = try self.alloc.alloc(proto.ContentBlock, results.len);
    for (results, 0..) |r, i| {
        blocks[i] = .{ .tool_result = .{
            .tool_use_id = try self.alloc.dupe(u8, r.tool_use_id),
            .content = try self.alloc.dupe(u8, r.content),
            .is_error = r.is_error,
        } };
    }
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

/// Appends tool execution results + attached loop-back images.
pub fn addToolResultsWithImages(self: *History, results: []const proto.ToolResult, images: []const proto.ImageBlock) !void {
    const total_blocks = results.len + images.len;
    if (total_blocks == 0) return;
    const blocks = try self.alloc.alloc(proto.ContentBlock, total_blocks);
    for (results, 0..) |r, i| {
        blocks[i] = .{ .tool_result = .{
            .tool_use_id = try self.alloc.dupe(u8, r.tool_use_id),
            .content = try self.alloc.dupe(u8, r.content),
            .is_error = r.is_error,
        } };
    }
    for (images, 0..) |img, j| {
        blocks[results.len + j] = .{ .image = .{
            .data = try self.alloc.dupe(u8, img.data),
            .media_type = try self.alloc.dupe(u8, img.media_type),
        } };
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
}

/// Appends a system error observation from Agent.
pub fn addSystemErrorObservation(self: *History, err_msg: []const u8) !void {
    const text_copy = try self.alloc.dupe(u8, err_msg);
    const blocks = try self.alloc.alloc(proto.ContentBlock, 1);
    blocks[0] = .{ .text = text_copy };
    // Must be .user so LLM can read as an observation
    try self.msgs.append(self.alloc, .{ .role = .user, .content = blocks, .tier = .recent });
}

/// Proactive observation aging (issue #4).
/// Masks old `tool_result` blocks whose content exceeds `threshold_lines` and
/// that fall outside the last `retention_turns` messages, replacing their body
/// with a concise summary. Non-tool messages and short outputs are left untouched.
///
/// PSEUDOCODE:
/// 1. If history shorter than retention window, no-op.
/// 2. Compute the start index of the retained tail (last `retention_turns` messages).
/// 3. For each message before that index, walk its content blocks.
/// 4. For each `.tool_result` whose content line count > threshold, rebuild the
///    content array with the body replaced by a summary marker.
pub fn maskOlderObservations(
    self: *History,
    retention_turns: usize,
    threshold_lines: usize,
) !void {
    if (self.msgs.items.len <= retention_turns) return;
    const cutoff = self.msgs.items.len - retention_turns;

    for (self.msgs.items[0..cutoff]) |*msg| {
        // Quick skip: no tool_result blocks with content to mask.
        var needs_rebuild = false;
        for (msg.content) |block| {
            if (block == .tool_result and block.tool_result.content.len > 0) {
                needs_rebuild = true;
                break;
            }
        }
        if (!needs_rebuild) continue;

        // Rebuild the content array, masking long tool_result bodies.
        const new_blocks = try self.alloc.alloc(proto.ContentBlock, msg.content.len);
        errdefer self.alloc.free(new_blocks);
        for (msg.content, 0..) |block, i| {
            if (block != .tool_result or block.tool_result.content.len == 0) {
                new_blocks[i] = block;
                continue;
            }
            var lines: usize = 1;
            for (block.tool_result.content) |c| {
                if (c == '\n') lines += 1;
            }
            if (lines <= threshold_lines) {
                new_blocks[i] = block;
                continue;
            }
            // Mask: free old body, replace with summary marker.
            var summary_buf: [128]u8 = undefined;
            const summary = std.fmt.bufPrint(
                &summary_buf,
                "[Output truncated: {d} lines omitted, {d} bytes — re-run or read source for full output]",
                .{ lines, block.tool_result.content.len },
            ) catch "[Output truncated: output too large]";
            const masked = try self.alloc.dupe(u8, summary);
            self.alloc.free(block.tool_result.content);
            new_blocks[i] = .{ .tool_result = .{
                .tool_use_id = block.tool_result.tool_use_id,
                .content = masked,
                .is_error = block.tool_result.is_error,
            } };
        }
        // Swap in the rebuilt array; release only the container (non-masked blocks
        // are shared by value; their owned slices are freed by History.deinit).
        self.alloc.free(msg.content);
        msg.content = new_blocks;
    }
}
