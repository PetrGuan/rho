//! macOS: stage next to the destination. Never truncate the original, even on a short write.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const tree = @import("path.zig");
const Bytes = []const u8;

fn stat(fd: c_int) !c.Stat {
    var info: c.Stat = undefined;
    if (c.fstat(fd, &info) != 0) return error.StatFailed;
    return info;
}

fn lookup(dir: c_int, name: [*:0]const u8) !?c.Stat {
    var info: c.Stat = undefined;
    if (c.fstatat(dir, name, &info, c.AT.SYMLINK_NOFOLLOW) == 0) return info;
    return switch (c.errno(-1)) {
        .NOENT => null,
        .ACCES, .PERM => error.AccessDenied,
        else => error.StatFailed,
    };
}

fn sameFile(a: c.Stat, b: c.Stat) bool {
    return a.dev == b.dev and a.ino == b.ino;
}

fn sameVersion(a: c.Stat, b: c.Stat, renamed: bool) bool {
    return sameFile(a, b) and a.nlink == b.nlink and a.size == b.size and a.mode == b.mode and
        a.uid == b.uid and a.gid == b.gid and a.flags == b.flags and std.meta.eql(a.mtime(), b.mtime()) and
        (renamed or std.meta.eql(a.ctime(), b.ctime()));
}

pub const Root = struct {
    fd: c_int,
    cwd: Bytes,

    pub fn launch(cwd: Bytes) !Root {
        // Open the actual launch directory, not a possible replacement at getcwd()'s path.
        const root: Root = .{ .cwd = cwd, .fd = try std.posix.openat(c.AT.FDCWD, ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) };
        errdefer root.close();
        try root.verify();
        return root;
    }

    pub fn close(self: Root) void {
        _ = c.close(self.fd);
    }

    pub fn verify(self: Root) !void {
        if (!std.fs.path.isAbsolute(self.cwd) or std.mem.findScalar(u8, self.cwd, 0) != null) return error.BadPathName;
        const z = try std.posix.toPosixPath(self.cwd);
        const now = try lookup(c.AT.FDCWD, &z) orelse return error.ProjectChanged;
        if (!sameFile(try stat(self.fd), now)) return error.ProjectChanged;
    }
};

const Source = struct { fd: c_int, info: c.Stat };

