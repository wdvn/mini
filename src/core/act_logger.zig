//! act_logger.zig — Act debug logger for session replay & diagnostics.
//! Stores detailed state for each Act in ~/.mini/acts/
//! to aid in reproduction, debugging, and incident analysis.

const std = @import("std");
const Allocator = std.mem.Allocator;
const proto = @import("protocol.zig");
const utils = @import("utils.zig");
const journal = @import("journal.zig");

pub const ActExecutionInfo = struct {
    exec_type: []const u8 = "none", // "codeact", "tool_call", "none"
    stdout: ?[]const u8 = null,
    return_value_json: ?[]const u8 = null,
    is_error: bool = false,
    duration_ms: u64 = 0,
    error_message: ?[]const u8 = null,
};

pub const ActLlmResponseInfo = struct {
    http_code: u32 = 0,
    stop_reason: []const u8 = "missing_terminal_event",
    generation_stop: []const u8 = "unknown",
    response_validity: []const u8 = "empty",
    agent_decision: []const u8 = "request_continuation",
    recovery_class: ?[]const u8 = null,
    attempt: usize = 1,
    text: ?[]const u8 = null,
    thinking: ?[]const u8 = null,
    js_code: ?[]const u8 = null,
    tool_calls: ?[]const proto.ToolUse = null,
    usage: proto.Usage = .{},
    raw_debug_info: ?[]const u8 = null,
    request_body: ?[]const u8 = null,
};

pub const ActSnapshotInfo = struct {
    path: []const u8,
    previous_content_hash: ?[]const u8 = null,
};

pub const ActDebugData = struct {
    session_pid: u32,
    act_id: usize,
    timestamp: i64,
    backend_name: []const u8,
    backend_model: []const u8,
    system_prompt: []const u8,
    messages_count: usize,
    input_messages: []const proto.Message,
    tool_definitions: []const proto.ToolDefinition,
    llm_response: ActLlmResponseInfo,
    execution: ActExecutionInfo,
    snapshots: []const ActSnapshotInfo,
};

