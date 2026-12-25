//! Verify that executeTool runs codeact tool calls from JSON payload successfully.

const std = @import("std");
const registry = @import("mini").tools_mod;

test "codeact as native tool: codeact in registry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // Verify codeact definition exists in built-in definitions
    var found_def = false;
    for (registry.definitions) |td| {
        if (std.mem.eql(u8, td.name, "codeact")) {
            found_def = true;
            try std.testing.expect(std.mem.indexOf(u8, td.description, "CodeAct") != null);
            break;
        }
    }
    try std.testing.expect(found_def);

    // Test executeTool with codeact
    const input_json =
        \\{"code":"console.log('Hello from codeact native tool'); 10 + 20;"}
    ;

    const output = try registry.executeTool(alloc, io, "codeact", input_json);
    defer alloc.free(output);

    try std.testing.expect(std.mem.indexOf(u8, output, "[CodeAct Execution Output]") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Hello from codeact native tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "30") != null);
}

test "codeact as native tool: unescapes JSON quotes and newlines" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const input_json =
        \\{"code":"const msg = \"hello\\nworld\";\nconsole.log(msg);\n1 + 2;"}
    ;

    const res = try registry.executeToolDetailed(alloc, io, "codeact", input_json);
    defer alloc.free(res.output);

    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "hello\nworld") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "3") != null);
}

