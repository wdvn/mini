//! tools/image_attach.zig — Vision Loop-Back attachment tool.
//!
//! Implements `image_attach`, allowing the agent to attach local image files to
//! the current turn so multimodal backends inspect them on the next model call.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../core/json.zig");
const proto = @import("../core/protocol.zig");
const media_lib = @import("../lib/media.zig");

pub const ImageAttachConfig = struct {
    max_bytes: usize = 10 * 1024 * 1024,
    max_per_turn: u8 = 5,
};

pub const AttachResult = struct {
    path: []const u8,
    media_type: []const u8,
    bytes: usize,
    width: ?u32 = null,
    height: ?u32 = null,
    ok: bool = true,
    message: []const u8 = "",
};

var g_config: ImageAttachConfig = .{};
var g_attached_turn_images: std.ArrayList(proto.ImageBlock) = .empty;

pub fn setConfig(cfg: ImageAttachConfig) void {
    g_config = cfg;
}

pub fn getConfig() ImageAttachConfig {
    return g_config;
}

pub fn clearTurnAttachments(alloc: Allocator) void {
    // PSEUDOCODE: Free each queued image payload/MIME string and reset list to empty.
    for (g_attached_turn_images.items) |img| {
        alloc.free(img.data);
        alloc.free(img.media_type);
    }
    g_attached_turn_images.deinit(alloc);
    g_attached_turn_images = .empty;
}

pub fn getTurnAttachments() []const proto.ImageBlock {
    return g_attached_turn_images.items;
}

/// Tool handler for `image_attach`.
pub fn attachImageTool(alloc: Allocator, io: std.Io, input_json: []const u8) ![]u8 {
    // PSEUDOCODE:
    // 1. Parse required `path` field from tool input JSON.
    // 2. Delegate loading and validation to `attachImageDirect`.
    // 3. Format either error message or summary string for the agent.
    const path = (try json.findStringOwned(alloc, input_json, "path")) orelse
        return std.fmt.allocPrint(alloc, "Error: missing 'path' parameter for image_attach", .{});
    defer alloc.free(path);

    const res = attachImageDirect(alloc, io, path) catch |e| {
        return std.fmt.allocPrint(alloc, "Error attaching image: {s}", .{@errorName(e)});
    };
    defer {
        alloc.free(res.path);
        alloc.free(res.media_type);
        if (res.message.len > 0) alloc.free(res.message);
    }

    if (!res.ok) {
        return std.fmt.allocPrint(alloc, "Error: {s}", .{res.message});
    }

    return std.fmt.allocPrint(
        alloc,
        "Attached image: {s} ({s}, {d} bytes)",
        .{ res.path, res.media_type, res.bytes },
    );
}

/// Read, validate, and stage a local image file on the per-turn attachment queue.
pub fn attachImageDirect(alloc: Allocator, io: std.Io, path: []const u8) !AttachResult {
    // PSEUDOCODE:
    // 1. Reject if per-turn attachment limit has been reached.
    // 2. Read and validate image bytes/MIME via `media_lib.readImageFile`.
    // 3. Append ImageBlock to `g_attached_turn_images` and return AttachResult.
    if (g_attached_turn_images.items.len >= g_config.max_per_turn) {
        return AttachResult{
            .path = try alloc.dupe(u8, path),
            .media_type = try alloc.dupe(u8, ""),
            .bytes = 0,
            .ok = false,
            .message = try std.fmt.allocPrint(alloc, "Maximum image attachments per turn reached ({d})", .{g_config.max_per_turn}),
        };
    }

    const read_res = media_lib.readImageFile(alloc, io, path, .{ .max_bytes = g_config.max_bytes }) catch |e| {
        return AttachResult{
            .path = try alloc.dupe(u8, path),
            .media_type = try alloc.dupe(u8, ""),
            .bytes = 0,
            .ok = false,
            .message = try std.fmt.allocPrint(alloc, "Failed to read image file: {s}", .{@errorName(e)}),
        };
    };
    errdefer read_res.deinit(alloc);

    const img = proto.ImageBlock{
        .data = read_res.data,
        .media_type = try alloc.dupe(u8, read_res.media_type),
    };
    errdefer alloc.free(img.media_type);

    try g_attached_turn_images.append(alloc, img);

    return AttachResult{
        .path = try alloc.dupe(u8, path),
        .media_type = try alloc.dupe(u8, img.media_type),
        .bytes = img.data.len,
        .ok = true,
        .message = try alloc.dupe(u8, "Image attached successfully"),
    };
}
