//! Response/text parsing utilities for the agent loop.
//! Extracted from agent.zig: JS code-block extraction, XML tool-tag
//! conversion, and Qwen/Hermes XML `<tool_call>` fallback parsing.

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

const ParsedXmlToolCall = struct {
    name: []u8,
    input_json: []u8,
};

fn stripOptionalQuotes(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len >= 2) {
        const first = trimmed[0];
        const last = trimmed[trimmed.len - 1];
        if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
            return trimmed[1 .. trimmed.len - 1];
        }
    }
    return trimmed;
}

fn sanitizeXmlToolName(raw: []const u8) ?[]const u8 {
    // PSEUDOCODE: Trim whitespace, strip optional matching quotes, and accept only [A-Za-z0-9_-]+.
    const name = stripOptionalQuotes(raw);
    if (name.len == 0) return null;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return null;
    }
    return name;
}

fn parseQwenFunctionCall(alloc: Allocator, inner: []const u8) !?ParsedXmlToolCall {
    // PSEUDOCODE:
    // 1. Locate `<function=NAME>` and validate NAME with sanitizeXmlToolName.
    // 2. Limit parameter scan to the region before `</function>` if present.
    // 3. Parse each `<parameter=KEY>VALUE` up to `</parameter>`, next `<parameter=`, or region end.
    // 4. Trim at most one boundary newline for closed tags (all trailing newlines for unclosed tags).
    // 5. Serialize collected string parameters into a JSON object.
    const fn_prefix = "<function=";
    const fn_start = std.mem.indexOf(u8, inner, fn_prefix) orelse return null;
    const fn_name_start = fn_start + fn_prefix.len;
    const fn_gt = std.mem.indexOfScalarPos(u8, inner, fn_name_start, '>') orelse return null;
    const tool_name = sanitizeXmlToolName(inner[fn_name_start..fn_gt]) orelse return null;

    const param_start = fn_gt + 1;
    const param_end = std.mem.indexOfPos(u8, inner, param_start, "</function>") orelse inner.len;
    const param_region = inner[param_start..param_end];

    var buf = utils.BufWriter.init(alloc);
    errdefer buf.deinit();
    try buf.writeByte('{');

    const p_prefix = "<parameter=";
    const p_close = "</parameter>";
    var cursor: usize = 0;
    var first = true;
    while (std.mem.indexOfPos(u8, param_region, cursor, p_prefix)) |p_start| {
        const key_start = p_start + p_prefix.len;
        const p_gt = std.mem.indexOfScalarPos(u8, param_region, key_start, '>') orelse break;
        const param_key = stripOptionalQuotes(param_region[key_start..p_gt]);
        if (param_key.len == 0) {
            cursor = p_gt + 1;
            continue;
        }

        const v_start = p_gt + 1;
        const close_pos = std.mem.indexOfPos(u8, param_region, v_start, p_close);
        const next_pos = std.mem.indexOfPos(u8, param_region, v_start, p_prefix);

        var v_end: usize = undefined;
        var closed = false;
        var next_cursor: usize = undefined;
        if (close_pos != null and (next_pos == null or close_pos.? < next_pos.?)) {
            v_end = close_pos.?;
            closed = true;
            next_cursor = close_pos.? + p_close.len;
        } else if (next_pos != null) {
            v_end = next_pos.?;
            closed = false;
            next_cursor = next_pos.?;
        } else {
            v_end = param_region.len;
            closed = false;
            next_cursor = param_region.len;
        }

        var val = param_region[v_start..v_end];
        if (std.mem.startsWith(u8, val, "\r\n")) {
            val = val[2..];
        } else if (std.mem.startsWith(u8, val, "\n")) {
            val = val[1..];
        }
        if (closed) {
            if (std.mem.endsWith(u8, val, "\r\n")) {
                val = val[0 .. val.len - 2];
            } else if (std.mem.endsWith(u8, val, "\n")) {
                val = val[0 .. val.len - 1];
            }
        } else {
            val = std.mem.trimEnd(u8, val, "\r\n");
        }

        const esc_key = try json_mod.escape(alloc, param_key);
        defer alloc.free(esc_key);
        const esc_val = try json_mod.escape(alloc, val);
        defer alloc.free(esc_val);

        if (!first) try buf.writeByte(',');
        first = false;
        try buf.print("\"{s}\":\"{s}\"", .{ esc_key, esc_val });
        cursor = next_cursor;
    }

    try buf.writeByte('}');

    const name_owned = try alloc.dupe(u8, tool_name);
    errdefer alloc.free(name_owned);
    const input_json = try buf.toOwnedSlice();
    return .{
        .name = name_owned,
        .input_json = input_json,
    };
}

