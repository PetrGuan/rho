//! JSON document transactions for user and project settings and the user-only trust store.
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const replace = @import("../platform/replace.zig");
const os = @import("../platform.zig");
const paths = @import("directory.zig");
const tree = @import("../platform/path.zig");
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

/// A missing root or missing policy is also part of the startup snapshot.
pub const Pin = struct {
    location: ?paths.Location = null,
    dir: ?paths.Directory = null,
    settings: ?std.c.Stat = null,
    trust: ?std.c.Stat = null,
    check_trust: bool = false,

    pub fn open(location: ?paths.Location, check_trust: bool) !Pin {
        const place = location orelse return .{};
        const dir = try place.open(false) orelse return .{ .location = place };
        errdefer dir.close();
        return .{ .location = place, .dir = dir, .settings = try tree.lookup(dir.root.fd, "settings.json"), .check_trust = check_trust, .trust = if (check_trust) try tree.lookup(dir.root.fd, "trust.json") else null };
    }
    pub fn close(self: *Pin) void {
        if (self.dir) |dir| dir.close();
        self.* = .{};
    }
    pub fn root(self: *const Pin) ?tree.Root {
        return if (self.dir) |dir| dir.root else null;
    }
    pub fn read(self: *const Pin, a: Allocator, name: [:0]const u8) !Value {
        const empty: Value = .{ .object = .empty };
        const dir = self.dir orelse return empty;
        return object(a, try dir.read(a, name) orelse return empty);
    }
    fn unchanged(before: ?std.c.Stat, after: ?std.c.Stat) bool {
        if (before == null or after == null) return before == null and after == null;
        return tree.sameFile(before.?, after.?) and before.?.size == after.?.size and std.meta.eql(before.?.mtime(), after.?.mtime()) and std.meta.eql(before.?.ctime(), after.?.ctime());
    }
    pub fn verify(self: *const Pin) !void {
        const location = self.location orelse return;
        const path = try std.posix.toPosixPath(location.name);
        const current = try tree.lookup(std.c.AT.FDCWD, &path);
        if (self.dir) |dir| {
            if (!tree.sameFile(try tree.stat(dir.root.fd), current orelse return error.ResourceRootsChanged)) return error.ResourceRootsChanged;
            if (!unchanged(self.settings, try tree.lookup(dir.root.fd, "settings.json"))) return error.ResourceRootsChanged;
            if (self.check_trust and !unchanged(self.trust, try tree.lookup(dir.root.fd, "trust.json"))) return error.ResourceRootsChanged;
        } else if (current != null) return error.ResourceRootsChanged;
    }
};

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
