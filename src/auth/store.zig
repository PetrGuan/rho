//! Private Rho credentials. No command evaluation, environment expansion or network access.
//! Pi core/auth-storage.ts and ai/src/auth/{credential-store,resolve}.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const filename = "auth.json";
const Target = @import("../platform/replace.zig").Target;

// All parse and serialization arenas use this child. Resizing or moving a region
// behind the allocator would bypass wiping the old bytes on release.
const backing = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;
const private: Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .free = free, .resize = Allocator.noResize, .remap = Allocator.noRemap } };
fn alloc(_: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
    return backing.rawAlloc(n, alignment, ra);
}
fn free(_: *anyopaque, region: []u8, alignment: std.mem.Alignment, ra: usize) void {
    std.crypto.secureZero(u8, region);
    backing.rawFree(region, alignment, ra);
}

// Metadata is a closed vocabulary. A file key or a source string is never echoed as a label.
pub const Provider = enum { openai, anthropic, google, @"github-copilot", openrouter };
pub const Kind = enum { api_key, oauth };
const count = std.enums.values(Provider).len;
pub const OAuth = struct {
    access: Bytes,
    refresh: Bytes,
    expires: u64,
    pub fn jsonStringify(_: OAuth, _: *std.json.Stringify) !void {
        @compileError("OAuth credentials are not output values");
    }
};
pub const Credential = union(Kind) {
    api_key: Bytes,
    oauth: OAuth,
    fn same(self: Credential, other: Credential) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        return switch (self) {
            .api_key => |key| std.mem.eql(u8, key, other.api_key),
            .oauth => |v| v.expires == other.oauth.expires and std.mem.eql(u8, v.access, other.oauth.access) and std.mem.eql(u8, v.refresh, other.oauth.refresh),
        };
    }
    pub fn jsonStringify(_: Credential, _: *std.json.Stringify) !void {
        @compileError("Only credential metadata can be serialized outside auth storage");
    }
};
pub const Info = struct { providerId: Provider, type: Kind };
pub const List = struct {
    rows: [count]Info = undefined,
    len: usize = 0,
    pub fn jsonStringify(self: *const List, w: *std.json.Stringify) !void {
        try w.write(self.rows[0..self.len]);
    }
};

pub const Key = struct {
    bytes: []u8,
    pub fn deinit(self: Key) void {
        private.free(self.bytes);
    }
    pub fn jsonStringify(_: Key, _: *std.json.Stringify) !void {
        @compileError("API keys are not output values");
    }
};

fn bounded(bytes: Bytes, max: usize) !void {
    if (bytes.len == 0 or bytes.len > max or !std.unicode.utf8ValidateSlice(bytes) or std.mem.findAny(u8, bytes, "\x00\r\n") != null) return error.InvalidCredentialStore;
}
fn validate(value: Credential) !void {
    switch (value) {
        .api_key => |key| try bounded(key, 4096),
        .oauth => |oauth| {
            try bounded(oauth.access, 16384);
            try bounded(oauth.refresh, 16384);
            if (oauth.expires > std.math.maxInt(i64)) return error.InvalidCredentialStore;
        },
    }
}
fn required(v: Value, field: Bytes) !Bytes {
    return try wire.str(v, field) orelse error.InvalidCredentialStore;
}
fn parseCredential(v: Value) !Credential {
    const kind = std.meta.stringToEnum(Kind, try required(v, "type")) orelse return error.InvalidCredentialStore;
    const result: Credential = switch (kind) {
        .api_key => if (v.object.count() == 2) .{ .api_key = try required(v, "key") } else return error.InvalidCredentialStore,
        .oauth => if (v.object.count() == 4) .{ .oauth = .{ .access = try required(v, "access"), .refresh = try required(v, "refresh"), .expires = try wire.number(v, "expires") orelse return error.InvalidCredentialStore } } else return error.InvalidCredentialStore,
    };
    try validate(result);
    return result;
}

const Snapshot = struct {
    pub const max_bytes = 256 * 1024;
    metadata: List = .{},
    values: [count]?Credential = @splat(null),
    pub fn parse(a: Allocator, raw: Bytes) !Snapshot {
        return parseFile(a, raw) catch |err| return if (err == error.OutOfMemory) err else error.InvalidCredentialStore;
    }
    fn parseFile(a: Allocator, raw: Bytes) !Snapshot {
        const doc = try wire.parseLimited(a, std.mem.cutPrefix(u8, raw, "\xef\xbb\xbf") orelse raw, max_bytes);
        if (doc != .object or doc.object.count() > count) return error.InvalidCredentialStore;
        var result: Snapshot = .{};
        for (doc.object.keys(), doc.object.values()) |name, v| {
            const id = std.meta.stringToEnum(Provider, name) orelse return error.InvalidCredentialStore;
            result.set(id, try parseCredential(v));
        }
        return result;
    }
    fn set(self: *Snapshot, id: Provider, v: Credential) void {
        self.values[@backingInt(id)] = v;
        for (self.metadata.rows[0..self.metadata.len]) |*info| if (info.providerId == id) {
            info.type = std.meta.activeTag(v);
            return;
        };
        self.metadata.rows[self.metadata.len] = .{ .providerId = id, .type = std.meta.activeTag(v) };
        self.metadata.len += 1;
    }
};