fn parseHermesJsonToolCall(alloc: Allocator, inner_trimmed: []const u8) !?ParsedXmlToolCall {
    // PSEUDOCODE:
    // 1. Parse JSON object and validate its `name` field.
    // 2. Extract `arguments` (or `parameters`) as a JSON-object string (default `{}` when omitted/null).
    // 3. Return owned name and input_json, or null on invalid structure.
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, inner_trimmed, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    const name_val = parsed.value.object.get("name") orelse return null;
    if (name_val != .string) return null;
    const tool_name = sanitizeXmlToolName(name_val.string) orelse return null;

    const args_val_opt = parsed.value.object.get("arguments") orelse parsed.value.object.get("parameters");
    const input_json = if (args_val_opt) |args_val| switch (args_val) {
        .object => try std.json.Stringify.valueAlloc(alloc, args_val, .{}),
        .string => |s| blk: {
            if (!proto.isValidJsonObject(s)) return null;
            break :blk try alloc.dupe(u8, s);
        },
        .null => try alloc.dupe(u8, "{}"),
        else => return null,
    } else try alloc.dupe(u8, "{}");
    errdefer alloc.free(input_json);

    const name_owned = try alloc.dupe(u8, tool_name);
    return .{
        .name = name_owned,
        .input_json = input_json,
    };
}

fn parseXmlToolCallBlock(alloc: Allocator, inner: []const u8) !?ParsedXmlToolCall {
    // PSEUDOCODE: Dispatch to Qwen `<function=...>` parser or Hermes JSON parser based on inner payload.
    if (std.mem.indexOf(u8, inner, "<function=") != null) {
        return parseQwenFunctionCall(alloc, inner);
    }
    const trimmed = std.mem.trim(u8, inner, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "{")) {
        return parseHermesJsonToolCall(alloc, trimmed);
    }
    return null;
}

