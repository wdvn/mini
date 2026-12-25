//! Response/text parsing utilities for the agent loop.
//! Extracted from agent.zig: JS code-block extraction, XML tool-tag
//! conversion.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../protocol.zig");
const json_mod = @import("../json.zig");
const utils = @import("../utils.zig");

const FenceClose = struct {
    line_start: usize,
    after_fence: usize,
};

/// Return true when a markdown fence language tag identifies executable CodeAct JS.
/// TypeScript tags are intentionally excluded because QuickJS cannot execute type syntax.
pub fn isCodeActLanguage(lang: []const u8) bool {
    // PSEUDOCODE: Match supported JS/CodeAct fence labels case-insensitively.
    return std.ascii.eqlIgnoreCase(lang, "js") or
        std.ascii.eqlIgnoreCase(lang, "javascript") or
        std.ascii.eqlIgnoreCase(lang, "codeact") or
        std.ascii.eqlIgnoreCase(lang, "node");
}

fn findClosingFenceLineStart(text: []const u8, start: usize, min_ticks: usize) ?FenceClose {
    // PSEUDOCODE:
    // 1. Walk line-by-line starting at `start`.
    // 2. Skip leading spaces/tabs and count consecutive backticks at the first non-whitespace byte.
    // 3. Return the line start and byte offset immediately after the fence when ticks >= min_ticks.
    var line_start: usize = start;
    while (line_start < text.len) {
        var p = line_start;
        while (p < text.len and (text[p] == ' ' or text[p] == '\t')) : (p += 1) {}
        var ticks: usize = 0;
        while (p + ticks < text.len and text[p + ticks] == '`') : (ticks += 1) {}
        if (ticks >= min_ticks) {
            return .{
                .line_start = line_start,
                .after_fence = p + ticks,
            };
        }
        const nl = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse break;
        line_start = nl + 1;
    }
    return null;
}

pub fn extractJsCodeBlock(alloc: Allocator, text: []const u8) ?[]const u8 {
    // PSEUDOCODE:
    // 1. Scan for opening backtick fences of length >= 3.
    // 2. Parse trimmed language label and advance past opening line terminator.
    // 3. Locate matching closing fence at line start so mid-line backticks do not truncate code.
    // 4. Return first non-empty CodeAct JS block; skip nested blocks inside non-JS fences.
    var search_idx: usize = 0;
    while (search_idx < text.len) {
        const fence_pos = std.mem.indexOfPos(u8, text, search_idx, "```") orelse break;
        var fence_len: usize = 0;
        while (fence_pos + fence_len < text.len and text[fence_pos + fence_len] == '`') : (fence_len += 1) {}
        const tag_start = fence_pos + fence_len;
        var tag_end = tag_start;
        while (tag_end < text.len and text[tag_end] != '\n' and text[tag_end] != '\r') : (tag_end += 1) {}
        const lang = std.mem.trim(u8, text[tag_start..tag_end], " \t");

        if (tag_end >= text.len) break;
        var code_start = tag_end;
        if (code_start < text.len and text[code_start] == '\r') code_start += 1;
        if (code_start < text.len and text[code_start] == '\n') code_start += 1;

        const closing = findClosingFenceLineStart(text, code_start, fence_len);
        if (isCodeActLanguage(lang)) {
            const close = closing orelse break;
            const code = text[code_start..close.line_start];
            const trimmed = std.mem.trim(u8, code, " \r\n\t");
            if (trimmed.len > 0) {
                return alloc.dupe(u8, trimmed) catch null;
            }
            search_idx = close.after_fence;
        } else {
            search_idx = if (closing) |close| close.after_fence else code_start;
        }
    }
    return null;
}

