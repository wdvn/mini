//! testcases/test_wire_protocol.zig
//! Verification of WireProtocol parsing, canonical names, and short aliases.

const std = @import("std");
const mini = @import("mini");
const provider = mini.backends.provider_mod;

test "WireProtocol parses canonical wire names" {
    try std.testing.expectEqual(provider.WireProtocol.chat_completions, provider.WireProtocol.fromString("chat_completions"));
    try std.testing.expectEqual(provider.WireProtocol.responses, provider.WireProtocol.fromString("responses"));
    try std.testing.expectEqual(provider.WireProtocol.messages, provider.WireProtocol.fromString("messages"));
    try std.testing.expectEqual(provider.WireProtocol.decisions, provider.WireProtocol.fromString("decisions"));
    try std.testing.expectEqual(provider.WireProtocol.auto, provider.WireProtocol.fromString("auto"));
}

test "WireProtocol parses short aliases" {
    try std.testing.expectEqual(provider.WireProtocol.chat_completions, provider.WireProtocol.fromString("complete"));
    try std.testing.expectEqual(provider.WireProtocol.responses, provider.WireProtocol.fromString("response"));
    try std.testing.expectEqual(provider.WireProtocol.messages, provider.WireProtocol.fromString("message"));
    try std.testing.expectEqual(provider.WireProtocol.decisions, provider.WireProtocol.fromString("decision"));
}

test "WireProtocol toCanonicalName returns exact wire endpoint names" {
    try std.testing.expectEqualStrings("chat_completions", provider.WireProtocol.chat_completions.toCanonicalName());
    try std.testing.expectEqualStrings("responses", provider.WireProtocol.responses.toCanonicalName());
    try std.testing.expectEqualStrings("messages", provider.WireProtocol.messages.toCanonicalName());
    try std.testing.expectEqualStrings("decisions", provider.WireProtocol.decisions.toCanonicalName());
    try std.testing.expectEqualStrings("auto", provider.WireProtocol.auto.toCanonicalName());
}

test "WireProtocol fromString returns null on unknown input" {
    try std.testing.expectEqual(@as(?provider.WireProtocol, null), provider.WireProtocol.fromString("unknown_protocol"));
    try std.testing.expectEqual(@as(?provider.WireProtocol, null), provider.WireProtocol.fromString(""));
}