pub const Target = struct {
    root: Root,
    name: Bytes,
    parent: tree.Parent,
    original: ?Source,

    pub fn open(root: Root, name: Bytes, create: bool, cancel: *const os.Cancel) !Target {
        const parent = try tree.Parent.open(root.fd, name, create, cancel);
        errdefer parent.close();
        const z = try std.posix.toPosixPath(parent.leaf);
        var target: Target = .{ .root = root, .name = name, .parent = parent, .original = null };
        const info = try lookup(parent.dir, &z) orelse {
            if (create) return target;
            return error.FileNotFound;
        };
        if (!c.S.ISREG(info.mode)) return error.NotRegularFile;
        if (info.nlink != 1) return error.MultipleHardLinks;
        if (info.uid != c.geteuid() or info.mode & 0o200 == 0) return error.AccessDenied;
        if (info.flags != 0 or info.mode & 0o7000 != 0) return error.UnsupportedFileMetadata;
        const fd = std.posix.openatZ(parent.dir, &z, .{
            .ACCMODE = .RDWR,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
            .EXLOCK = true,
        }, 0) catch |err| return if (err == error.FileNotFound) error.FileChanged else err;
        errdefer _ = c.close(fd);
        if (!sameVersion(info, try stat(fd), false)) return error.FileChanged;
        target.original = .{ .fd = fd, .info = info };
        return target;
    }

    pub fn close(self: Target) void {
        if (self.original) |src| _ = c.close(src.fd);
        self.parent.close();
    }

    pub fn read(self: Target, a: std.mem.Allocator, cancel: *const os.Cancel) !Bytes {
        const src = self.original orelse return error.FileNotFound;
        if (src.info.size < 0 or src.info.size > limits.max.frame) return error.LimitExceeded;
        const data = try a.alloc(u8, @intCast(src.info.size));
        var pos: usize = 0;
        while (pos < data.len) {
            try cancel.check();
            const n = try os.read(src.fd, data[pos..@min(data.len, pos + 65536)]);
            if (n == 0) return error.FileChanged;
            pos += n;
        }
        return data;
    }

    fn verifyParent(self: Target, cancel: ?*const os.Cancel) !void {
        try self.root.verify();
        const now = try tree.Parent.open(self.root.fd, self.name, false, cancel);
        defer now.close();
        if (!sameFile(try stat(self.parent.dir), try stat(now.dir))) return error.ParentChanged;
    }

    fn verify(self: Target, leaf: [*:0]const u8, cancel: *const os.Cancel) !void {
        try self.verifyParent(cancel);
        const info = try lookup(self.parent.dir, leaf);
        if (self.original) |src| {
            if (!sameVersion(src.info, info orelse return error.FileChanged, false)) return error.FileChanged;
        } else if (info != null) return error.FileChanged;
    }

    pub fn commit(self: Target, data: Bytes, cancel: *const os.Cancel) !void {
        try limits.check(0, data.len, limits.max.frame);
        try cancel.check();
        const dir = self.parent.dir;
        const leaf = try std.posix.toPosixPath(self.parent.leaf);
        try self.verify(&leaf, cancel);
        var random: [16]u8 = undefined;
        c.arc4random_buf(&random, random.len);
        const tmp = ".rho-" ++ std.fmt.bytesToHex(random, .lower) ++ "\x00";
        const z = tmp[0 .. tmp.len - 1 :0];
        const fd = try std.posix.openatZ(dir, z, .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .EXCL = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0o600);
        var opened = true;
        defer if (opened) {
            _ = c.close(fd);
        };
        const created = stat(fd) catch |err| {
            _ = c.unlinkat(dir, z, 0);
            return err;
        };
        var staged = true;
        defer if (staged) {
            if (lookup(dir, z) catch null) |info| {
                if (sameFile(created, info)) _ = c.unlinkat(dir, z, 0);
            }
        };
        try os.write(fd, data);
        if (self.original) |src| {
            if (src.info.gid != created.gid and c.fchown(fd, src.info.uid, src.info.gid) != 0) return error.MetadataCopyFailed;
            if (c.fcopyfile(src.fd, fd, null, .{ .ACL = true, .XATTR = true }) != 0 or c.fchmod(fd, src.info.mode & 0o777) != 0) return error.MetadataCopyFailed;
        }
        if (c.fsync(fd) != 0) return error.SyncFailed;
        const ready = try stat(fd);
        if (ready.size != data.len or ready.nlink != 1) return error.FileChanged;
        opened = false;
        if (c.close(fd) != 0) return error.CloseFailed;
        try self.verify(&leaf, cancel);
        if (!sameVersion(ready, try lookup(dir, z) orelse return error.FileChanged, false)) return error.FileChanged;
        try cancel.check();
        // SWAP keeps the displaced inode recoverable if a non-cooperating writer wins the last race.
        if (c.renameatx_np(dir, z, dir, &leaf, .{ .EXCL = self.original == null, .SWAP = self.original != null, .NOFOLLOW_ANY = true }) != 0) {
            return switch (c.errno(-1)) {
                .EXIST, .NOENT, .LOOP => error.FileChanged,
                .INTR, .IO => error.WriteOutcomeUnknown,
                else => error.AtomicReplaceFailed,
            };
        }
        staged = false;
        // After publication even a cancelled worker must finish verifying the outcome.
        self.verifyParent(null) catch return error.WriteOutcomeUnknown;
        const published = (lookup(dir, &leaf) catch null) orelse return error.WriteOutcomeUnknown;
        if (!sameVersion(ready, published, true)) return error.WriteOutcomeUnknown;
        if (self.original) |src| {
            const displaced = (lookup(dir, z) catch null) orelse return error.WriteOutcomeUnknown;
            if (!sameVersion(src.info, displaced, true)) return error.WriteOutcomeUnknown;
            if (c.unlinkat(dir, z, 0) != 0) return error.AppliedButCleanupFailed;
        }
    }
};