fn extractXmlAttr(tag_str: []const u8, attr_name: []const u8) ?[]const u8 {
    var search_buf: [64]u8 = undefined;
    const pat = std.fmt.bufPrint(&search_buf, "{s}=\"", .{attr_name}) catch return null;
    if (std.mem.indexOf(u8, tag_str, pat)) |start_idx| {
        const val_start = start_idx + pat.len;
        if (std.mem.indexOfPos(u8, tag_str, val_start, "\"")) |val_end| {
            return tag_str[val_start..val_end];
        }
    }
    const pat_sq = std.fmt.bufPrint(&search_buf, "{s}='", .{attr_name}) catch return null;
    if (std.mem.indexOf(u8, tag_str, pat_sq)) |start_sq| {
        const val_start = start_sq + pat_sq.len;
        if (std.mem.indexOfPos(u8, tag_str, val_start, "'")) |val_end| {
            return tag_str[val_start..val_end];
        }
    }
    return null;
}

fn findMatchedXmlTag(text: []const u8, tag_start: usize) ?struct { name: []const u8, str: []const u8, end: usize } {
    // PSEUDOCODE:
    // 1. Match known XML tag name at tag_start + 1.
    // 2. Require a valid tag-name boundary character so prefixes like <bash_script> do not match <bash>.
    // 3. Return tag slice through closing '>'.
    const tag_names = [_][]const u8{ "file_read", "glob", "grep", "bash", "file_write", "file_edit", "http_request" };
    var matched_tag: ?[]const u8 = null;
    for (tag_names) |tn| {
        if (std.mem.startsWith(u8, text[tag_start + 1 ..], tn)) {
            const after = tag_start + 1 + tn.len;
            if (after < text.len) {
                const c = text[after];
                if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '/' or c == '>') {
                    matched_tag = tn;
                    break;
                }
            }
        }
    }
    const tn = matched_tag orelse return null;
    const tag_end = std.mem.indexOfPos(u8, text, tag_start, ">") orelse return null;
    return .{
        .name = tn,
        .str = text[tag_start .. tag_end + 1],
        .end = tag_end + 1,
    };
}