const Disk = struct {
    data: *const Snapshot,
    pub fn jsonStringify(self: Disk, w: *std.json.Stringify) !void {
        try w.beginObject();
        for (self.data.metadata.rows[0..self.data.metadata.len]) |info| {
            const value = self.data.values[@backingInt(info.providerId)] orelse continue;
            try w.objectField(@tagName(info.providerId));
            switch (value) {
                .api_key => |key| try w.write(.{ .type = Kind.api_key, .key = key }),
                .oauth => |oauth| try w.write(.{ .type = Kind.oauth, .access = oauth.access, .refresh = oauth.refresh, .expires = oauth.expires }),
            }
        }
        try w.endObject();
    }
};

const Reader = @import("../store/reader.zig").Reader(Snapshot, filename, List);
pub const Outcome = enum { unchanged, committed };
pub const Modify = struct {
    ctx: *anyopaque,
    // Synchronous, under the directory lock. Borrow current only for this call;
    // return null to leave it untouched, or supply bytes valid through modify().
    apply: *const fn (*anyopaque, ?Credential) anyerror!?Credential,
};

/// A trusted provider supplies a bounded rotation. Its output must live through rotate().
pub const Rotation = struct {
    ctx: *anyopaque,
    expires_by: u64,
    request: *const fn (*anyopaque, OAuth) anyerror!OAuth,
};
const Change = union(enum) { modify: Modify, delete, rotate: Rotation };
const Lane = @import("lane.zig").Lane;
const Draft = struct { target: Target, data: Snapshot };
const Guard = struct {
    lane: *Lane,
    reader: *Reader,
    pub fn verifyTarget(self: Guard, root: @import("../platform/path.zig").Root) !void {
        try self.reader.verifyTarget(root);
        try self.lane.verify();
    }
    fn readLocked(self: Guard, cancel: ?*const os.Cancel) !Draft {
        const dir = self.lane.dir;
        try dir.lockWith(cancel);
        try self.verifyTarget(dir.root);
        const target = try Target.open(dir.root, filename, true, cancel);
        errdefer target.close();
        const a = self.lane.arena;
        const data: Snapshot = if (target.original) |file| blk: {
            try dir.validate(file.info);
            try os.requireNoAcl(file.fd);
            if (file.info.size > Snapshot.max_bytes) return error.LimitExceeded;
            break :blk try Snapshot.parse(a, try target.read(a, cancel));
        } else .{};
        return .{ .target = target, .data = data };
    }
};

