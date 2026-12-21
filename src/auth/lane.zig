//! Advisory per-provider lock. Never unlink it: another process may be waiting on this inode.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const dirs = @import("../store/directory.zig");
const Allocator = std.mem.Allocator;

pub const Lane = struct {
    dir: dirs.Directory,
    name: [:0]const u8,
    fd: c_int,
    pending: bool,
    credentials: tree.CredentialFiles,
    arena: Allocator,

    pub fn acquire(a: Allocator, dir: dirs.Directory, location: dirs.Location, id: []const u8, create: bool, cancel: *const os.Cancel) !Lane {
        const name = try a.printSentinel(".auth-{s}.lock", .{id}, 0);
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const credentials = try dirs.credentialFiles(a, try os.cwd(&buf), location);
        try credentials.checkWrite(a, dir.root, name, cancel);
        if (try tree.lookup(dir.root.fd, name.ptr)) |old| try dir.validate(old);
        try cancel.check();
        const fd = try std.posix.openatZ(dir.root.fd, name.ptr, .{ .ACCMODE = if (create) .RDWR else .RDONLY, .CREAT = create, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0o600);
        errdefer _ = c.close(fd);
        try dirs.Directory.lockFd(fd, cancel);
        const result = Lane{ .dir = dir, .name = name, .fd = fd, .pending = (try tree.stat(fd)).size == 1, .credentials = credentials, .arena = a };
        try result.verify();
        return result;
    }
    pub fn close(self: Lane) void {
        _ = c.close(self.fd);
    }
    pub fn verify(self: *const Lane) !void {
        const root = self.dir.root;
        try root.verify();
        if ((try os.requireWriteDirectory(root.fd)).mode & 0o077 != 0) return error.UnsafeStateDirectory;
        const info = try tree.stat(self.fd);
        if (!tree.sameFile(info, try tree.lookup(root.fd, self.name.ptr) orelse return error.FileChanged)) return error.FileChanged;
        try self.dir.validate(info);
        try os.requireNoAcl(self.fd);
        if (info.size != @as(i64, @intFromBool(self.pending))) return error.InvalidCredentialLock;
        if (self.pending) {
            var byte: [1]u8 = undefined;
            if (c.pread(self.fd, &byte, 1, 0) != 1 or byte[0] != 0) return error.InvalidCredentialLock;
        }
        try self.credentials.exclude(info);
    }
    /// Zero or one NUL byte. No digest or credential material is stored in the lock.
    pub fn mark(self: *Lane, pending: bool) !void {
        try self.verify();
        if (c.ftruncate(self.fd, @intFromBool(pending)) != 0) return error.RotationMarkerFailed;
        self.pending = pending;
        while (c.fsync(self.fd) != 0) {
            if (c.errno(-1) != .INTR) return error.RotationMarkerFailed;
        }
        try self.verify();
    }
};