pub const ActLogger = struct {
    alloc: Allocator,
    acts_dir: []const u8,
    acts_written: usize = 0,

    pub const default_max_act_files: usize = 100;
    pub const default_max_act_bytes: u64 = 100 * 1024 * 1024;
    pub const min_retained_act_files: usize = 5;
    pub const periodic_prune_interval: usize = 20;

    pub fn init(alloc: Allocator, io: std.Io, acts_dir: []const u8) !ActLogger {
        const path_dup = try alloc.dupe(u8, acts_dir);
        errdefer alloc.free(path_dup);

        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, path_dup) catch {};

        // Prune old acts during initialization
        pruneOldActs(alloc, io, path_dup);

        return .{
            .alloc = alloc,
            .acts_dir = path_dup,
        };
    }

    pub fn deinit(self: *ActLogger) void {
        self.alloc.free(self.acts_dir);
    }

    /// Threshold (bytes) above which inline base64 image payloads are redacted in act logs.
    pub const base64_redact_threshold: usize = 256;

    /// Replace large inline `data:image/<mime>;base64,<payload>` blobs with a
    /// compact byte-count marker so act debug files never bloat to tens of MB.
    pub fn redactBase64DataUrls(alloc: Allocator, raw: []const u8) ![]u8 {
        // PSEUDOCODE:
        // 1. Scan for "data:image/" occurrences.
        // 2. Verify ";base64," follows within 40 bytes and locate payload end.
        // 3. If payload length > base64_redact_threshold, emit "[omitted N bytes]".
        // 4. Otherwise copy verbatim.
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(alloc);
        const prefix = "data:image/";
        const sep = ";base64,";
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, raw, pos, prefix)) |found| {
            try out.appendSlice(alloc, raw[pos..found]);
            const mime_start = found + prefix.len;
            const search_end = @min(raw.len, mime_start + 40);
            const sep_rel = std.mem.indexOf(u8, raw[mime_start..search_end], sep) orelse {
                try out.appendSlice(alloc, prefix);
                pos = mime_start;
                continue;
            };
            const data_start = mime_start + sep_rel + sep.len;
            var data_end = data_start;
            while (data_end < raw.len) : (data_end += 1) {
                const c = raw[data_end];
                if (c == '"' or c == '\\' or c == ' ' or c == '\t' or c == '\r' or c == '\n') break;
            }
            const data_len = data_end - data_start;
            if (data_len > base64_redact_threshold) {
                try out.appendSlice(alloc, raw[found..data_start]);
                var marker_buf: [48]u8 = undefined;
                const marker = std.fmt.bufPrint(&marker_buf, "[omitted {d} bytes]", .{data_len}) catch "[omitted]";
                try out.appendSlice(alloc, marker);
            } else {
                try out.appendSlice(alloc, raw[found..data_end]);
            }
            pos = data_end;
        }
        try out.appendSlice(alloc, raw[pos..]);
        return out.toOwnedSlice(alloc);
    }

    /// Write detailed Act log to file ~/.mini/acts/act_<pid>_<act_id>_<attempt>.json
    pub fn logAct(self: *ActLogger, io: std.Io, data: ActDebugData) !void {
        var file_name_buf: [128]u8 = undefined;
        const file_name = std.fmt.bufPrint(&file_name_buf, "act_{d}_{d}_{d}.json", .{ data.session_pid, data.act_id, data.llm_response.attempt }) catch return;

        const full_path = try std.fs.path.join(self.alloc, &.{ self.acts_dir, file_name });
        defer self.alloc.free(full_path);

        var sanitized = data;

        // Redact large base64 image blocks inside input_messages (top-level .image
        // and native .tool_result.images) without mutating caller's history.
        var has_large_image = false;
        for (data.input_messages) |msg| {
            for (msg.content) |b| {
                switch (b) {
                    .image => |img| if (img.data.len > base64_redact_threshold) {
                        has_large_image = true;
                        break;
                    },
                    .tool_result => |tr| for (tr.images) |img| {
                        if (img.data.len > base64_redact_threshold) {
                            has_large_image = true;
                            break;
                        }
                    },
                    else => {},
                }
                if (has_large_image) break;
            }
            if (has_large_image) break;
        }

        var redacted_msgs: ?[]proto.Message = null;
        var temp_allocations = std.ArrayList([]u8).empty;
        var temp_block_slices = std.ArrayList([]proto.ContentBlock).empty;
        var temp_image_slices = std.ArrayList([]proto.ImageBlock).empty;
        defer {
            for (temp_allocations.items) |s| self.alloc.free(s);
            temp_allocations.deinit(self.alloc);
            for (temp_image_slices.items) |is| self.alloc.free(is);
            temp_image_slices.deinit(self.alloc);
            for (temp_block_slices.items) |bs| self.alloc.free(bs);
            temp_block_slices.deinit(self.alloc);
            if (redacted_msgs) |rm| self.alloc.free(rm);
        }

        if (has_large_image) {
            const msgs_copy = try self.alloc.alloc(proto.Message, data.input_messages.len);
            redacted_msgs = msgs_copy;
            for (data.input_messages, 0..) |msg, mi| {
                var msg_has_large = false;
                for (msg.content) |b| {
                    switch (b) {
                        .image => |img| if (img.data.len > base64_redact_threshold) {
                            msg_has_large = true;
                            break;
                        },
                        .tool_result => |tr| for (tr.images) |img| {
                            if (img.data.len > base64_redact_threshold) {
                                msg_has_large = true;
                                break;
                            }
                        },
                        else => {},
                    }
                    if (msg_has_large) break;
                }
                if (!msg_has_large) {
                    msgs_copy[mi] = msg;
                    continue;
                }
                const blocks_copy = try self.alloc.alloc(proto.ContentBlock, msg.content.len);
                try temp_block_slices.append(self.alloc, blocks_copy);
                for (msg.content, 0..) |b, bi| {
                    switch (b) {
                        .image => |img| {
                            if (img.data.len > base64_redact_threshold) {
                                const marker = try std.fmt.allocPrint(self.alloc, "[base64 omitted: {d} bytes]", .{img.data.len});
                                try temp_allocations.append(self.alloc, marker);
                                blocks_copy[bi] = .{ .image = .{ .data = marker, .media_type = img.media_type } };
                            } else {
                                blocks_copy[bi] = b;
                            }
                        },
                        .tool_result => |tr| {
                            var tr_has_large = false;
                            for (tr.images) |img| {
                                if (img.data.len > base64_redact_threshold) {
                                    tr_has_large = true;
                                    break;
                                }
                            }
                            if (!tr_has_large) {
                                blocks_copy[bi] = b;
                                continue;
                            }
                            const imgs_copy = try self.alloc.alloc(proto.ImageBlock, tr.images.len);
                            try temp_image_slices.append(self.alloc, imgs_copy);
                            for (tr.images, 0..) |img, ii| {
                                if (img.data.len > base64_redact_threshold) {
                                    const marker = try std.fmt.allocPrint(self.alloc, "[base64 omitted: {d} bytes]", .{img.data.len});
                                    try temp_allocations.append(self.alloc, marker);
                                    imgs_copy[ii] = .{ .data = marker, .media_type = img.media_type };
                                } else {
                                    imgs_copy[ii] = img;
                                }
                            }
                            var tr_copy = tr;
                            tr_copy.images = imgs_copy;
                            blocks_copy[bi] = .{ .tool_result = tr_copy };
                        },
                        else => blocks_copy[bi] = b,
                    }
                }
                var m_copy = msg;
                m_copy.content = blocks_copy;
                msgs_copy[mi] = m_copy;
            }
            sanitized.input_messages = msgs_copy;
        }

        // Redact large inline data:image/...;base64,... inside request_body.
        var redacted_req_body: ?[]u8 = null;
        defer if (redacted_req_body) |rb| self.alloc.free(rb);
        if (data.llm_response.request_body) |rb| {
            if (std.mem.indexOf(u8, rb, ";base64,") != null) {
                if (redactBase64DataUrls(self.alloc, rb)) |cleaned| {
                    redacted_req_body = cleaned;
                    sanitized.llm_response.request_body = cleaned;
                } else |_| {}
            }
        }

        var out_buf = std.ArrayList(u8).empty;
        defer out_buf.deinit(self.alloc);
        var aw = std.Io.Writer.Allocating.fromArrayList(self.alloc, &out_buf);

        try std.json.Stringify.value(sanitized, .{}, &aw.writer);
        try aw.writer.writeByte('\n');
        out_buf = aw.toArrayList();

        const cwd = std.Io.Dir.cwd();
        const file = try cwd.createFile(io, full_path, .{});
        defer file.close(io);

        try file.writeStreamingAll(io, out_buf.items);

        self.acts_written += 1;
        if (self.acts_written % periodic_prune_interval == 0) {
            pruneOldActs(self.alloc, io, self.acts_dir);
        }
    }

    /// Prune `act_*.json` files in the acts directory by count AND cumulative byte size,
    /// keeping the newest files by mtime (always retaining at least `min_retained_act_files`).
    // PSEUDOCODE:
    // 1. Resolve max_keep (MINI_ACTS_KEEP/MINI_ACT_KEEP) and max_bytes (MINI_ACTS_MAX_MB).
    // 2. Collect act_*.json entries with mtime_ns and byte size.
    // 3. Sort newest-first by mtime_ns.
    // 4. Delete entries past max_keep OR past max_bytes cumulative budget, keeping >= min_retained_act_files.
    pub fn pruneOldActs(alloc: Allocator, io: std.Io, dir_path: []const u8) void {
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        const max_keep = blk: {
            const s = utils.getEnvSlice("MINI_ACTS_KEEP") orelse utils.getEnvSlice("MINI_ACT_KEEP") orelse break :blk default_max_act_files;
            const v = std.fmt.parseInt(usize, s, 10) catch break :blk default_max_act_files;
            break :blk if (v == 0) default_max_act_files else v;
        };
        const max_bytes: u64 = blk: {
            const s = utils.getEnvSlice("MINI_ACTS_MAX_MB") orelse break :blk default_max_act_bytes;
            const mb = std.fmt.parseInt(u64, std.mem.trim(u8, s, " \t"), 10) catch break :blk default_max_act_bytes;
            break :blk if (mb == 0) default_max_act_bytes else mb * 1024 * 1024;
        };

        const Item = struct { name: []u8, mtime_ns: i96, size: u64 };
        var items: std.ArrayList(Item) = .empty;
        defer {
            for (items.items) |it_| alloc.free(it_.name);
            items.deinit(alloc);
        }

        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.startsWith(u8, entry.name, "act_") or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const name_dup = alloc.dupe(u8, entry.name) catch continue;
            const st = dir.statFile(io, entry.name, .{}) catch {
                alloc.free(name_dup);
                continue;
            };
            items.append(alloc, .{ .name = name_dup, .mtime_ns = st.mtime.nanoseconds, .size = st.size }) catch {
                alloc.free(name_dup);
                continue;
            };
        }

        if (items.items.len <= min_retained_act_files) return;

        // Sort descending by mtime (newest first)
        std.mem.sort(Item, items.items, {}, struct {
            fn lt(_: void, a: Item, b: Item) bool {
                return a.mtime_ns > b.mtime_ns;
            }
        }.lt);

        var total_bytes: u64 = 0;
        for (items.items, 0..) |item, idx| {
            total_bytes += item.size;
            const over_count = idx >= max_keep;
            const over_bytes = idx >= min_retained_act_files and total_bytes > max_bytes;
            if (over_count or over_bytes) {
                dir.deleteFile(io, item.name) catch {};
            }
        }
    }
};

