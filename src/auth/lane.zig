//! Per-provider advisory lock. Never unlink it: other processes can be waiting on this inode.
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const dirs = @import("../store/directory.zig");
const Target = @import("../platform/replace.zig").Target;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const magic = "\x00rho-rotation-v1\n";
const quarantine = "\x01";
const Hash = std.crypto.hash.sha2.Sha256;
const header = @sizeOf(Intent) + magic.len + Hash.digest_length;
const limit = 256 * 1024;

const Operation = @import("history.zig").Operation;
const Intent = extern struct {
    operation: Operation,
    before: [32]u8,
    token: [32]u8,
    checksum: [32]u8,

    fn digest(self: *const Intent) [32]u8 {
        var out: [32]u8 = undefined;
        var hash = Hash.init(.{});
        hash.update("rho-rotation-intent-v1");
        hash.update(&self.operation);
        hash.update(&self.before);
        hash.update(&self.token);
        hash.final(&out);
        return out;
    }
};

pub const Lane = struct {
    dir: dirs.Directory,
    location: *const dirs.Location,
    name: [:0]const u8,
    fd: c_int,
    length: usize,
    active: ?Operation = null,
    credentials: tree.CredentialFiles,
    arena: Allocator,

    pub fn acquire(a: Allocator, dir: dirs.Directory, reader: anytype, name: [:0]const u8, mode: enum { create, inspect, api_key, change_key, recover, restore }, cancel: *const os.Cancel) !Lane {
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const credentials = try dirs.credentialFiles(a, try os.cwd(&buf), reader.location, &.{});
        const literal = mode == .api_key or mode == .change_key;
        const create = mode == .create or mode == .change_key;
        if (!literal) try credentials.checkWrite(a, dir.root, name, cancel);
        try cancel.check();
        const entry = try tree.lookup(dir.root.fd, name.ptr);
        if (literal) {
            if (@hasDecl(@import("root"), "markerObserved")) @import("root").markerObserved();
            // Do not lose a pending marker to a later alias lookup failure or file replacement.
            if (entry) |old| if (c.S.ISREG(old.mode) and old.size != 0) return error.RotationNeedsReview;
            try credentials.checkLeaf(a, dir.root.fd, name, entry);
            if (entry == null and !create) return error.FileNotFound;
        }
        if (entry) |old| try dir.validate(old);
        if (mode == .restore and entry == null) {
            // Never publish a clean-looking empty inode while an earlier result is uncertain.
            const target = try Target.open(dir.root, name, true, cancel);
            defer target.close();
            if (target.original != null) return error.FileChanged;
            const Install = struct {
                owner: @TypeOf(reader),
                policy: tree.CredentialFiles,
                allocator: Allocator,
                leaf: Bytes,
                token: *const os.Cancel,
                pub fn verifyTarget(self: @This(), root: tree.Root) !void {
                    try self.owner.verifyTarget(root);
                    try self.policy.checkWrite(self.allocator, root, self.leaf, self.token);
                }
            };
            target.commitGuarded(quarantine, cancel, Install{ .owner = reader, .policy = credentials, .allocator = a, .leaf = name, .token = cancel }) catch |err| return switch (err) {
                error.AppliedButCleanupFailed, error.WriteOutcomeUnknown => error.RotationNeedsReview,
                else => err,
            };
        }
        if (create and entry == null) try scope(&reader.location, dir, name);
        try cancel.check();
        const read_only = mode == .inspect or mode == .api_key;
        const fd = try std.posix.openatZ(dir.root.fd, name.ptr, .{ .ACCMODE = if (read_only) .RDONLY else .RDWR, .CREAT = create, .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0o600);
        errdefer _ = c.close(fd);
        try dirs.Directory.lockFd(fd, cancel);
        const size = (try tree.stat(fd)).size;
        if (literal and size != 0) return error.RotationNeedsReview;
        if (size < 0) return error.InvalidCredentialLock;
        const result = Lane{ .dir = dir, .location = &reader.location, .name = name, .fd = fd, .length = @intCast(size), .credentials = credentials, .arena = a };
        try result.verifyLock(literal);
        return result;
    }
    pub fn close(self: Lane) void {
        _ = c.close(self.fd);
    }
    pub fn pending(self: *const Lane) bool {
        return self.length != 0;
    }
    // A link can move the Pi root over this whole directory without changing either inode.
    fn scope(location: *const dirs.Location, dir: dirs.Directory, name: Bytes) !void {
        var pool = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer pool.deinit();
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const live = try location.openUserFile(pool.allocator(), try os.cwd(&buf), name, false) orelse return error.FileChanged;
        defer live.close();
        if (!tree.sameFile(try tree.stat(dir.root.fd), try tree.stat(live.root.fd))) return error.FileChanged;
    }
    fn writable(self: *const Lane) !void {
        try scope(self.location, self.dir, self.name);
        try self.verify();
    }
    pub fn verify(self: *const Lane) !void {
        try self.verifyLock(false);
    }
    fn verifyLock(self: *const Lane, literal: bool) !void {
        const root = self.dir.root;
        try root.verify();
        if ((try os.requireWriteDirectory(root.fd)).mode & 0o077 != 0) return error.UnsafeStateDirectory;
        const info = try tree.stat(self.fd);
        if (literal and info.size != 0) return error.RotationNeedsReview;
        const live = try tree.lookup(root.fd, self.name.ptr) orelse return error.FileChanged;
        if (literal and live.size != 0) return error.RotationNeedsReview;
        if (!tree.sameFile(info, live)) return error.FileChanged;
        try self.dir.validate(info);
        try os.requireNoAcl(self.fd);
        try self.credentials.exclude(info);
        if (info.size != self.length) return error.InvalidCredentialLock;
        if (self.active) |id| {
            const armed = self.intent() orelse return error.InvalidCredentialLock;
            if (!std.mem.eql(u8, &id, &armed.operation)) return error.FileChanged;
        }
    }
    // A replacement operation can recreate a lost marker without having used the current token.
    pub fn placeholder(self: *const Lane) bool {
        var byte: [1]u8 = undefined;
        return self.length == 1 and c.pread(self.fd, &byte, 1, 0) == 1 and byte[0] == quarantine[0];
    }
    pub fn intent(self: *const Lane) ?Intent {
        var value: Intent = undefined;
        if (self.length < @sizeOf(Intent) or c.pread(self.fd, std.mem.asBytes(&value), @sizeOf(Intent), 0) != @sizeOf(Intent)) return null;
        return if (std.mem.eql(u8, &value.checksum, &value.digest())) value else null;
    }
    pub fn needsInput(self: *const Lane) bool {
        return self.pending() and !self.placeholder() and self.intent() == null;
    }
    // A malformed record still quarantines the account. Identity checks must precede decoding.
    pub fn validHeader(self: *const Lane) bool {
        if (!self.pending()) return true;
        if (self.length == 1) {
            var byte: [1]u8 = undefined;
            return c.pread(self.fd, &byte, 1, 0) == 1 and (byte[0] == 0 or byte[0] == quarantine[0]);
        }
        if (self.length > limit or self.intent() == null) return false;
        if (self.length == @sizeOf(Intent)) return true;
        var bytes: [magic.len]u8 = undefined;
        return self.length > header and c.pread(self.fd, &bytes, bytes.len, @sizeOf(Intent)) == bytes.len and std.mem.eql(u8, &bytes, magic);
    }
    fn confirm(self: *const Lane) !void {
        if (@hasDecl(@import("root"), "rejectDeferredSync") and self.length > @sizeOf(Intent) and @import("root").rejectDeferredSync()) return error.RotationMarkerFailed;
        while (c.fsync(self.fd) != 0) {
            if (c.errno(-1) != .INTR) return error.RotationMarkerFailed;
        }
        try self.verify();
        if (!self.validHeader()) return error.InvalidCredentialLock;
    }
    pub fn arm(self: *Lane, before: [32]u8, token: [32]u8) !void {
        try self.writable();
        if (self.pending()) return error.RotationNeedsReview;
        var value = Intent{ .operation = undefined, .before = before, .token = token, .checksum = undefined };
        c.arc4random_buf(&value.operation, value.operation.len);
        // Even a one-byte prefix of a new intent must differ from both legacy markers.
        value.operation[0] |= 0x80;
        value.checksum = value.digest();
        const n = c.pwrite(self.fd, std.mem.asBytes(&value), @sizeOf(Intent), 0);
        if (n > 0) self.length = @intCast(n);
        if (self.length != @sizeOf(Intent)) return error.RotationMarkerFailed;
        self.active = value.operation;
        try self.confirm();
        if (@hasDecl(@import("root"), "intentSynced")) @import("root").intentSynced();
    }
    pub fn clear(self: *Lane) !void {
        try self.writable();
        if (c.ftruncate(self.fd, 0) != 0) return error.RotationMarkerFailed;
        self.length = 0;
        self.active = null;
        try self.confirm();
    }
    // Only on prolonged lock contention. No directory lock or second exchange is needed.
    pub fn preserve(self: *Lane, body: Bytes) !void {
        if (self.length != @sizeOf(Intent) or self.intent() == null or body.len > limit - header) return error.InvalidCredentialLock;
        var digest: [Hash.digest_length]u8 = undefined;
        Hash.hash(body, &digest, .{});
        const bytes = try std.mem.concat(self.arena, u8, &.{ magic, &digest, body });
        try self.writable();
        // A short receipt must not overwrite the already synchronized exchange identity.
        if (c.lseek(self.fd, 0, c.SEEK.END) != @sizeOf(Intent)) return error.InvalidCredentialLock;
        try os.writeWith(self.fd, bytes, null);
        self.length += bytes.len;
        self.active = null;
        try self.confirm();
    }
    /// Reading evidence doesn't authorize installation. Recovery must also check validHeader().
    pub fn saved(self: *const Lane) !Bytes {
        if (self.length <= header or self.length > limit) return error.RotationNeedsReview;
        try self.verify();
        const bytes = try self.arena.alloc(u8, self.length);
        if (c.pread(self.fd, bytes.ptr, bytes.len, 0) != bytes.len) return error.RotationNeedsReview;
        var digest: [Hash.digest_length]u8 = undefined;
        Hash.hash(bytes[header..], &digest, .{});
        if (!std.mem.eql(u8, bytes[header - Hash.digest_length .. header], &digest)) return error.RotationNeedsReview;
        try self.verify();
        return bytes[header..];
    }
};