/// Extract Qwen3 XML (`<tool_call><function=...>`) and Hermes JSON-in-XML (`<tool_call>{...}</tool_call>`)
/// blocks from response `.text` content into `.tool_use` blocks when no native tool calls exist.
pub fn extractXmlToolCallsIntoResponse(response: *proto.Response) !usize {
    // PSEUDOCODE:
    // 1. Fast-path return 0 when response already contains native tool_use blocks.
    // 2. Scan each .text block while tracking markdown code-fence state so quoted examples are ignored.
    // 3. Parse closed `<tool_call>...</tool_call>` blocks into owned name + input_json entries.
    // 4. Strip extracted blocks from .text (removing empty blocks) and append .tool_use entries.
    // 5. Transfer ownership safely so errdefer frees only un-transferred items.
    for (response.content.items) |block| {
        if (block == .tool_use) return 0;
    }

    const alloc = response.allocator;
    const open_tag = "<tool_call>";
    const close_tag = "</tool_call>";

    var calls = std.ArrayListUnmanaged(ParsedXmlToolCall).empty;
    var transferred: usize = 0;
    errdefer {
        for (calls.items[transferred..]) |c| {
            alloc.free(c.name);
            alloc.free(c.input_json);
        }
        calls.deinit(alloc);
    }

    var idx: usize = 0;
    while (idx < response.content.items.len) {
        if (response.content.items[idx] != .text) {
            idx += 1;
            continue;
        }
        const text = response.content.items[idx].text;
        var stripped = utils.BufWriter.init(alloc);
        defer stripped.deinit();

        var extracted_in_block = false;
        var last_emit: usize = 0;
        var pos: usize = 0;
        var at_line_start = true;
        var in_fence = false;
        var open_fence_len: usize = 0;

        while (pos < text.len) {
            if (at_line_start) {
                var p = pos;
                while (p < text.len and (text[p] == ' ' or text[p] == '\t')) : (p += 1) {}
                var ticks: usize = 0;
                while (p + ticks < text.len and text[p + ticks] == '`') : (ticks += 1) {}
                if (ticks >= 3) {
                    if (!in_fence) {
                        in_fence = true;
                        open_fence_len = ticks;
                        pos = p + ticks;
                        at_line_start = false;
                        continue;
                    } else if (ticks >= open_fence_len) {
                        in_fence = false;
                        open_fence_len = 0;
                        pos = p + ticks;
                        at_line_start = false;
                        continue;
                    }
                }
            }

            if (!in_fence and std.mem.startsWith(u8, text[pos..], open_tag)) {
                const inner_start = pos + open_tag.len;
                const close_pos = std.mem.indexOfPos(u8, text, inner_start, close_tag) orelse {
                    pos = inner_start;
                    at_line_start = false;
                    continue;
                };
                const inner = text[inner_start..close_pos];
                const after_close = close_pos + close_tag.len;

                if (try parseXmlToolCallBlock(alloc, inner)) |parsed_call| {
                    errdefer {
                        alloc.free(parsed_call.name);
                        alloc.free(parsed_call.input_json);
                    }
                    try stripped.writeAll(text[last_emit..pos]);
                    try calls.append(alloc, parsed_call);
                    extracted_in_block = true;
                    last_emit = after_close;
                }
                pos = after_close;
                at_line_start = false;
                continue;
            }

            at_line_start = (text[pos] == '\n');
            pos += 1;
        }

        if (extracted_in_block) {
            try stripped.writeAll(text[last_emit..]);
            const trimmed = std.mem.trim(u8, stripped.list.items, " \t\r\n");
            if (trimmed.len == 0) {
                alloc.free(text);
                _ = response.content.orderedRemove(idx);
                continue;
            }
            const replacement = try alloc.dupe(u8, trimmed);
            alloc.free(text);
            response.content.items[idx] = .{ .text = replacement };
        }
        idx += 1;
    }

    for (calls.items, 0..) |c, i| {
        const id = try std.fmt.allocPrint(alloc, "xml_call_{d}", .{i});
        errdefer alloc.free(id);
        try response.content.append(alloc, .{ .tool_use = .{
            .id = id,
            .name = c.name,
            .input_json = c.input_json,
        } });
        transferred += 1;
    }

    const count = calls.items.len;
    calls.deinit(alloc);
    return count;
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

test "extractXmlToolCallsIntoResponse parses closed Qwen3 XML calls with prose" {
    const alloc = std.testing.allocator;
    var response = proto.Response.init(alloc);
    defer response.deinit();
    response.stop_reason = .end_turn;

    const sample =
        \\Tôi sẽ tìm kiếm các nguồn LLM token miễn phí nhé.
        \\
        \\<tool_call>
        \\<function=web_search>
        \\<parameter=query>
        \\free LLM API tokens China no credit card required 2025
        \\</parameter>
        \\<parameter=language>
        \\en
        \\</parameter>
        \\</function>
        \\</tool_call>
        \\<tool_call>
        \\<function=web_search>
        \\<parameter=query>
        \\通义千问 DeepSeek 免费API
        \\</parameter>
        \\<parameter=language>
        \\zh
        \\</parameter>
        \\</function>
        \\</tool_call>
    ;
    try response.content.append(alloc, .{ .text = try alloc.dupe(u8, sample) });

    const count = try extractXmlToolCallsIntoResponse(&response);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(proto.ResponseValidity.native_tool_calls, proto.classifyResponse(&response, false));
    try std.testing.expectEqualStrings("Tôi sẽ tìm kiếm các nguồn LLM token miễn phí nhé.", response.content.items[0].text);

    const tu0 = response.content.items[1].tool_use;
    try std.testing.expectEqualStrings("xml_call_0", tu0.id);
    try std.testing.expectEqualStrings("web_search", tu0.name);
    const q0 = (try json_mod.findStringOwned(alloc, tu0.input_json, "query")).?;
    defer alloc.free(q0);
    const l0 = (try json_mod.findStringOwned(alloc, tu0.input_json, "language")).?;
    defer alloc.free(l0);
    try std.testing.expectEqualStrings("free LLM API tokens China no credit card required 2025", q0);
    try std.testing.expectEqualStrings("en", l0);

    const tu1 = response.content.items[2].tool_use;
    try std.testing.expectEqualStrings("xml_call_1", tu1.id);
    try std.testing.expectEqualStrings("web_search", tu1.name);
    const q1 = (try json_mod.findStringOwned(alloc, tu1.input_json, "query")).?;
    defer alloc.free(q1);
    const l1 = (try json_mod.findStringOwned(alloc, tu1.input_json, "language")).?;
    defer alloc.free(l1);
    try std.testing.expectEqualStrings("通义千问 DeepSeek 免费API", q1);
    try std.testing.expectEqualStrings("zh", l1);
}

test "extractXmlToolCallsIntoResponse parses Qwen3 XML missing closing parameter and function tags" {
    const alloc = std.testing.allocator;
    var response = proto.Response.init(alloc);
    defer response.deinit();
    response.stop_reason = .end_turn;

    const sample =
        \\<tool_call>
        \\<function=web_search>
        \\<parameter=query>
        \\free LLM API tokens China
        \\
        \\<parameter=language>
        \\en
        \\
        \\</tool_call>
    ;
    try response.content.append(alloc, .{ .text = try alloc.dupe(u8, sample) });

    const count = try extractXmlToolCallsIntoResponse(&response);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 1), response.content.items.len);
    const tu = response.content.items[0].tool_use;
    try std.testing.expectEqualStrings("web_search", tu.name);
    const q = (try json_mod.findStringOwned(alloc, tu.input_json, "query")).?;
    defer alloc.free(q);
    const l = (try json_mod.findStringOwned(alloc, tu.input_json, "language")).?;
    defer alloc.free(l);
    try std.testing.expectEqualStrings("free LLM API tokens China", q);
    try std.testing.expectEqualStrings("en", l);
}