pub const Store = struct {
    reader: Reader,
    pub fn init(location: dirs.Location) !Store {
        return .{ .reader = try Reader.init(private, location) };
    }
    pub fn deinit(self: *Store) void {
        self.reader.deinit();
    }
    pub fn reload(self: *Store, cancel: *const os.Cancel) !void {
        if (try self.reader.borrow(cancel, true)) |lease| lease.close();
    }
    pub fn list(self: *Store, cancel: *const os.Cancel) !List {
        const lease = try self.reader.borrow(cancel, false) orelse return .{};
        defer lease.close();
        try lease.check(cancel);
        return lease.data.metadata;
    }
    /// For showing last-known metadata after reload fails. Not evidence of current access.
    pub fn lastList(self: *Store) ?List {
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        return self.reader.last;
    }
    pub fn readKey(self: *Store, id: Provider, cancel: *const os.Cancel) !?Key {
        const lease = try self.reader.borrow(cancel, false) orelse return null;
        defer lease.close();
        const value = lease.data.values[@backingInt(id)] orelse return null;
        if (value != .api_key or value.api_key[0] == '!' or value.api_key[0] == '$') return error.UnsupportedCredentialSource;
        const bytes = try private.dupe(u8, value.api_key);
        errdefer private.free(bytes);
        try lease.check(cancel);
        return .{ .bytes = bytes };
    }
    pub fn modify(self: *Store, id: Provider, change: Modify, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .{ .modify = change }, cancel);
    }
    pub fn delete(self: *Store, id: Provider, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .delete, cancel);
    }
    /// A missing lock is not evidence that a previously pending rotation was resolved.
    pub fn pending(self: *Store, id: Provider, cancel: *const os.Cancel) !?bool {
        try cancel.check();
        const dir = try self.reader.open(false) orelse return null;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        const lane = Lane.acquire(pool.allocator(), dir, self.reader.location, @tagName(id), false, cancel) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer lane.close();
        try self.reader.verifyTarget(dir.root);
        try cancel.check();
        return lane.pending;
    }
    pub fn rotate(self: *Store, id: Provider, rotation: Rotation, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .{ .rotate = rotation }, cancel);
    }
    fn write(self: *Store, id: Provider, change: Change, cancel: *const os.Cancel) !Outcome {
        try cancel.check();
        const dir = try self.reader.open(change == .modify) orelse return .unchanged;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        var lane = try Lane.acquire(pool.allocator(), dir, self.reader.location, @tagName(id), true, cancel);
        defer lane.close();
        const guard = Guard{ .lane = &lane, .reader = &self.reader };
        if (change == .rotate) return self.exchange(guard, id, change.rotate, cancel);
        var draft = try guard.readLocked(cancel);
        defer draft.target.close();
        try cancel.check();
        const previous = draft.data.values[@backingInt(id)];
        if (change == .modify) {
            const next = try change.modify.apply(change.modify.ctx, previous);
            try cancel.check();
            const value = next orelse return .unchanged;
            try validate(value);
            if (previous) |old| {
                if (lane.pending and old == .oauth and value == .oauth and std.mem.eql(u8, old.oauth.refresh, value.oauth.refresh)) return error.RotationNeedsReview;
                if (old.same(value)) return .unchanged;
            }
            draft.data.set(id, value);
        } else {
            if (previous == null) {
                if (lane.pending) try lane.mark(false);
                return .unchanged;
            }
            draft.data.values[@backingInt(id)] = null;
        }
        return self.publish(guard, &draft, cancel);
    }
    fn exchange(self: *Store, guard: Guard, id: Provider, op: Rotation, cancel: *const os.Cancel) !Outcome {
        const lane = guard.lane;
        if (lane.pending) return error.RotationNeedsReview;
        const previous = blk: {
            const draft = try guard.readLocked(cancel);
            defer draft.target.close();
            const old = draft.data.values[@backingInt(id)] orelse return .unchanged;
            if (old != .oauth or old.oauth.expires > op.expires_by) return .unchanged;
            break :blk old;
        };
        // Release both the file and directory locks. Only this provider is busy during the exchange.
        if (std.c.flock(lane.dir.root.fd, std.c.LOCK.UN) != 0) return error.StateLockFailed;
        try cancel.check();
        lane.mark(true) catch |err| return if (lane.pending) error.RotationNeedsReview else err;
        guard.verifyTarget(lane.dir.root) catch return error.RotationNeedsReview;
        cancel.check() catch |err| {
            lane.mark(false) catch return error.RotationNeedsReview;
            return err;
        };
        const value = op.request(op.ctx, previous.oauth) catch return error.RotationOutcomeUnknown;
        return self.finishRotation(guard, id, previous, .{ .oauth = value }) catch |err| switch (err) {
            error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.AppliedButMarkerFailed, error.AppliedButCleanupAndMarkerFailed, error.StagingCleanupFailed => return err,
            else => return error.RotationNotSaved,
        };
    }
    fn finishRotation(self: *Store, guard: Guard, id: Provider, previous: Credential, next: Credential) !Outcome {
        // Nothing after the single-use exchange borrows the caller's cancellation source.
        var draft = try guard.readLocked(null);
        defer draft.target.close();
        if (!previous.same(draft.data.values[@backingInt(id)] orelse return error.FileChanged)) return error.FileChanged;
        try validate(next);
        if (previous.same(next)) return error.RotationNotSaved;
        draft.data.set(id, next);
        return self.publish(guard, &draft, null);
    }
    fn publish(self: *Store, guard: Guard, draft: *Draft, cancel: ?*const os.Cancel) !Outcome {
        const a = guard.lane.arena;
        const target = draft.target;
        const bytes = try std.mem.concat(a, u8, &.{ try wire.encode(a, Disk{ .data = &draft.data }), "\n" });
        if (bytes.len > Snapshot.max_bytes) return error.LimitExceeded;
        _ = try Snapshot.parse(a, bytes);
        try guard.verifyTarget(target.root);
        var cleanup_failed = false;
        target.commitGuarded(bytes, cancel, guard) catch |err| switch (err) {
            error.AppliedButCleanupFailed => cleanup_failed = true,
            error.WriteOutcomeUnknown => {
                self.reader.invalidate();
                return err;
            },
            else => return err,
        };
        self.reader.invalidate();
        // Failure to remove the old staged file does not undo a confirmed publication.
        if (guard.lane.pending) guard.lane.mark(false) catch return if (cleanup_failed) error.AppliedButCleanupAndMarkerFailed else error.AppliedButMarkerFailed;
        if (cleanup_failed) return error.AppliedButCleanupFailed;
        return .committed;
    }
};