test "ActLogger redacts large base64 images in helper and logAct output" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const b64_large = try alloc.alloc(u8, 4096);
    defer alloc.free(b64_large);
    @memset(b64_large, 'Q');

    const raw_json = try std.fmt.allocPrint(alloc, "{{\"image_url\":\"data:image/png;base64,{s}\",\"short\":\"data:image/png;base64,AAAA\"}}", .{b64_large});
    defer alloc.free(raw_json);

    const cleaned = try ActLogger.redactBase64DataUrls(alloc, raw_json);
    defer alloc.free(cleaned);
    try std.testing.expect(cleaned.len < 256);
    try std.testing.expect(std.mem.indexOf(u8, cleaned, "data:image/png;base64,[omitted 4096 bytes]") != null);
    try std.testing.expect(std.mem.indexOf(u8, cleaned, "data:image/png;base64,AAAA") != null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);

    var logger = try ActLogger.init(alloc, io, dir_path);
    defer logger.deinit();

    const blocks = [_]proto.ContentBlock{.{ .image = .{ .data = b64_large, .media_type = "image/png" } }};
    const msgs = [_]proto.Message{.{ .role = .user, .content = @constCast(&blocks) }};
    try logger.logAct(io, .{
        .session_pid = 42,
        .act_id = 1,
        .timestamp = 1700000000000,
        .backend_name = "adaptive",
        .backend_model = "test",
        .system_prompt = "sys",
        .messages_count = 1,
        .input_messages = &msgs,
        .tool_definitions = &.{},
        .llm_response = .{ .http_code = 200, .request_body = raw_json },
        .execution = .{},
        .snapshots = &.{},
    });

    const out_file = try std.fs.path.join(alloc, &.{ dir_path, "act_42_1_1.json" });
    defer alloc.free(out_file);
    const f = try std.Io.Dir.cwd().openFile(io, out_file, .{});
    defer f.close(io);
    const st = try f.stat(io);
    try std.testing.expect(st.size < 2048);

    const content = try alloc.alloc(u8, @intCast(st.size));
    defer alloc.free(content);
    const n = try utils.readAll(io, f, content);
    try std.testing.expect(std.mem.indexOf(u8, content[0..n], "[base64 omitted: 4096 bytes]") != null);
    try std.testing.expect(std.mem.indexOf(u8, content[0..n], "[omitted 4096 bytes]") != null);
}

