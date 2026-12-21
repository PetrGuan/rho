//! macOS: stage next to the destination. Never truncate the original, even on a short write.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const tree = @import("path.zig");
const Bytes = []const u8;

const stat = tree.stat;
const lookup = tree.lookup;
const sameFile = tree.sameFile;
pub const Root = tree.Root;

fn sameVersion(a: c.Stat, b: c.Stat, renamed: bool) bool {
    return sameFile(a, b) and a.nlink == b.nlink and a.size == b.size and a.mode == b.mode and
        a.uid == b.uid and a.gid == b.gid and a.flags == b.flags and std.meta.eql(a.mtime(), b.mtime()) and
        (renamed or std.meta.eql(a.ctime(), b.ctime()));
}

/// Only stage under an owner-controlled parent. Regular-file cleanup always uses
/// the pinned private directory, never a name resolved through its parent.
const Stage = struct {
    parent: c_int,
    name: [:0]const u8,
    dir: c_int,
    file: ?c.Stat = null,

    fn create(parent: c_int, name: [:0]const u8) !Stage {
        _ = try os.requireWriteDirectory(parent);
        if (c.mkdirat(parent, name.ptr, 0o700) != 0) return error.CreateStageFailed;
        const dir = std.posix.openatZ(parent, name.ptr, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0) catch return error.StagingCleanupFailed;
        errdefer _ = c.close(dir);
        const stage: Stage = .{ .parent = parent, .name = name, .dir = dir };
        stage.verify() catch return error.StagingCleanupFailed;
        return stage;
    }

    fn verify(self: *const Stage) !void {
        _ = try os.requireWriteDirectory(self.parent);
        const entry = try lookup(self.parent, self.name.ptr) orelse return error.StageChanged;
        const pinned = try os.requireWriteDirectory(self.dir);
        if (!sameFile(entry, pinned) or pinned.mode & 0o077 != 0) return error.StageChanged;
    }

    fn cleanup(self: *const Stage, published: bool) !void {
        try self.verify();
        if (self.file) |expected| {
            const actual = try lookup(self.dir, "data") orelse return error.StageChanged;
            if (!sameFile(expected, actual) or actual.nlink != 1) return error.StageChanged;
            if (published and !sameVersion(expected, actual, true)) return error.StageChanged;
            if (c.unlinkat(self.dir, "data", 0) != 0) return error.CleanupFailed;
            try self.verify();
        }
        // Never recursively clean a directory that may now contain somebody else's files.
        if (c.unlinkat(self.parent, self.name.ptr, c.AT.REMOVEDIR) != 0) return error.CleanupFailed;
    }
};

test "cleanup refuses a newly shared parent or an empty directory replacing the stage" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const stage = try Stage.create(tmp.dir.handle, ".rho-empty");
    defer _ = c.close(stage.dir);
    try t.expectEqual(0, c.fchmod(tmp.dir.handle, 0o770));
    try t.expectError(error.SharedWriteDirectory, stage.cleanup(false));
    try t.expectEqual(0, c.fchmod(tmp.dir.handle, 0o700));
    try stage.verify();
    try tmp.dir.rename(".rho-empty", tmp.dir, "moved", t.io);
    try tmp.dir.createDirPath(t.io, ".rho-empty");
    try t.expectError(error.StageChanged, stage.cleanup(false));
    try t.expect((try lookup(tmp.dir.handle, ".rho-empty")) != null);
}

