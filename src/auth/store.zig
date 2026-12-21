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
pub const lock_names = blk: {
    var names: [count][:0]const u8 = undefined;
    for (std.enums.values(Provider), 0..) |id, i| names[i] = ".auth-" ++ @tagName(id) ++ ".lock";
    break :blk names;
};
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
    review: bool = false,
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
const Change = union(enum) { modify: Modify, delete: bool, rotate: Rotation, recover };

// The deferred value is private. The fingerprint prevents installing it over a different login.
const Deferred = struct {
    provider: Provider,
    before: [32]u8,
    before_token: [32]u8,
    access: Bytes,
    refresh: Bytes,
    expires: u64,

    fn fingerprint(a: Allocator, old: OAuth) ![32]u8 {
        var digest: [32]u8 = undefined;
        const bytes = try wire.encode(a, .{ .access = old.access, .refresh = old.refresh, .expires = old.expires });
        defer a.free(bytes);
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return digest;
    }
    fn token(value: OAuth) [32]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(value.refresh, &digest, .{});
        return digest;
    }
    fn save(lane: *Lane, id: Provider, previous: OAuth, value: OAuth) !void {
        const record = Deferred{ .provider = id, .before = try fingerprint(lane.arena, previous), .before_token = token(previous), .access = value.access, .refresh = value.refresh, .expires = value.expires };
        try lane.preserve(try wire.encode(lane.arena, record));
    }
    fn credential(self: Deferred) Credential {
        return .{ .oauth = .{ .access = self.access, .refresh = self.refresh, .expires = self.expires } };
    }
    fn read(lane: *const Lane, id: Provider, strict: bool) !Deferred {
        const raw = try lane.saved(strict);
        try wire.validate(lane.arena, raw, Snapshot.max_bytes);
        const record = try std.json.parseFromSliceLeaky(Deferred, lane.arena, raw, .{});
        if (record.provider != id) return error.RotationNeedsReview;
        try validate(record.credential());
        return record;
    }
};
const Lane = @import("lane.zig").Lane;
const Draft = struct { target: Target, data: Snapshot };
const Guard = struct {
    lane: *Lane,
    reader: *Reader,
    pub fn verifyTarget(self: Guard, root: @import("../platform/path.zig").Root) !void {
        try self.reader.verifyTarget(root);
        try self.lane.verify();
    }
    fn readLocked(self: Guard, cancel: *const os.Cancel) !Draft {
        try self.lane.dir.lockWith(cancel);
        return self.openLocked(cancel);
    }
    // Never hold the directory while waiting for a reader of the current file.
    fn afterExchange(self: Guard) !Draft {
        const fd = self.lane.dir.root.fd;
        var none: [0]std.c.pollfd = .{};
        for (0..300) |_| {
            if (try dirs.Directory.tryLock(fd)) {
                if (self.openLocked(null)) |draft| return draft else |err| {
                    if (err != error.WouldBlock) return err;
                    if (std.c.flock(fd, std.c.LOCK.UN) != 0) return error.StateLockFailed;
                }
            }
            _ = std.c.poll(&none, 0, 10);
        }
        return error.StateBusy;
    }
    fn openLocked(self: Guard, cancel: ?*const os.Cancel) !Draft {
        const dir = self.lane.dir;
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
    // Backups can restore old credentials and apparently clean locks. Never evict a suspect token.
    const Stamp = struct {
        token: [32]u8,
        predecessor: [32]u8,
        state: union(enum) { unknown, damaged, waiting: [32]u8, retired: [32]u8 },
    };
    const History = struct {
        stamps: [16]Stamp = undefined,
        used: usize = 0,
        overflow: bool = false,

        // Learning about a new uncertain exchange is independent of whether we'd accept its input.
        fn record(self: *History, entry: Stamp) void {
            for (self.stamps[0..self.used]) |*old| {
                if (!std.mem.eql(u8, &old.token, &entry.token)) continue;
                if (old.state == .unknown) return;
                if (entry.state == .unknown) {
                    old.state = .unknown;
                    return;
                }
                if (std.mem.eql(u8, &old.predecessor, &entry.predecessor)) {
                    if (old.state == .damaged) old.* = entry else if (entry.state == .waiting) {
                        const expected = if (old.state == .retired) old.state.retired else old.state.waiting;
                        // Two different receipts for the same input cannot both be authoritative.
                        if (!std.mem.eql(u8, &expected, &entry.state.waiting)) old.state = .unknown;
                    }
                    return;
                }
                if (old.state == .waiting and entry.state == .waiting and std.mem.eql(u8, &old.state.waiting, &entry.predecessor)) {
                    const expected = old.state.waiting;
                    old.state = .{ .retired = expected };
                }
            }
            if (self.used == self.stamps.len) {
                self.overflow = true;
                return;
            }
            self.stamps[self.used] = entry;
            self.used += 1;
        }
        fn rejects(self: *History, digest: *const [32]u8, grant: *const [32]u8, confirmed: bool) bool {
            var match: ?*Stamp = null;
            for (self.stamps[0..self.used]) |*item| {
                if (std.mem.eql(u8, grant, &item.predecessor)) return true;
                if (!std.mem.eql(u8, &item.token, digest)) continue;
                switch (item.state) {
                    .unknown, .damaged => return true,
                    .retired => {},
                    .waiting => |expected| {
                        if (!std.mem.eql(u8, grant, &expected)) return true;
                        match = item;
                    },
                }
            }
            if (confirmed) if (match) |item| {
                const expected = item.state.waiting;
                item.state = .{ .retired = expected };
            };
            return false;
        }
    };
    reader: Reader,
    uncertain: [count]History = @splat(.{}),
    pub fn init(location: dirs.Location) !Store {
        return .{ .reader = try Reader.init(private, location) };
    }
    pub fn deinit(self: *Store) void {
        self.reader.deinit();
        std.crypto.secureZero(u8, std.mem.asBytes(&self.uncertain));
    }
    const Observation = union(enum) { check, confirmed, uncertain, damaged, deferred: OAuth };
    fn suspect(self: *Store, id: Provider, value: ?Credential, marked: bool) bool {
        return self.track(id, value, if (marked) .uncertain else .check);
    }
    fn track(self: *Store, id: Provider, value: ?Credential, observation: Observation) bool {
        const marked = observation != .check and observation != .confirmed;
        const current = value orelse return marked;
        if (current != .oauth) return marked;
        var digest = Deferred.token(current.oauth);
        defer std.crypto.secureZero(u8, &digest);
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        const known = &self.uncertain[@backingInt(id)];
        if (known.overflow) return true;
        if (known.used == 0 and !marked) return false;
        const grant = Deferred.fingerprint(private, current.oauth) catch {
            if (marked) known.overflow = true;
            return true;
        };
        if (!marked) return known.rejects(&digest, &grant, observation == .confirmed);
        known.record(.{ .token = digest, .predecessor = grant, .state = switch (observation) {
            .damaged => .damaged,
            .uncertain => .unknown,
            .deferred => |v| if (std.mem.eql(u8, v.refresh, current.oauth.refresh)) .{ .waiting = Deferred.fingerprint(private, v) catch {
                known.overflow = true;
                return true;
            } } else .unknown,
            else => unreachable,
        } });
        return true;
    }
    fn blocked(self: *Store, lane: *const Lane, id: Provider, value: ?Credential) bool {
        if (!lane.pending()) return self.track(id, value, .confirmed);
        if (lane.length == 1 and lane.validHeader()) return self.suspect(id, value, true);
        // An unreadable backup is not evidence of a second exchange.
        const saved = Deferred.read(lane, id, true) catch return self.track(id, value, .damaged);
        // The verified record identifies the spent input even when auth.json is absent or newer.
        const next = saved.credential().oauth;
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        const history = &self.uncertain[@backingInt(id)];
        var entry = Stamp{ .token = saved.before_token, .predecessor = saved.before, .state = .unknown };
        if (std.mem.eql(u8, &saved.before_token, &Deferred.token(next))) {
            const after = Deferred.fingerprint(lane.arena, next) catch {
                history.overflow = true;
                return true;
            };
            entry.state = .{ .waiting = after };
        }
        history.record(entry);
        return true;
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
        return self.logout(id, false, cancel);
    }
    pub fn logout(self: *Store, id: Provider, review: bool, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .{ .delete = review }, cancel);
    }
    /// A missing lock is not evidence that a previously pending rotation was resolved.
    pub fn pending(self: *Store, id: Provider, cancel: *const os.Cancel) !?bool {
        try cancel.check();
        const dir = try self.reader.open(false) orelse return null;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        const lane: ?Lane = Lane.acquire(pool.allocator(), dir, &self.reader, lock_names[@backingInt(id)], .inspect, cancel) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (lane) |lock| lock.close();
        try self.reader.verifyTarget(dir.root);
        const lease = try self.reader.borrow(cancel, false);
        defer if (lease) |v| v.close();
        if (lease) |v| try v.check(cancel);
        const current = if (lease) |v| v.data.values[@backingInt(id)] else null;
        if (lane) |*lock| return self.blocked(lock, id, current);
        return if (self.suspect(id, current, false)) true else null;
    }
    pub fn rotate(self: *Store, id: Provider, rotation: Rotation, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .{ .rotate = rotation }, cancel);
    }
    pub fn recover(self: *Store, id: Provider, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .recover, cancel);
    }
    fn write(self: *Store, id: Provider, change: Change, cancel: *const os.Cancel) !Outcome {
        try cancel.check();
        const review = switch (change) {
            .modify => change.modify.review,
            .delete => change.delete,
            else => false,
        };
        const dir = try self.reader.open(change == .modify) orelse return if (change == .recover) error.RotationNeedsReview else .unchanged;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        var lane = Lane.acquire(pool.allocator(), dir, &self.reader, lock_names[@backingInt(id)], if (change == .recover) .recover else if (review) .restore else .create, cancel) catch |err| {
            if (change == .recover and err == error.FileNotFound) return error.RotationNeedsReview;
            return err;
        };
        defer lane.close();
        const guard = Guard{ .lane = &lane, .reader = &self.reader };
        if (change == .rotate) return self.exchange(guard, id, change.rotate, cancel);
        var draft = try guard.readLocked(cancel);
        defer draft.target.close();
        try cancel.check();
        const previous = draft.data.values[@backingInt(id)];
        const uncertain = self.blocked(&lane, id, previous);
        if (!lane.validHeader()) {
            if (change == .recover) return error.RotationNeedsReview;
            // Explicit replacement can discard a damaged signature, not an unrelated private file.
            _ = Deferred.read(&lane, id, false) catch return error.RotationNeedsReview;
        }
        if (change == .recover) {
            if (!lane.pending()) return if (uncertain) error.RotationNeedsReview else .unchanged;
            const saved = Deferred.read(&lane, id, true) catch return error.RotationNeedsReview;
            const old = previous orelse return error.RotationNeedsReview;
            const value = saved.credential();
            try validate(value);
            if (self.suspect(id, value, false)) return error.RotationNeedsReview;
            if (old.same(value)) {
                try lane.mark(false);
                _ = self.track(id, value, .confirmed);
                return .unchanged;
            }
            if (old != .oauth or !std.mem.eql(u8, &saved.before_token, &Deferred.token(old.oauth)) or !std.mem.eql(u8, &saved.before, &try Deferred.fingerprint(lane.arena, old.oauth))) return error.RotationNeedsReview;
            draft.data.set(id, value);
        } else if (change == .modify) {
            const next = try change.modify.apply(change.modify.ctx, previous);
            try cancel.check();
            const value = next orelse return .unchanged;
            try validate(value);
            if (self.suspect(id, value, false)) return error.RotationNeedsReview;
            if (previous) |old| {
                if ((review or uncertain) and old == .oauth and value == .oauth and std.mem.eql(u8, old.oauth.refresh, value.oauth.refresh)) return error.RotationNeedsReview;
                if (old.same(value)) {
                    if (lane.pending()) try lane.mark(false);
                    return .unchanged;
                }
            }
            draft.data.set(id, value);
        } else {
            if (previous == null) {
                if (lane.pending()) try lane.mark(false);
                return .unchanged;
            }
            draft.data.values[@backingInt(id)] = null;
        }
        return self.publish(guard, id, &draft, cancel);
    }
    fn exchange(self: *Store, guard: Guard, id: Provider, op: Rotation, cancel: *const os.Cancel) !Outcome {
        const lane = guard.lane;
        const previous = blk: {
            const draft = try guard.readLocked(cancel);
            defer draft.target.close();
            const stored = draft.data.values[@backingInt(id)];
            if (self.blocked(lane, id, stored)) return error.RotationNeedsReview;
            const old = stored orelse return .unchanged;
            if (old != .oauth or old.oauth.expires > op.expires_by) return .unchanged;
            break :blk old;
        };
        // Release both the file and directory locks. Only this provider is busy during the exchange.
        if (std.c.flock(lane.dir.root.fd, std.c.LOCK.UN) != 0) return error.StateLockFailed;
        try cancel.check();
        lane.mark(true) catch |err| return if (lane.pending()) error.RotationNeedsReview else err;
        guard.verifyTarget(lane.dir.root) catch return error.RotationNeedsReview;
        cancel.check() catch |err| {
            lane.mark(false) catch return error.RotationNeedsReview;
            return err;
        };
        const value = op.request(op.ctx, previous.oauth) catch {
            _ = self.suspect(id, previous, true);
            return error.RotationOutcomeUnknown;
        };
        const result = self.finishRotation(guard, id, previous, .{ .oauth = value }) catch |err| {
            if (err == error.RotationDeferred) {
                _ = self.track(id, previous, .{ .deferred = value });
            } else if (err != error.AppliedButCleanupFailed) _ = self.suspect(id, previous, true);
            return switch (err) {
                error.RotationDeferred, error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.AppliedButMarkerFailed, error.AppliedButCleanupAndMarkerFailed, error.StagingCleanupFailed => err,
                else => error.RotationNotSaved,
            };
        };
        return result;
    }
    fn finishRotation(self: *Store, guard: Guard, id: Provider, previous: Credential, next: Credential) !Outcome {
        // Nothing after the single-use exchange borrows the caller's cancellation source.
        try validate(next);
        if (previous.same(next)) return error.RotationNotSaved;
        var draft = guard.afterExchange() catch |err| {
            if (err != error.StateBusy) return err;
            try guard.verifyTarget(guard.lane.dir.root);
            try Deferred.save(guard.lane, id, previous.oauth, next.oauth);
            return error.RotationDeferred;
        };
        defer draft.target.close();
        if (!previous.same(draft.data.values[@backingInt(id)] orelse return error.FileChanged)) return error.FileChanged;
        draft.data.set(id, next);
        return self.publish(guard, id, &draft, null);
    }
    fn publish(self: *Store, guard: Guard, id: Provider, draft: *Draft, cancel: ?*const os.Cancel) !Outcome {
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
        if (guard.lane.pending()) guard.lane.mark(false) catch return if (cleanup_failed) error.AppliedButCleanupAndMarkerFailed else error.AppliedButMarkerFailed;
        _ = self.track(id, draft.data.values[@backingInt(id)], .confirmed);
        if (cleanup_failed) return error.AppliedButCleanupFailed;
        return .committed;
    }
};

