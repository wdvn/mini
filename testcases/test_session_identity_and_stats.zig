//! test_session_identity_and_stats.zig — Regression guards for mini#62 and mini#63.
//!
//! #62: `session_started.session_info.cwd` was a slice into a stack frame that
//!      had already returned, so the journalled value was uninitialised bytes and
//!      `std.json` emitted it as an array of numbers instead of a string.
//! #63: `session_diagnostics` implemented `operation="stats"` but the schema sent
//!      to the model only advertised list/detail/kill, so the operation was
//!      unreachable from a tool call.

const std = @import("std");
const testing = std.testing;
const mini = @import("mini");
const journal_mod = mini.journal_mod;
const tools_mod = mini.tools_mod;
const session_diag = mini.session_diagnostics;

/// Every operation `executeTool` dispatches on. Kept as a literal so the test
/// fails when a new branch is added without being advertised (this is exactly
/// how `stats` shipped unreachable).
const dispatched_operations = [_][]const u8{ "list", "detail", "kill", "stats" };

fn sessionDiagnosticsSchema() ![]const u8 {
    for (tools_mod.definitions) |td| {
        if (std.mem.eql(u8, td.name, "session_diagnostics")) {
            return td.input_schema_json;
        }
    }
    return error.SchemaNotFound;
}

// ── mini#63 ─────────────────────────────────────────────────────────────────

test "issue63: the schema advertises every operation the executor dispatches" {
    const alloc = testing.allocator;
    const schema = try sessionDiagnosticsSchema();

    // The model only ever sees this string; an operation missing here is
    // unreachable no matter what executeTool supports.
    try testing.expect(std.mem.indexOf(u8, schema, "\"enum\":[\"list\",\"detail\",\"kill\",\"stats\"]") != null);

    for (dispatched_operations) |op| {
        const quoted = try std.fmt.allocPrint(alloc, "\"{s}\"", .{op});
        defer alloc.free(quoted);
        // `"kill"]` appears in the enum list, and `"stats"` once; both must be
        // present as JSON string literals, which is what the model reads.
        try testing.expect(std.mem.indexOf(u8, schema, quoted) != null);
    }
}

test "issue63: the stats filters the executor parses are the ones advertised" {
    const alloc = testing.allocator;
    const schema = try sessionDiagnosticsSchema();

    // parseStatsFilter reads exactly these keys. Advertising a filter that the
    // executor ignores is as bad as hiding one it honours.
    for ([_][]const u8{ "since", "model", "tool", "project_hash" }) |key| {
        const quoted = try std.fmt.allocPrint(alloc, "\"{s}\"", .{key});
        defer alloc.free(quoted);
        try testing.expect(std.mem.indexOf(u8, schema, quoted) != null);
    }
}

test "issue63: operation=stats is dispatchable and does not report an invalid op" {
    const alloc = testing.allocator;

    // A store may be absent in a hermetic run; the contract under test is only
    // that `stats` is a KNOWN operation, i.e. the response is not the
    // "invalid operation" branch.
    const res = try session_diag.executeTool(alloc, testing.io, "{\"operation\":\"stats\"}");
    defer alloc.free(res);
    try testing.expect(std.mem.indexOf(u8, res, "invalid operation") == null);
}

// ── mini#62 ─────────────────────────────────────────────────────────────────

test "issue62: processCwd returns a slice into the caller's buffer, not a dead frame" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = journal_mod.ActJournal.processCwd(&buf);

    // Same storage as the caller's buffer => the value survives this frame and
    // the journal can serialise it later.
    try testing.expect(@intFromPtr(cwd.ptr) >= @intFromPtr(&buf));
    try testing.expect(@intFromPtr(cwd.ptr) < @intFromPtr(&buf) + buf.len);
    try testing.expect(cwd.len > 0);
    try testing.expect(std.unicode.utf8ValidateSlice(cwd));
}

test "issue62: session_started writes cwd as a JSON string, never a numeric array" {
    const alloc = testing.allocator;
    const io = testing.io;
    const path = "/tmp/mini_test_issue62_session_started.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try journal_mod.ActJournal.init(alloc, io, path);
    defer j.deinit();

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = journal_mod.ActJournal.processCwd(&buf);
    j.recordSessionStarted(io, .{
        .cwd = cwd,
        .backend = "adaptive",
        .model = "coding",
        .protocol = "responses",
        .mode = "single_shot",
    });

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    // The whole bug in one assertion: `"cwd":"/path"` (string) vs
    // `"cwd":[0,0,244,139]` (numeric array, unreadable by any SQL client).
    const expected = try std.fmt.allocPrint(alloc, "\"cwd\":\"{s}\"", .{cwd});
    defer alloc.free(expected);
    try testing.expect(std.mem.indexOf(u8, content, expected) != null);
    try testing.expect(std.mem.indexOf(u8, content, "\"cwd\":[") == null);
}

test "issue62: a non-UTF-8 cwd is replaced by '.', not emitted as a number array" {
    const alloc = testing.allocator;
    const io = testing.io;
    const path = "/tmp/mini_test_issue62_bad_utf8.jsonl";
    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(io, path) catch {};

    var j = try journal_mod.ActJournal.init(alloc, io, path);
    defer j.deinit();

    // Exactly the shape of the original corruption: uninitialised bytes reused
    // from a dead stack frame, which are not valid UTF-8.
    const corrupt = [_]u8{ 0, 0, 0, 0, 0xF4, 0x8B, 0xCC, 0x34 };
    j.recordSessionStarted(io, .{
        .cwd = &corrupt,
        .backend = "adaptive",
        .model = "coding",
        .protocol = "responses",
        .mode = "single_shot",
    });

    const content = try readWholeFile(alloc, io, path);
    defer alloc.free(content);

    try testing.expect(std.mem.indexOf(u8, content, "\"cwd\":\".\"") != null);
    try testing.expect(std.mem.indexOf(u8, content, "\"cwd\":[") == null);
    // The rest of the identity must survive untouched.
    try testing.expect(std.mem.indexOf(u8, content, "\"backend\":\"adaptive\"") != null);
}

fn readWholeFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const len = try file.length(io);
    const buf = try alloc.alloc(u8, @intCast(len));
    errdefer alloc.free(buf);
    const n = try file.readPositionalAll(io, buf, 0);
    return buf[0..n];
}
