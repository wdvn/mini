//! Response/text parsing utilities for the agent loop.
//! Extracted from agent.zig: JS code-block extraction, XML tool-tag
//! conversion.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("../protocol.zig");
const json_mod = @import("../json.zig");
const utils = @import("../utils.zig");

pub fn extractJsCodeBlock(alloc: Allocator, text: []const u8) ?[]const u8 {
    var search_idx: usize = 0;
    while (search_idx < text.len) {
        const fence_pos = std.mem.indexOfPos(u8, text, search_idx, "```") orelse break;
        const tag_start = fence_pos + 3;
        var tag_end = tag_start;
        while (tag_end < text.len and text[tag_end] != '\n' and text[tag_end] != '\r') : (tag_end += 1) {}
        const lang = std.mem.trim(u8, text[tag_start..tag_end], " \t");

        // Check if language tag is javascript or js
        if (std.ascii.eqlIgnoreCase(lang, "js") or std.ascii.eqlIgnoreCase(lang, "javascript")) {
            var code_start = tag_end;
            if (code_start < text.len and text[code_start] == '\r') code_start += 1;
            if (code_start < text.len and text[code_start] == '\n') code_start += 1;

            if (std.mem.indexOfPos(u8, text, code_start, "```")) |end_pos| {
                const code = text[code_start..end_pos];
                const trimmed = std.mem.trim(u8, code, " \r\n\t");
                if (trimmed.len > 0) {
                    return alloc.dupe(u8, trimmed) catch null;
                }
            }
        }
        search_idx = tag_start;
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
    // PSEUDOCODE: Match known XML tag prefix at tag_start + 1 and find closing '>'.
    const tag_names = [_][]const u8{ "file_read", "glob", "grep", "bash", "file_write", "file_edit", "http_request" };
    var matched_tag: ?[]const u8 = null;
    for (tag_names) |tn| {
        if (std.mem.startsWith(u8, text[tag_start + 1 ..], tn)) {
            matched_tag = tn;
            break;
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
    }
}

/// Converts pseudo XML tool tags (<file_read>, <glob>, <grep>, <bash>, <file_write>) into mini.* JS code.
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