fn emitJsForXmlTag(alloc: Allocator, js_buf: *utils.BufWriter, tag_name: []const u8, tag_str: []const u8) void {
    // PSEUDOCODE: Extract attributes for tag_name and emit formatted mini.* JavaScript calls.
    if (std.mem.eql(u8, tag_name, "file_read")) {
        const file_path = extractXmlAttr(tag_str, "file") orelse extractXmlAttr(tag_str, "path") orelse "";
        if (file_path.len > 0) {
            const escaped = json_mod.escape(alloc, file_path) catch return;
            defer alloc.free(escaped);
            js_buf.print("console.log('=== file_read: ' + \"{s}\" + ' ===');\nconsole.log(mini.read(\"{s}\"));\n", .{ escaped, escaped }) catch {};
        }
    } else if (std.mem.eql(u8, tag_name, "glob")) {
        const pattern = extractXmlAttr(tag_str, "pattern") orelse "*";
        const path = extractXmlAttr(tag_str, "path") orelse ".";
        const esc_pat = json_mod.escape(alloc, pattern) catch return;
        defer alloc.free(esc_pat);
        const esc_path = json_mod.escape(alloc, path) catch return;
        defer alloc.free(esc_path);
        js_buf.print("console.log('=== glob: ' + \"{s}\" + ' ===');\nconsole.log(JSON.stringify(mini.glob(\"{s}\", \"{s}\")));\n", .{ esc_pat, esc_pat, esc_path }) catch {};
    } else if (std.mem.eql(u8, tag_name, "grep")) {
        const pattern = extractXmlAttr(tag_str, "pattern") orelse "";
        const path = extractXmlAttr(tag_str, "path") orelse ".";
        const esc_pat = json_mod.escape(alloc, pattern) catch return;
        defer alloc.free(esc_pat);
        const esc_path = json_mod.escape(alloc, path) catch return;
        defer alloc.free(esc_path);
        js_buf.print("console.log('=== grep: ' + \"{s}\" + ' ===');\nconsole.log(JSON.stringify(mini.grep(\"{s}\", \"{s}\")));\n", .{ esc_pat, esc_pat, esc_path }) catch {};
    } else if (std.mem.eql(u8, tag_name, "bash")) {
        const cmd = extractXmlAttr(tag_str, "command") orelse extractXmlAttr(tag_str, "cmd") orelse "";
        if (cmd.len > 0) {
            const esc_cmd = json_mod.escape(alloc, cmd) catch return;
            defer alloc.free(esc_cmd);
            js_buf.print("console.log('=== bash: ' + \"{s}\" + ' ===');\nconst r = mini.sh(\"{s}\");\nconsole.log(r.stdout);\nif (r.stderr) console.log('stderr: ' + r.stderr);\n", .{ esc_cmd, esc_cmd }) catch {};
        }
    } else if (std.mem.eql(u8, tag_name, "file_write")) {
        const path = extractXmlAttr(tag_str, "path") orelse extractXmlAttr(tag_str, "file") orelse "";
        const content = extractXmlAttr(tag_str, "content") orelse "";
        if (path.len > 0) {
            const esc_path = json_mod.escape(alloc, path) catch return;
            defer alloc.free(esc_path);
            const esc_content = json_mod.escape(alloc, content) catch return;
            defer alloc.free(esc_content);
            js_buf.print("mini.write(\"{s}\", \"{s}\");\nconsole.log('file written: {s}');\n", .{ esc_path, esc_content, esc_path }) catch {};
        }
    } else if (std.mem.eql(u8, tag_name, "file_edit")) {
        const path = extractXmlAttr(tag_str, "path") orelse extractXmlAttr(tag_str, "file") orelse "";
        const old_str = extractXmlAttr(tag_str, "old_string") orelse extractXmlAttr(tag_str, "old_str") orelse extractXmlAttr(tag_str, "old") orelse "";
        const new_str = extractXmlAttr(tag_str, "new_string") orelse extractXmlAttr(tag_str, "new_str") orelse extractXmlAttr(tag_str, "new") orelse "";
        if (path.len > 0 and old_str.len > 0) {
            const esc_path = json_mod.escape(alloc, path) catch return;
            defer alloc.free(esc_path);
            const esc_old = json_mod.escape(alloc, old_str) catch return;
            defer alloc.free(esc_old);
            const esc_new = json_mod.escape(alloc, new_str) catch return;
            defer alloc.free(esc_new);
            js_buf.print("console.log(JSON.stringify(mini.patch(\"{s}\", \"{s}\", \"{s}\")));\n", .{ esc_path, esc_old, esc_new }) catch {};
        }
    } else if (std.mem.eql(u8, tag_name, "http_request")) {
        const url = extractXmlAttr(tag_str, "url") orelse "";
        const method = extractXmlAttr(tag_str, "method") orelse "GET";
        if (url.len > 0) {
            const esc_method = json_mod.escape(alloc, method) catch return;
            defer alloc.free(esc_method);
            const esc_url = json_mod.escape(alloc, url) catch return;
            defer alloc.free(esc_url);
            js_buf.print("console.log('=== http_request: ' + \"{s}\" + ' ' + \"{s}\" + ' ===');\nconsole.log(JSON.stringify(mini.http(\"{s}\", \"{s}\")));\n", .{ esc_method, esc_url, esc_method, esc_url }) catch {};
        }
    }
}

/// Converts pseudo XML tool tags (<file_read>, <glob>, <grep>, <bash>, <file_write>, <file_edit>, <http_request>) into mini.* JS code.
pub fn convertXmlToolTagsToJs(alloc: Allocator, text: []const u8) ?[]const u8 {
    // PSEUDOCODE:
    // 1. Scan text for XML tool tags.
    // 2. Emit corresponding mini.* JS calls into buffer.
    // 3. Return owned JS string or null if no tags matched.
    var js_buf = utils.BufWriter.init(alloc);
    errdefer js_buf.deinit();

    var has_tags = false;
    var pos: usize = 0;

    while (pos < text.len) {
        const tag_start = std.mem.indexOfPos(u8, text, pos, "<") orelse break;
        pos = tag_start + 1;

        const tag = findMatchedXmlTag(text, tag_start) orelse continue;
        pos = tag.end;
        has_tags = true;
        emitJsForXmlTag(alloc, &js_buf, tag.name, tag.str);
    }

    if (!has_tags or js_buf.list.items.len == 0) {
        js_buf.deinit();
        return null;
    }

    return js_buf.toOwnedSlice() catch null;
}

