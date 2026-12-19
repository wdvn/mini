//! testcases/test_protocol_messages.zig
//! Tests for messages wire protocol adapter: request building and Anthropic SSE event parsing.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const protocols = mini.backends.protocols;

test "messages endpoint path is /messages" {
    try std.testing.expectEqualStrings("/messages", protocols.messages.endpoint_path);
}

test "messages buildRequestBody formats Anthropic tools and system schema" {
    const alloc = std.testing.allocator;

    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_edit",
        .description = "Edit a file",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}",
    }};

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{.{ .text = "please edit file" }},
    }};

    const body = try protocols.messages.buildRequestBody(
        alloc,
        "claude-3-7-sonnet",
        4096,
        2048, // thinking_budget
        "System guidelines",
        &msgs,
        &tools,
    );
    defer alloc.free(body);

    // Verify Anthropic Messages API JSON format
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"claude-3-7-sonnet\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"budget_tokens\":2048") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"system\":[{\"type\":\"text\",\"text\":\"System guidelines\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"name\":\"mini_edit\",\"description\":\"Edit a file\",\"input_schema\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"messages\":[{\"role\":\"user\",\"content\":\"please edit file\"}]") != null);
}

test "messages processLine handles Anthropic content block deltas and message_stop" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.messages.processLine(&ctx, "event: content_block_delta");
    try protocols.messages.processLine(&ctx, "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello from Claude\"}}");

    try std.testing.expectEqual(false, ctx.terminal_event_received);

    try protocols.messages.processLine(&ctx, "event: message_delta");
    try protocols.messages.processLine(&ctx, "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}");

    try protocols.messages.processLine(&ctx, "event: message_stop");
    try protocols.messages.processLine(&ctx, "data: {\"type\":\"message_stop\"}");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(protocols.TerminalEventKind.response_completion, ctx.terminal_event_kind);
    try std.testing.expectEqual(proto.StopReason.end_turn, ctx.response.stop_reason);
}

test "messages buildRequestBody emits native multimodal content array in tool_result" {
    const alloc = std.testing.allocator;
    const imgs = [_]proto.ImageBlock{.{ .data = "iVBORw0KGgo=", .media_type = "image/png" }};
    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "toolu_1",
                .content = "Image file: /tmp/a.png (image/png, 8 bytes)",
                .is_error = false,
                .images = &imgs,
            } },
        },
    }};

    const body = try protocols.messages.buildRequestBody(
        alloc,
        "claude-3-7-sonnet",
        4096,
        null,
        "sys",
        &msgs,
        &.{},
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(
        u8,
        body,
        "{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\"Image file: /tmp/a.png (image/png, 8 bytes)\"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"iVBORw0KGgo=\"}}" ++
            "],\"is_error\":false}",
    ) != null);
}
