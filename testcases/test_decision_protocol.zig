//! test_decision_protocol.zig — Unit & integration tests for Decision Model protocol support (Issue #1).
//!
//! Validates:
//!   1. Protocol enums (OpenAiProtocol, WireProtocol, ProtocolMode) parse "decisions" and "decision".
//!   2. URL endpoint formatting: /alpha/decisions for OpenRouter and /decisions for generic endpoints.
//!   3. Request body builder: buildDecisionsRequestBody emits valid JSON with model, state, questions.
//!   4. Response parsing: parseDecisionsResponse formats choices and decisions into clean agent output text.
//!   5. Auto-negotiation fallback: checkProtocolFallback detects "is a decisions model" 400 error and switches to .decisions.
//!   6. Error parser hint enrichment: error_parser appends hint when decision model error is detected.

const std = @import("std");
const mini = @import("mini");
const adaptive = mini.backends.adaptive;
const protocols = mini.backends.protocols;
const provider = mini.backends.provider_mod;
const config_types = mini.config_mod.types;
const proto = mini.proto;
const error_parser = mini.error_parser;

test "decision protocol: enum parsing for decisions and decision alias" {
    // OpenAiProtocol
    try std.testing.expectEqual(config_types.OpenAiProtocol.decisions, config_types.OpenAiProtocol.fromString("decisions"));
    try std.testing.expectEqual(config_types.OpenAiProtocol.decisions, config_types.OpenAiProtocol.fromString("decision"));
    try std.testing.expectEqual(config_types.OpenAiProtocol.chat_completions, config_types.OpenAiProtocol.fromString("chat_completions"));
    try std.testing.expectEqual(config_types.OpenAiProtocol.responses, config_types.OpenAiProtocol.fromString("responses"));

    // ProtocolMode in adaptive.zig / provider.WireProtocol
    try std.testing.expectEqual(provider.WireProtocol.decisions, provider.WireProtocol.fromString("decisions").?);
    try std.testing.expectEqual(provider.WireProtocol.decisions, provider.WireProtocol.fromString("decision").?);
    try std.testing.expectEqual(provider.WireProtocol.chat_completions, provider.WireProtocol.fromString("chat").?);
    try std.testing.expectEqual(provider.WireProtocol.responses, provider.WireProtocol.fromString("responses").?);
}

test "decision protocol: endpoint URL formatting" {
    var buf: [512]u8 = undefined;

    // OpenRouter /v1 style -> /alpha/decisions
    const openrouter_url = adaptive.formatEndpointUrl("https://openrouter.ai/api/v1", .decisions, &buf);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/alpha/decisions", openrouter_url);

    // Standard /v1 style -> /alpha/decisions
    const standard_url = adaptive.formatEndpointUrl("https://api.openai.com/v1", .decisions, &buf);
    try std.testing.expectEqualStrings("https://api.openai.com/alpha/decisions", standard_url);

    // Generic API base url -> /decisions
    const generic_url = adaptive.formatEndpointUrl("https://my-decision-proxy.local/api", .decisions, &buf);
    try std.testing.expectEqualStrings("https://my-decision-proxy.local/api/decisions", generic_url);

    // Alpha prefix base url -> /decisions
    const alpha_url = adaptive.formatEndpointUrl("https://openrouter.ai/api/alpha", .decisions, &buf);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/alpha/decisions", alpha_url);
}

test "decision protocol: buildDecisionsRequestBody serializes valid state and questions" {
    const alloc = std.testing.allocator;

    const blocks = [_]proto.ContentBlock{.{ .text = "Please examine repo state" }};
    const msgs = [_]proto.Message{.{ .role = .user, .content = &blocks }};

    const body = try protocols.decisions.buildRequestBody(
        alloc,
        "inception/mercury-decide:free",
        "You are an evaluator",
        &msgs,
    );
    defer alloc.free(body);

    // Verify contains expected keys
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"inception/mercury-decide:free\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"state\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"instructions\":\"You are an evaluator\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"query\":\"Please examine repo state\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"questions\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"action\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"actionable\":{") != null);

    // Verify valid JSON
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
}

test "decision protocol: parseDecisionsResponse formats decisions into readable output" {
    const alloc = std.testing.allocator;

    const raw_decisions =
        \\{
        \\  "decisions": {
        \\    "action": "final_answer",
        \\    "actionable": true
        \\  }
        \\}
    ;

    const filter = mini.backends.thinking_filter_mod.Filter{ .tags = .english_only };

    var ctx = protocols.StreamCtx{
        .alloc = alloc,
        .response = proto.Response.init(alloc),
        .adapter = null,
        .filter = filter,
        .text_cb = null,
        .think_cb = null,
        .line_buf = .empty,
        .tool_calls = .empty,
    };
    defer ctx.deinit();

    try protocols.decisions.parseDecisionsResponse(&ctx, raw_decisions, "inception/mercury-decide:free");

    try std.testing.expectEqual(@as(usize, 1), ctx.response.content.items.len);
    const content = ctx.response.content.items[0];
    try std.testing.expect(content == .text);
    try std.testing.expect(std.mem.indexOf(u8, content.text, "[Decision Model Output: inception/mercury-decide:free]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content.text, "- action: final_answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, content.text, "- actionable: true") != null);
    try std.testing.expectEqual(proto.StopReason.end_turn, ctx.response.stop_reason);
    try std.testing.expectEqual(proto.GenerationStop.natural_end, ctx.response.generation_stop);
}

test "decision protocol: auto-negotiation falls back on 400 'is a decisions model'" {
    const alloc = std.testing.allocator;

    var client = adaptive.Client.init(
        alloc,
        "https://openrouter.ai/api/v1",
        "test-key",
        "Authorization",
        "inception/mercury-decide:free",
        4096,
        .auto,
    );

    const prof = provider.ProviderProfile{
        .name = "generic",
        .protocol = .auto,
        .reasoning_field = .reasoning_content,
        .echo_policy = .drop,
        .thinking_tags = .none,
        .reasoning_param = .unsupported,
        .supports_stream_options = true,
        .use_completion_tokens = false,
    };

    var active_protocol: provider.WireProtocol = .chat_completions;
    const error_body =
        \\{"error":{"message":"inception/mercury-decide:free is a decisions model and cannot be used with the chat/completions endpoint. Use the /api/alpha/decisions endpoint instead.","code":400}}
    ;

    // Call checkProtocolFallback
    const should_retry = client.checkProtocolFallback(&active_protocol, prof, 400, error_body, false);

    try std.testing.expect(should_retry);
    try std.testing.expectEqual(provider.WireProtocol.decisions, active_protocol);
    try std.testing.expectEqual(provider.WireProtocol.decisions, client.cached_protocol.?);
}

test "decision protocol: error parser enriches error message with hint" {
    const alloc = std.testing.allocator;
    const raw_err =
        \\{"error":{"message":"inception/mercury-decide:free is a decisions model and cannot be used with the chat/completions endpoint. Use the /api/alpha/decisions endpoint instead.","code":"unsupported_endpoint"}}
    ;

    const info = try error_parser.parseError(alloc, 400, raw_err);
    defer {
        alloc.free(info.message);
        if (info.code) |c| alloc.free(c);
        if (info.raw_snippet) |r| alloc.free(r);
    }

    try std.testing.expect(std.mem.indexOf(u8, info.message, "(Hint: Use OPENAI_PROTOCOL=decisions or OPENAI_PROTOCOL=auto)") != null);
}