test "a repeated transition is idempotent but conflicting successors cannot authorize one another" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    const old = Credential{ .oauth = .{ .access = "first", .refresh = "reusable", .expires = 1 } };
    var next = old;
    next.oauth.expires = 2;
    var other = next;
    other.oauth.access = "different";
    try std.testing.expect(store.track(.openai, old, .{ .deferred = next.oauth }));
    try std.testing.expect(!store.track(.openai, next, .confirmed));
    try std.testing.expect(store.track(.openai, old, .{ .deferred = next.oauth }));
    try std.testing.expect(!store.track(.openai, next, .confirmed));
    try std.testing.expect(store.track(.openai, old, .{ .deferred = other.oauth }));
    try std.testing.expect(store.track(.openai, next, .confirmed));
}

test "uncertain refresh history never evicts a token and exhaustion is provider-local" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    var value = Credential{ .oauth = .{ .access = "example", .refresh = "", .expires = 1 } };
    var buf: [16]u8 = undefined;
    for (0..17) |i| {
        value.oauth.refresh = try std.fmt.bufPrint(&buf, "test-{d}", .{i});
        try std.testing.expect(store.suspect(.openai, value, true));
    }
    value.oauth.refresh = "outside-budget";
    try std.testing.expect(store.suspect(.openai, value, false));
    try std.testing.expect(!store.suspect(.google, value, false));
    try std.testing.expect(!store.suspect(.openai, .{ .api_key = "example" }, false));
}
