//! testcases/test_adaptive_client.zig
//! Tests for AdaptiveClient: initialization, protocol routing, header injection, and fallback.

const std = @import("std");
const mini = @import("mini");
const proto = mini.proto;
const provider = mini.backends.provider_mod;
const adaptive = @import("mini").backends.adaptive;

test "AdaptiveClient routes endpoints according to active protocol" {
    var buf: [512]u8 = undefined;

    // chat_completions
    const cc_url = adaptive.formatEndpointUrl("https://api.openai.com/v1", .chat_completions, &buf);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", cc_url);

    // responses
    const resp_url = adaptive.formatEndpointUrl("https://api.openai.com/v1", .responses, &buf);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", resp_url);

    // messages
    const msg_url = adaptive.formatEndpointUrl("https://api.anthropic.com/v1", .messages, &buf);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", msg_url);

    // decisions
    const dec_url = adaptive.formatEndpointUrl("https://openrouter.ai/api/v1", .decisions, &buf);
    try std.testing.expectEqualStrings("https://openrouter.ai/api/alpha/decisions", dec_url);
}

test "AdaptiveClient formats authentication headers correctly per protocol" {
    var buf: [512]u8 = undefined;

    // messages requires x-api-key
    const msg_hdr = adaptive.formatAuthHeader("Authorization", "sk-ant-test", .messages, &buf);
    try std.testing.expectEqualStrings("x-api-key: sk-ant-test", msg_hdr);

    // chat_completions uses Authorization: Bearer
    const cc_hdr = adaptive.formatAuthHeader("Authorization", "sk-openai-test", .chat_completions, &buf);
    try std.testing.expectEqualStrings("Authorization: Bearer sk-openai-test", cc_hdr);
}

test "AdaptiveClient auto-negotiation protocol fallback" {
    const alloc = std.testing.allocator;
    var client = adaptive.Client.initWithProvider(
        alloc,
        "https://openrouter.ai/api/v1",
        "sk-test",
        "Authorization",
        "deepseek/deepseek-chat",
        4096,
        .auto,
        "openrouter",
    );

    var active_proto = client.resolveActiveProtocol();
    try std.testing.expectEqual(provider.WireProtocol.responses, active_proto);

    // Decision model 400 error triggers fallback to .decisions
    const decision_err = "{\"error\":{\"message\":\"deepseek/deepseek-chat is a decisions model; use /api/alpha/decisions endpoint\"}}";
    const fell_back = client.checkProtocolFallback(&active_proto, client.profile, 400, decision_err, false);
    try std.testing.expectEqual(true, fell_back);
    try std.testing.expectEqual(provider.WireProtocol.decisions, active_proto);
    try std.testing.expectEqual(provider.WireProtocol.decisions, client.cached_protocol.?);
}
