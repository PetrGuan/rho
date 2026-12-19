//! JSON document transactions for user and project settings and the user-only trust store.
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const replace = @import("../platform/replace.zig");
const os = @import("../platform.zig");
const paths = @import("directory.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub fn object(a: Allocator, raw: Bytes) !Value {
    const v = try wire.parse(a, std.mem.cutPrefix(u8, raw, "\xef\xbb\xbf") orelse raw);
    if (v != .object) return error.InvalidDocument;
    return v;
}

pub fn load(a: Allocator, location: ?paths.Location, name: [:0]const u8) !Value {
    const empty: Value = .{ .object = .empty };
    const place = location orelse return empty;
    const dir = try place.open(false) orelse return empty;
    defer dir.close();
    return object(a, try dir.read(a, name) orelse return empty);
}

/// Always reread under the directory lock. Free the caller's arena after close, not before save.
pub const Edit = struct {
    directory: paths.Directory,
    target: replace.Target,
    data: Value,

    pub fn begin(a: Allocator, location: paths.Location, name: [:0]const u8) !Edit {
        const dir = try location.open(true) orelse return error.MissingStateDirectory;
        errdefer dir.close();
        try dir.lock();
        const target = try replace.Target.open(dir.root, name, true, &.{});
        errdefer target.close();
        const data: Value = if (target.original) |source| blk: {
            try dir.validate(source.info);
            if (dir.private) try os.requireNoAcl(source.fd);
            break :blk try object(a, try target.read(a, &.{}));
        } else .{ .object = .empty };
        return .{ .directory = dir, .target = target, .data = data };
    }
    pub fn close(self: Edit) void {
        self.target.close();
        self.directory.close();
    }
    pub fn save(self: Edit, a: Allocator) !void {
        const bytes = try wire.encode(a, self.data);
        const output = try std.mem.concat(a, u8, &.{ bytes, "\n" });
        // Two separately admissible documents can exceed the reader's token or byte budget together.
        _ = try object(a, output);
        const cancel: os.Cancel = .{};
        try self.target.commit(output, &cancel);
    }
};
