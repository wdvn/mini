//! Simple JSON object iterator for flat string-valued objects
//! (used to map mcp.json `env` entries onto HTTP request headers).

const std = @import("std");

pub const Kv = struct {
    key: []const u8,
    value: []const u8,
};

/// Iterate `"key":"value"` pairs of a flat JSON object string.
/// Values must be plain quoted strings (mcp.json env maps are).
pub const HttpHeaderIter = struct {
    obj: []const u8,
    idx: usize = 0,

    pub fn next(self: *HttpHeaderIter) ?Kv {
        var i = self.idx;
        while (i < self.obj.len) : (i += 1) {
            if (self.obj[i] != '"') continue;
            const key_start = i + 1;
            const key_end = std.mem.indexOfScalarPos(u8, self.obj, key_start, '"') orelse return null;
            const key = self.obj[key_start..key_end];
            i = key_end + 1;

            // Skip to value start (must be a quoted string).
            while (i < self.obj.len and self.obj[i] != '"') : (i += 1) {}
            if (i >= self.obj.len) return null;
            const val_start = i + 1;
            const val_end = std.mem.indexOfScalarPos(u8, self.obj, val_start, '"') orelse return null;
            const val = self.obj[val_start..val_end];
            self.idx = val_end + 1;
            return .{ .key = key, .value = val };
        }
        return null;
    }
};

test "HttpHeaderIter iterates flat string objects" {
    const iter = HttpHeaderIter{ .obj = "{\"Authorization\":\"Bearer tok\",\"X-A\":\"b\"}" };
    var count: usize = 0;
    var got_auth = false;
    var it = iter;
    while (it.next()) |kv| {
        count += 1;
        if (std.mem.eql(u8, kv.key, "Authorization") and std.mem.eql(u8, kv.value, "Bearer tok")) got_auth = true;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(got_auth);
}
