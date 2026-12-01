//! test_tool_search_ranking.zig — Regression tests for `tool_search` discovery.
//!
//! Covers two defects reported together:
//!   1. (issue #56) Ranking only by name when several tools tie on score makes
//!      the `limit` cap evict the strongest match. With the real Parallel MCP
//!      tool set, searching "web search" returned every sibling *except*
//!      `websearch__web_search`, because `web_search` sorts last alphabetically
//!      among the 11 candidates that all scored 80.
//!   2. (issue #57) `limit` is declared `"type":"integer"` in the schema but was
//!      read with a string reader, so it was silently ignored and stayed 10.

const std = @import("std");
const mini = @import("mini");
const tools_mod = mini.tools_mod;
const mcp_mod = mini.mcp_mod;

/// Build an MCP manager holding exactly the sibling tools that reproduced the
/// eviction: 7 `websearch__*` tools plus the memory/obscura search tools that
/// share the `search` token. Every one of them scores 80 for "web search".
fn makeMirrorMcp(alloc: std.mem.Allocator) !*mcp_mod.McpClientManager {
    const siblings = [_][]const u8{
        "web_search",      "web_fetch",    "web_decisions", "find_verticals",
        "search_vertical", "image_search", "send_feedback", "web_extract",
        "web_answer",      "web_news",
    };

    const mgr = try alloc.create(mcp_mod.McpClientManager);
    mgr.* = mcp_mod.McpClientManager.init(alloc);
    errdefer mgr.deinit();

    const server = try mgr.servers.addOne(alloc);
    server.* = .{
        .alloc = alloc,
        .name = "websearch",
        .tools = .empty,
    };

    for (siblings) |tool_name| {
        try server.tools.append(alloc, .{
            .server_name = server.name,
            .tool_name = tool_name,
            .prefixed_name = try std.fmt.allocPrint(alloc, "websearch__{s}", .{tool_name}),
            .description = "Web search sibling tool.",
            .input_schema_json = "{\"type\":\"object\",\"properties\":{}}",
        });
    }
    return mgr;
}

/// The manager and every string in it are arena-allocated by the caller, so
/// cleanup is the arena's job. Manually freeing here is what corrupted the
/// bench earlier: `server.name` is a string literal, and `alloc.free` on a
/// literal poisons the allocator for every later test in the same process.
fn freeMirrorMcp(mgr: *mcp_mod.McpClientManager) void {
    _ = mgr;
}

fn resetState() void {
    tools_mod.setPolicy(null, null);
    tools_mod.setMcpManager(null);
    tools_mod.setDeferredToolsEnabled(true);
    tools_mod.resetPromotedTools();
}

/// Count the tool objects in a `tool_search` JSON array response, and report
/// whether a given name is present.
fn countResults(payload: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, payload, i, "\"name\":\"")) |pos| {
        n += 1;
        i = pos + 8;
    }
    return n;
}

test "issue57: integer limit is honoured instead of being silently ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    resetState();
    const mgr = try makeMirrorMcp(alloc);
    defer freeMirrorMcp(mgr);
    tools_mod.setMcpManager(mgr);

    // 10 candidates exist, so a broken limit (always 10) and a working limit of
    // 3 are distinguishable.
    const out3 = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web","limit":3}
    );
    defer alloc.free(out3);
    try std.testing.expectEqual(@as(usize, 3), countResults(out3));

    // Omitting the field still defaults to 10.
    tools_mod.resetPromotedTools();
    const out_default = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web"}
    );
    defer alloc.free(out_default);
    try std.testing.expectEqual(@as(usize, 10), countResults(out_default));

    // A string-encoded limit must not crash; it falls back to the default.
    tools_mod.resetPromotedTools();
    const out_str = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web","limit":"3"}
    );
    defer alloc.free(out_str);
    try std.testing.expectEqual(@as(usize, 10), countResults(out_str));

    tools_mod.setMcpManager(null);
}

test "issue57: a huge limit is clamped, not forwarded blindly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    resetState();
    const mgr = try makeMirrorMcp(alloc);
    defer freeMirrorMcp(mgr);
    tools_mod.setMcpManager(mgr);

    // 10 candidates < ceiling, so the clamp is not observable in the count;
    // assert the response is still well-formed and complete instead.
    const out = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web","limit":100000}
    );
    defer alloc.free(out);
    try std.testing.expect(countResults(out) <= 10);
    try std.testing.expect(std.mem.startsWith(u8, out, "["));

    tools_mod.setMcpManager(null);
}

test "issue56: the best two-token match survives the cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    resetState();
    const mgr = try makeMirrorMcp(alloc);
    defer freeMirrorMcp(mgr);
    tools_mod.setMcpManager(mgr);

    // Exactly the reported reproducer: every sibling ties on score, and
    // `web_search` sorts last among them. It must still be returned.
    const out = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web search","limit":10}
    );
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "\"name\":\"websearch__web_search\"") != null);
    // It must not merely appear — it must rank ahead of the one-token matches.
    const best_pos = std.mem.indexOf(u8, out, "\"name\":\"websearch__web_search\"").?;
    const lone_pos = std.mem.indexOf(u8, out, "\"name\":\"websearch__web_fetch\"").?;
    try std.testing.expect(best_pos < lone_pos);

    tools_mod.setMcpManager(null);
}

test "issue56: a two-token match outranks a one-token match when capped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    resetState();
    const mgr = try makeMirrorMcp(alloc);
    defer freeMirrorMcp(mgr);
    tools_mod.setMcpManager(mgr);

    // Tight cap: only the top entry survives, so the ranking decides alone.
    const out = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"web search","limit":1}
    );
    defer alloc.free(out);

    try std.testing.expectEqual(@as(usize, 1), countResults(out));
    try std.testing.expect(std.mem.indexOf(u8, out, "\"name\":\"websearch__web_search\"") != null);

    tools_mod.setMcpManager(null);
}

test "tool_search reports an already-promoted match instead of a bogus no_match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    resetState();
    const mgr = try makeMirrorMcp(alloc);
    defer freeMirrorMcp(mgr);
    tools_mod.setMcpManager(mgr);

    // A query with exactly one candidate: the first call promotes it and leaves
    // nothing hidden that still matches.
    const first = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"feedback","limit":5}
    );
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"name\":\"websearch__send_feedback\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"input_schema\"") != null);

    // Repeating the same query must not answer "no_match": the tool exists and
    // the model can already call it, it simply has nothing left to materialize.
    const again = try tools_mod.executeTool(alloc, mini.g_io, "tool_search",
        \\{"query":"feedback","limit":5}
    );
    defer alloc.free(again);
    try std.testing.expect(std.mem.indexOf(u8, again, "\"no_match\":true") == null);
    try std.testing.expect(std.mem.indexOf(u8, again, "\"already_visible\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, again, "websearch__send_feedback") != null);

    tools_mod.setMcpManager(null);
}