test "extractXmlToolCallsIntoResponse preserves codeact multiline indentation and quotes" {
    const alloc = std.testing.allocator;
    var response = proto.Response.init(alloc);
    defer response.deinit();
    response.stop_reason = .end_turn;

    const sample =
        \\<tool_call>
        \\<function=codeact>
        \\<parameter=code>
        \\if (true) {
        \\  console.log("hello \"world\"");
        \\}
        \\</parameter>
        \\</function>
        \\</tool_call>
    ;
    try response.content.append(alloc, .{ .text = try alloc.dupe(u8, sample) });

    const count = try extractXmlToolCallsIntoResponse(&response);
    try std.testing.expectEqual(@as(usize, 1), count);
    const tu = response.content.items[0].tool_use;
    try std.testing.expectEqualStrings("codeact", tu.name);
    try std.testing.expect(proto.isValidJsonObject(tu.input_json));
    const code = (try json_mod.findStringOwned(alloc, tu.input_json, "code")).?;
    defer alloc.free(code);
    try std.testing.expectEqualStrings("if (true) {\n  console.log(\"hello \\\"world\\\"\");\n}", code);
}

test "extractXmlToolCallsIntoResponse parses Hermes JSON calls and argument variants" {
    const alloc = std.testing.allocator;
    var response = proto.Response.init(alloc);
    defer response.deinit();
    response.stop_reason = .end_turn;

    const sample =
        \\<tool_call>{"name":"codeact","arguments":{"code":"console.log(1)"}}</tool_call>
        \\<tool_call>{"name":"bash","arguments":"{\"command\":\"ls\"}"}</tool_call>
        \\<tool_call>{"name":"tool_search"}</tool_call>
    ;
    try response.content.append(alloc, .{ .text = try alloc.dupe(u8, sample) });

    const count = try extractXmlToolCallsIntoResponse(&response);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(usize, 3), response.content.items.len);
    try std.testing.expectEqualStrings("codeact", response.content.items[0].tool_use.name);
    try std.testing.expectEqualStrings("{\"code\":\"console.log(1)\"}", response.content.items[0].tool_use.input_json);
    try std.testing.expectEqualStrings("bash", response.content.items[1].tool_use.name);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", response.content.items[1].tool_use.input_json);
    try std.testing.expectEqualStrings("tool_search", response.content.items[2].tool_use.name);
    try std.testing.expectEqualStrings("{}", response.content.items[2].tool_use.input_json);
}

test "extractXmlToolCallsIntoResponse ignores fenced, unclosed, and responses with native tool_use" {
    const alloc = std.testing.allocator;

    // Fenced example ignored.
    {
        var response = proto.Response.init(alloc);
        defer response.deinit();
        const text = "```xml\n<tool_call>{\"name\":\"bash\",\"arguments\":{}}</tool_call>\n```";
        try response.content.append(alloc, .{ .text = try alloc.dupe(u8, text) });
        try std.testing.expectEqual(@as(usize, 0), try extractXmlToolCallsIntoResponse(&response));
        try std.testing.expectEqualStrings(text, response.content.items[0].text);
    }

    // Unclosed <tool_call> ignored.
    {
        var response = proto.Response.init(alloc);
        defer response.deinit();
        const text = "<tool_call><function=bash><parameter=command>ls";
        try response.content.append(alloc, .{ .text = try alloc.dupe(u8, text) });
        try std.testing.expectEqual(@as(usize, 0), try extractXmlToolCallsIntoResponse(&response));
        try std.testing.expectEqualStrings(text, response.content.items[0].text);
    }

    // Existing native tool_use keeps response untouched.
    {
        var response = proto.Response.init(alloc);
        defer response.deinit();
        try response.content.append(alloc, .{ .tool_use = .{
            .id = try alloc.dupe(u8, "call_1"),
            .name = try alloc.dupe(u8, "bash"),
            .input_json = try alloc.dupe(u8, "{}"),
        } });
        try response.content.append(alloc, .{ .text = try alloc.dupe(u8, "<tool_call>{\"name\":\"codeact\",\"arguments\":{}}</tool_call>") });
        try std.testing.expectEqual(@as(usize, 0), try extractXmlToolCallsIntoResponse(&response));
        try std.testing.expectEqual(@as(usize, 2), response.content.items.len);
    }
}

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
