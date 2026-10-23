//! testcases/test_protocol_decisions.zig
//! Tests for decisions wire protocol adapter: request building, endpoint formatting, and parsing.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const protocols = mini.backends.protocols;

test "decisions endpoint path is /api/alpha/decisions" {
    try std.testing.expectEqualStrings("/api/alpha/decisions", protocols.decisions.endpoint_path);
}

test "decisions formatEndpointUrl resolves OpenRouter and generic paths" {
    var buf: [512]u8 = undefined;

    const openrouter_url = protocols.decisions.formatEndpointUrl("https://openrouter.ai/api/v1", &buf);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/alpha/decisions", openrouter_url);

    const generic_url = protocols.decisions.formatEndpointUrl("https://api.myproxy.com/v1", &buf);
    try std.testing.expectEqualStrings("https://api.myproxy.com/alpha/decisions", generic_url);
}

test "decisions buildRequestBody serializes valid state and questions" {
    const alloc = std.testing.allocator;

    const msgs = [_]proto.Message{.{
        .role = .user,
        .content = &.{.{ .text = "Evaluate project status" }},
    }};

    const body = try protocols.decisions.buildRequestBody(
        alloc,
        "inception/mercury-decide:free",
        "System prompt instructions",
        &msgs,
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"inception/mercury-decide:free\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"state\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"instructions\":\"System prompt instructions\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"query\":\"Evaluate project status\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"questions\":{") != null);
}

test "decisions processLine parses decisions JSON into response text" {
    const alloc = std.testing.allocator;
    var ctx = protocols.StreamCtx.init(alloc);
    defer ctx.deinit();

    const data_line = "data: {\"decisions\":{\"action\":\"final_answer\",\"actionable\":true}}";
    try protocols.decisions.processLine(&ctx, data_line, "inception/mercury-decide:free");

    try std.testing.expectEqual(true, ctx.terminal_event_received);
    try std.testing.expectEqual(proto.StopReason.end_turn, ctx.response.stop_reason);
    try std.testing.expect(ctx.response.content.items.len > 0);
    try std.testing.expectEqualStrings("text", @tagName(ctx.response.content.items[0]));
    try std.testing.expect(std.mem.indexOf(u8, ctx.response.content.items[0].text, "final_answer") != null);
}