test "replacing the stage directory or its contents after swap never unlinks the replacement" {
    const t = std.testing;
    for ([_]bool{ true, false }) |swap_directory| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(cwd);
        const root: Root = .{ .cwd = cwd, .fd = tmp.dir.handle };
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "old" });
        const target = try Target.open(root, "file", false, &.{});
        defer target.close();
        var stage = try Stage.create(root.fd, ".rho-test");
        defer _ = c.close(stage.dir);
        try target.publish(&stage, "file", "new", &.{}, null);
        if (swap_directory) {
            try tmp.dir.rename(".rho-test", tmp.dir, "moved", t.io);
            try tmp.dir.createDirPath(t.io, ".rho-test");
        } else try tmp.dir.rename(".rho-test/data", tmp.dir, "original", t.io);
        try tmp.dir.writeFile(t.io, .{ .sub_path = ".rho-test/data", .data = "unrelated" });
        try t.expectError(error.StageChanged, stage.cleanup(true));
        const kept = try tmp.dir.readFileAlloc(t.io, ".rho-test/data", t.allocator, .limited(32));
        defer t.allocator.free(kept);
        try t.expectEqualStrings("unrelated", kept);
        const old = try tmp.dir.readFileAlloc(t.io, if (swap_directory) "moved/data" else "original", t.allocator, .limited(32));
        defer t.allocator.free(old);
        try t.expectEqualStrings("old", old);
    }
}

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
        try tree.checkReplaceable(info);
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

    fn verify(self: Target, leaf: [*:0]const u8, cancel: ?*const os.Cancel) !void {
        try self.verifyParent(cancel);
        const info = try lookup(self.parent.dir, leaf);
        if (self.original) |src| {
            if (!sameVersion(src.info, info orelse return error.FileChanged, false)) return error.FileChanged;
        } else if (info != null) return error.FileChanged;
    }

    pub fn commit(self: Target, data: Bytes, cancel: *const os.Cancel) !void {
        try self.commitGuarded(data, cancel, null);
    }

    // Erase only the synchronous callback so every policy shares the same publication code.
    const Check = struct { ctx: *const anyopaque, verify: *const fn (*const anyopaque, Root) anyerror!void };

    /// Policy checks that can expire during fsync run before the final stage and inode checks.
    /// A null cancellation source is reserved for saving an already rotated credential.
    pub fn commitGuarded(self: Target, data: Bytes, cancel: ?*const os.Cancel, guard: anytype) !void {
        try limits.check(0, data.len, limits.max.frame);
        const Adapter = struct {
            fn verify(ctx: *const anyopaque, root: Root) !void {
                const policy: *const @TypeOf(guard) = @ptrCast(@alignCast(ctx));
                try policy.*.verifyTarget(root);
            }
        };
        try self.commitChecked(data, cancel, if (@TypeOf(guard) == @TypeOf(null)) null else .{ .ctx = @ptrCast(&guard), .verify = Adapter.verify });
    }

    pub fn createCopy(self: Target, data: Bytes, cancel: *const os.Cancel) !void {
        if (self.original != null) return error.PathAlreadyExists;
        try limits.check(0, data.len, limits.max.history);
        try self.commitChecked(data, cancel, null);
    }

    fn commitChecked(self: Target, data: Bytes, cancel: ?*const os.Cancel, guard: ?Check) !void {
        if (cancel) |token| try token.check();
        const leaf = try std.posix.toPosixPath(self.parent.leaf);
        try self.verify(&leaf, cancel);
        var random: [16]u8 = undefined;
        c.arc4random_buf(&random, random.len);
        const tmp = ".rho-" ++ std.fmt.bytesToHex(random, .lower) ++ "\x00";
        var stage = try Stage.create(self.parent.dir, tmp[0 .. tmp.len - 1 :0]);
        defer _ = c.close(stage.dir);
        self.publish(&stage, &leaf, data, cancel, guard) catch |err| {
            if (err == error.WriteOutcomeUnknown) return err;
            stage.cleanup(false) catch return error.StagingCleanupFailed;
            return err;
        };
        stage.cleanup(true) catch return error.AppliedButCleanupFailed;
    }

    fn publish(self: Target, stage: *Stage, leaf: [*:0]const u8, data: Bytes, cancel: ?*const os.Cancel, guard: ?Check) !void {
        if (cancel) |token| try token.check();
        const fd = try std.posix.openatZ(stage.dir, "data", .{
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
        const created = try stat(fd);
        stage.file = created;
        try os.writeWith(fd, data, cancel);
        if (self.original) |src| {
            if (src.info.gid != created.gid and c.fchown(fd, src.info.uid, src.info.gid) != 0) return error.MetadataCopyFailed;
            if (c.fcopyfile(src.fd, fd, null, .{ .ACL = true, .XATTR = true }) != 0 or c.fchmod(fd, src.info.mode & 0o777) != 0) return error.MetadataCopyFailed;
        }
        while (c.fsync(fd) != 0) {
            if (cancel != null or c.errno(-1) != .INTR) return error.SyncFailed;
        }
        const ready = try stat(fd);
        if (ready.size != data.len or ready.nlink != 1) return error.FileChanged;
        opened = false;
        if (c.close(fd) != 0) return error.CloseFailed;
        if (@hasDecl(@import("root"), "storeSynced")) @import("root").storeSynced();
        if (guard) |check| try check.verify(check.ctx, self.root);
        try stage.verify();
        if (!sameVersion(ready, try lookup(stage.dir, "data") orelse return error.FileChanged, false)) return error.FileChanged;
        try self.verify(leaf, cancel);
        if (cancel) |token| try token.check();
        // SWAP keeps the displaced inode recoverable if a non-cooperating writer wins the last race.
        if (c.renameatx_np(stage.dir, "data", self.parent.dir, leaf, .{ .EXCL = self.original == null, .SWAP = self.original != null, .NOFOLLOW_ANY = true }) != 0) {
            return switch (c.errno(-1)) {
                .EXIST, .NOENT, .LOOP => error.FileChanged,
                .INTR, .IO => error.WriteOutcomeUnknown,
                else => error.AtomicReplaceFailed,
            };
        }
        stage.file = if (self.original) |src| src.info else null;
        // After publication even a cancelled worker must finish verifying the outcome.
        self.verifyParent(null) catch return error.WriteOutcomeUnknown;
        const published = (lookup(self.parent.dir, leaf) catch null) orelse return error.WriteOutcomeUnknown;
        if (!sameVersion(ready, published, true)) return error.WriteOutcomeUnknown;
        if (self.original) |src| {
            const displaced = (lookup(stage.dir, "data") catch null) orelse return error.WriteOutcomeUnknown;
            if (!sameVersion(src.info, displaced, true)) return error.WriteOutcomeUnknown;
        }
    }
};
