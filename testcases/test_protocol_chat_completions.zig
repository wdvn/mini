//! testcases/test_protocol_chat_completions.zig
//! Tests for chat_completions wire protocol adapter: request building and SSE parsing.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const provider = mini.backends.provider_mod;
const protocols = @import("mini").backends.protocols;

test "chat_completions endpoint path is /chat/completions" {
    try std.testing.expectEqualStrings("/chat/completions", protocols.chat_completions.endpoint_path);
}

test "chat_completions buildRequestBody formats OpenAI functions schema" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("generic");

    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_bash",
        .description = "Run a shell command",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
    }};

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{.{ .text = "run ls" }},
    }};

    const body = try protocols.chat_completions.buildRequestBody(
        alloc,
        prof,
        "gpt-4o-mini",
        4096,
        false, // use_completion_tokens
        false, // disable_reasoning_effort
        null,  // reasoning_effort
        null,  // reasoning_max_tokens
        false, // disable_stream_options
        "System prompt",
        &msgs,
        &tools,
    );
    defer alloc.free(body);

    // Verify key JSON structures
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-4o-mini\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"type\":\"function\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"mini_bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "System prompt") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "run ls") != null);
}

test "chat_completions processLine handles text and [DONE]" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    const chunk = "data: {\"choices\":[{\"delta\":{\"content\":\"Hello world\"}}]}";
    try protocols.chat_completions.processLine(&ctx, chunk);

    try std.testing.expectEqual(false, ctx.terminal_event_received);

    const done_chunk = "data: [DONE]";
    try protocols.chat_completions.processLine(&ctx, done_chunk);

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(protocols.TerminalEventKind.done_marker, ctx.terminal_event_kind);
}

test "chat_completions buildRequestBody emits role=tool then user image_url for tool_result images" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("generic");
    const imgs = [_]proto.ImageBlock{.{ .data = "iVBORw0KGgo=", .media_type = "image/png" }};
    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{
            .{ .tool_result = .{
                .tool_use_id = "call_1",
                .content = "Image file: /tmp/a.png (image/png, 8 bytes)",
                .is_error = false,
                .images = &imgs,
            } },
        },
    }};

    const body = try protocols.chat_completions.buildRequestBody(
        alloc,
        prof,
        "gpt-4o-mini",
        4096,
        false,
        false,
        null,
        null,
        false,
        "sys",
        &msgs,
        &.{},
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(
        u8,
        body,
        "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"Image file: /tmp/a.png (image/png, 8 bytes)\"}," ++
            "{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgo=\"}}]}",
    ) != null);
}
