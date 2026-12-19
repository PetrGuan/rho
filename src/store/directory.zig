//! Rho-owned state. Never follow a project-provided link into a user data directory.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const path = @import("../platform/path.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Location = struct {
    name: Bytes,
    project: bool = false,

    pub fn agent(a: Allocator, cwd: Bytes, option: ?Bytes) !?Location {
        const home = if (c.getenv("HOME")) |p| std.mem.span(p) else null;
        const base = option orelse if (c.getenv("RHO_CODING_AGENT_DIR")) |p| std.mem.span(p) else null;
        const raw = if (base) |given| blk: {
            if (given.len == 0) return error.InvalidAgentDir;
            if (std.mem.cutPrefix(u8, given, "~/")) |suffix| break :blk try std.fs.path.join(a, &.{ home orelse return error.NoHome, suffix });
            break :blk given;
        } else blk: {
            const h = home orelse return null;
            if (!std.fs.path.isAbsolute(h)) return null;
            break :blk try std.fs.path.join(a, &.{ h, ".rho/agent" });
        };
        if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidAgentDir;
        var full = try std.fs.path.resolveAlloc(a, &.{ cwd, raw });
        if (std.mem.startsWith(u8, full, "/tmp/") or std.mem.startsWith(u8, full, "/var/")) full = try std.mem.concat(a, u8, &.{ "/private", full });
        if (full.len <= 1 or full.len >= std.posix.PATH_MAX) return error.InvalidAgentDir;
        try protectPi(full);
        if (std.mem.cutPrefix(u8, full, cwd)) |tail| {
            if (tail.len == 0 or tail[0] == '/' or cwd.len == 1) {
                if (base != null) return error.AgentDirInProject;
                return null; // Running in HOME must not promote project-owned settings to user authority.
            }
        }
        return .{ .name = full };
    }

    pub fn local(a: Allocator, cwd: Bytes) !Location {
        return .{ .name = try std.fs.path.join(a, &.{ cwd, ".rho" }), .project = true };
    }

    /// Missing data never creates a directory. Only explicit stores pass create=true.
    pub fn open(self: Location, create: bool) !?Directory {
        if (create) try protectPi(self.name);
        const launch = try path.lookup(c.AT.FDCWD, ".") orelse return error.ProjectChanged;
        var fd = try std.posix.openat(c.AT.FDCWD, if (self.project) "." else "/", os.search_dir, 0);
        defer _ = c.close(fd);
        var parts = std.mem.tokenizeScalar(u8, if (self.project) ".rho" else self.name, '/');
        while (parts.next()) |part| {
            const parent = try path.stat(fd);
            if (!self.project) {
                if (path.sameFile(parent, launch)) return error.AgentDirInProject;
                if ((parent.uid != 0 and parent.uid != c.geteuid()) or (parent.mode & 0o022 != 0 and parent.mode & 0o1000 == 0)) return error.UnsafeStateDirectory;
            }
            const leaf = try std.posix.toPosixPath(part);
            const next = std.posix.openatZ(fd, &leaf, os.search_dir, 0) catch |err| blk: {
                if (err != error.FileNotFound) return err;
                if (!create) return null;
                if (self.project) {
                    _ = try os.requireWriteDirectory(fd);
                } else try os.requireOwnedVolume(fd);
                if (c.mkdirat(fd, &leaf, 0o700) != 0 and c.errno(-1) != .EXIST) return error.CreateDirectoryFailed;
                break :blk try std.posix.openatZ(fd, &leaf, os.search_dir, 0);
            };
            _ = c.close(fd);
            fd = next;
        }
        const final = try std.posix.openat(fd, ".", .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        errdefer _ = c.close(final);
        const root: path.Root = .{ .fd = final, .cwd = self.name };
        try root.verify();
        if (!self.project) {
            const info = try os.requireWriteDirectory(final);
            if (path.sameFile(info, launch)) return error.AgentDirInProject;
            if (info.mode & 0o077 != 0) return error.UnsafeStateDirectory;
        }
        return .{ .root = root, .private = !self.project };
    }
};

fn protectPi(name: Bytes) !void {
    var parts = std.mem.tokenizeScalar(u8, name, '/');
    while (parts.next()) |part| if (std.ascii.eqlIgnoreCase(part, ".pi")) return error.PiStateIsReadOnly;
    if (c.getenv("PI_CODING_AGENT_DIR")) |raw| {
        const base = std.mem.trimEnd(u8, std.mem.span(raw), "/");
        if (base.len > 0 and name.len >= base.len and std.ascii.eqlIgnoreCase(name[0..base.len], base) and (name.len == base.len or name[base.len] == '/')) return error.PiStateIsReadOnly;
    }
}

pub const Directory = struct {
    root: path.Root,
    private: bool,

    pub fn close(self: Directory) void {
        self.root.close();
    }

    // Lock the directory inode, not the file that an atomic save will replace.
    pub fn lock(self: Directory) !void {
        const cancel: os.Cancel = .{};
        for (0..100) |_| {
            try cancel.check();
            if (c.flock(self.root.fd, c.LOCK.EX | c.LOCK.NB) == 0) return self.root.verify();
            if (c.errno(-1) != .AGAIN) return error.StateLockFailed;
            var none: [0]c.pollfd = .{};
            _ = c.poll(&none, 0, 10);
        }
        return error.StateBusy;
    }

    pub fn validate(self: Directory, info: c.Stat) !void {
        if (!c.S.ISREG(info.mode) or info.nlink != 1) return error.InvalidStateFile;
        if (self.private and (info.uid != c.geteuid() or info.mode & 0o077 != 0)) return error.UnsafeStateFile;
    }

    pub fn read(self: Directory, a: Allocator, name: [:0]const u8) !?Bytes {
        const info = try path.lookup(self.root.fd, name.ptr) orelse return null;
        try self.validate(info);
        if (info.size < 0 or info.size > limits.max.frame) return error.LimitExceeded;
        const fd = try std.posix.openatZ(self.root.fd, name.ptr, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
        defer _ = c.close(fd);
        const actual = try path.stat(fd);
        try self.validate(actual);
        if (self.private) try os.requireNoAcl(fd);
        if (!path.sameFile(info, actual) or actual.size != info.size) return error.FileChanged;
        const data = try a.alloc(u8, @intCast(actual.size));
        var pos: usize = 0;
        while (pos < data.len) {
            const n = try os.read(fd, data[pos..]);
            if (n == 0) return error.FileChanged;
            pos += n;
        }
        const end = try path.stat(fd);
        if (end.size != actual.size or !std.meta.eql(end.mtime(), actual.mtime())) return error.FileChanged;
        return data;
    }
};