test "ActLogger.logAct redacts large base64 inside tool_result.images" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const b64_large = try alloc.alloc(u8, 2048);
    defer alloc.free(b64_large);
    @memset(b64_large, 'R');

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);

    var logger = try ActLogger.init(alloc, io, dir_path);
    defer logger.deinit();

    const imgs = [_]proto.ImageBlock{.{ .data = b64_large, .media_type = "image/png" }};
    const blocks = [_]proto.ContentBlock{.{ .tool_result = .{
        .tool_use_id = "call_1",
        .content = "Image file: /tmp/a.png (image/png, 1024 bytes)",
        .is_error = false,
        .images = &imgs,
    } }};
    const msgs = [_]proto.Message{.{ .role = .user, .content = @constCast(&blocks) }};
    try logger.logAct(io, .{
        .session_pid = 99,
        .act_id = 2,
        .timestamp = 1700000000001,
        .backend_name = "adaptive",
        .backend_model = "test",
        .system_prompt = "sys",
        .messages_count = 1,
        .input_messages = &msgs,
        .tool_definitions = &.{},
        .llm_response = .{ .http_code = 200 },
        .execution = .{},
        .snapshots = &.{},
    });

    const out_file = try std.fs.path.join(alloc, &.{ dir_path, "act_99_2_1.json" });
    defer alloc.free(out_file);
    const f = try std.Io.Dir.cwd().openFile(io, out_file, .{});
    defer f.close(io);
    const st = try f.stat(io);
    try std.testing.expect(st.size < 2048);

    const content = try alloc.alloc(u8, @intCast(st.size));
    defer alloc.free(content);
    const n = try utils.readAll(io, f, content);
    try std.testing.expect(std.mem.indexOf(u8, content[0..n], "[base64 omitted: 2048 bytes]") != null);
    // Caller's original message must remain unmutated.
    try std.testing.expectEqual(@as(usize, 2048), blocks[0].tool_result.images[0].data.len);
}

