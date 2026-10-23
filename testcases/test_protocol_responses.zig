//! testcases/test_protocol_responses.zig
//! Tests for responses wire protocol adapter: request building and SSE event parsing.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const provider = mini.backends.provider_mod;
const protocols = mini.backends.protocols;

test "responses endpoint path is /responses" {
    try std.testing.expectEqualStrings("/responses", protocols.responses.endpoint_path);
}

test "responses buildRequestBody formats OpenAI Responses API input and tool schema" {
    const alloc = std.testing.allocator;
    const prof = provider.getProfile("openai");

    const tools = [_]proto.ToolDefinition{.{
        .name = "mini_search",
        .description = "Search codebase",
        .input_schema_json = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}}}",
    }};

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{.{ .text = "search for main" }},
    }};

    const body = try protocols.responses.buildRequestBody(
        alloc,
        prof,
        "gpt-5.6-terra",
        4096,
        false, // disable_reasoning_effort
        "high", // reasoning_effort
        null,  // reasoning_max_tokens
        "Instructions",
        &msgs,
        &tools,
    );
    defer alloc.free(body);

    // Verify Responses API JSON format
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"gpt-5.6-terra\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"effort\":\"high\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"instructions\":\"Instructions\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"type\":\"function\",\"name\":\"mini_search\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"input\":[{\"role\":\"user\",\"content\":\"search for main\"}]") != null);
}

test "responses processLine handles event and data lines" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    try protocols.responses.processLine(&ctx, "event: response.text.delta");
    try protocols.responses.processLine(&ctx, "data: {\"delta\":\"Hello responses!\"}");

    try std.testing.expectEqual(false, ctx.terminal_event_received);

    try protocols.responses.processLine(&ctx, "event: response.done");
    try protocols.responses.processLine(&ctx, "data: {\"response\":{\"status\":\"completed\"}}");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(protocols.TerminalEventKind.response_completion, ctx.terminal_event_kind);
}