/// Searches for JavaScript code block in Assistant response
pub fn findJsCodeInResponse(alloc: Allocator, response: *const proto.Response) ?[]const u8 {
    for (response.content.items) |block| {
        switch (block) {
            .text => |t| {
                if (extractJsCodeBlock(alloc, t)) |code| return code;
            },
            else => {},
        }
    }
    for (response.content.items) |block| {
        switch (block) {
            .text => |t| {
                if (convertXmlToolTagsToJs(alloc, t)) |code| return code;
            },
            else => {},
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "extractJsCodeBlock handles languages, nested fences, and mid-line backticks" {
    const alloc = std.testing.allocator;

    const accepted = [_][]const u8{ "js", "javascript", "JS", "codeact", "node" };
    for (accepted) |lang| {
        const md = try std.fmt.allocPrint(alloc, "```{s}\nconsole.log(1);\n```", .{lang});
        defer alloc.free(md);
        const got = extractJsCodeBlock(alloc, md) orelse return error.TestUnexpectedResult;
        defer alloc.free(got);
        try std.testing.expectEqualStrings("console.log(1);", got);
    }

    try std.testing.expect(extractJsCodeBlock(alloc, "```ts\nconst x: number = 1;\n```") == null);
    try std.testing.expect(extractJsCodeBlock(alloc, "```typescript\nconst x: number = 1;\n```") == null);

    // Mid-line triple backticks inside JS literal do not truncate extraction.
    const midline = "```js\nconst s = \"```json {} ```\";\nconsole.log(s);\n```";
    const got_mid = extractJsCodeBlock(alloc, midline) orelse return error.TestUnexpectedResult;
    defer alloc.free(got_mid);
    try std.testing.expectEqualStrings("const s = \"```json {} ```\";\nconsole.log(s);", got_mid);

    // 4-backtick outer fence wraps inner 3-backtick lines.
    const four = "````js\nconst md = `\n```json\n{}\n```\n`;\nconsole.log(md);\n````";
    const got_four = extractJsCodeBlock(alloc, four) orelse return error.TestUnexpectedResult;
    defer alloc.free(got_four);
    try std.testing.expectEqualStrings("const md = `\n```json\n{}\n```\n`;\nconsole.log(md);", got_four);

    // Nested ```js inside a non-JS fence is skipped.
    const nested = "```markdown\n```js\nconsole.log('ignore');\n```\n```\n```js\nconsole.log('real');\n```";
    const got_nested = extractJsCodeBlock(alloc, nested) orelse return error.TestUnexpectedResult;
    defer alloc.free(got_nested);
    try std.testing.expectEqualStrings("console.log('real');", got_nested);
}

test "convertXmlToolTagsToJs supports file_edit, http_request, and enforces tag boundaries" {
    const alloc = std.testing.allocator;

    const js = convertXmlToolTagsToJs(alloc,
        \\<file_edit path="a.zig" old_string="old" new_string="new" />
        \\<http_request method="POST" url="https://example.com" />
    ) orelse return error.TestUnexpectedResult;
    defer alloc.free(js);
    try std.testing.expect(std.mem.indexOf(u8, js, "mini.patch(\"a.zig\", \"old\", \"new\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "mini.http(\"POST\", \"https://example.com\")") != null);

    try std.testing.expect(convertXmlToolTagsToJs(alloc, "<bash_script command=\"ls\"/>") == null);
}