test "ActLogger.pruneOldActs enforces cumulative byte cap while keeping min_retained_act_files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);

    // Create 7 act files (~200KB each = 1.4MB > 1MB cap) and set MINI_ACTS_MAX_MB=1.
    const payload = try alloc.alloc(u8, 200 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'a');

    for (0..7) |i| {
        const name = try std.fmt.allocPrint(alloc, "act_1_{d}_1.json", .{i});
        defer alloc.free(name);
        const f = try tmp.dir.createFile(io, name, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, payload);
        std.Io.sleep(io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
    }

    // Set env cap to 1MB via MINI_ACTS_MAX_MB (restore afterward).
    const em = @import("../main.zig").getEnvironMap() orelse return;
    const prev = em.get("MINI_ACTS_MAX_MB");
    defer {
        if (prev) |p| em.put("MINI_ACTS_MAX_MB", p) catch {} else _ = em.swapRemove("MINI_ACTS_MAX_MB");
    }
    try em.put("MINI_ACTS_MAX_MB", "1");

    ActLogger.pruneOldActs(alloc, io, dir_path);

    var remaining: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .file and std.mem.startsWith(u8, entry.name, "act_")) remaining += 1;
    }
    // 5 * 200KB = 1000KB <= 1MB; 6th & 7th exceed cap and must be pruned.
    try std.testing.expectEqual(@as(usize, 5), remaining);
}
