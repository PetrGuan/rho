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
const tree = @import("../platform/path.zig");

const private = @import("key.zig").private;
pub const Key = @import("key.zig").Key;

// Metadata is a closed vocabulary. A file key or a source string is never echoed as a label.
pub const Provider = enum { openai, anthropic, google, @"github-copilot", openrouter, @"kimi-coding", meta, xai };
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
    context: ?Context = null,

    pub const Context = struct {
        client_id: Bytes,
        scope: Bytes,
        nonce: ?Bytes = null,

        fn same(left: ?Context, right: ?Context) bool {
            if (left == null or right == null) return left == null and right == null;
            return std.mem.eql(u8, left.?.client_id, right.?.client_id) and std.mem.eql(u8, left.?.scope, right.?.scope) and
                std.mem.eql(u8, left.?.nonce orelse "", right.?.nonce orelse "");
        }
    };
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
            .oauth => |v| v.expires == other.oauth.expires and OAuth.Context.same(v.context, other.oauth.context) and std.mem.eql(u8, v.access, other.oauth.access) and std.mem.eql(u8, v.refresh, other.oauth.refresh),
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

fn bounded(bytes: Bytes, max: usize) !void {
    if (bytes.len == 0 or bytes.len > max or !std.unicode.utf8ValidateSlice(bytes) or std.mem.findAny(u8, bytes, "\x00\r\n") != null) return error.InvalidCredentialStore;
}
fn requireLiteral(value: Bytes) !void {
    if (value[0] == '!' or value[0] == '$') return error.UnsupportedCredentialSource;
}
fn validate(value: Credential) !void {
    switch (value) {
        .api_key => |key| try bounded(key, @import("key.zig").max_key),
        .oauth => |oauth| {
            try bounded(oauth.access, 16384);
            try bounded(oauth.refresh, 16384);
            if (oauth.context) |info| {
                try bounded(info.client_id, 1024);
                try bounded(info.scope, 4096);
                if (info.nonce) |nonce| try bounded(nonce, 1024);
            }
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
        .oauth => blk: {
            var context: ?OAuth.Context = null;
            if (wire.field(v, "context")) |info| {
                if (info != .object or info.object.count() != (if (wire.field(info, "nonce") != null) @as(usize, 3) else 2)) return error.InvalidCredentialStore;
                context = .{ .client_id = try required(info, "client_id"), .scope = try required(info, "scope"), .nonce = try wire.str(info, "nonce") };
            }
            if (v.object.count() != (if (context != null) @as(usize, 5) else 4)) return error.InvalidCredentialStore;
            break :blk .{ .oauth = .{ .access = try required(v, "access"), .refresh = try required(v, "refresh"), .expires = try wire.number(v, "expires") orelse return error.InvalidCredentialStore, .context = context } };
        },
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
                .oauth => |oauth| try w.write(.{ .type = Kind.oauth, .access = oauth.access, .refresh = oauth.refresh, .expires = oauth.expires, .context = oauth.context }),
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
const Operation = @import("history.zig").Operation;
const Deferred = struct {
    operation: Operation,
    provider: Provider,
    before: [32]u8,
    before_token: [32]u8,
    access: Bytes,
    refresh: Bytes,
    expires: u64,
    context: ?OAuth.Context = null,

    fn fingerprint(a: Allocator, old: OAuth) ![32]u8 {
        var digest: [32]u8 = undefined;
        const bytes = try wire.encode(a, .{ .access = old.access, .refresh = old.refresh, .expires = old.expires, .context = old.context });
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
        const record = Deferred{ .operation = lane.active orelse return error.InvalidCredentialLock, .provider = id, .before = try fingerprint(lane.arena, previous), .before_token = token(previous), .access = value.access, .refresh = value.refresh, .expires = value.expires, .context = value.context };
        try lane.preserve(try wire.encode(lane.arena, record));
    }
    fn credential(self: Deferred) Credential {
        return .{ .oauth = .{ .access = self.access, .refresh = self.refresh, .expires = self.expires, .context = self.context } };
    }
    fn read(lane: *const Lane, id: Provider) !Deferred {
        const raw = try lane.saved();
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
    preserve_marker: bool = false,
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
    const History = @import("history.zig").History;
    reader: Reader,
    uncertain: [count]History = @splat(.{}),
    pub fn init(location: dirs.Location) !Store {
        return .{ .reader = try Reader.init(private, location) };
    }
    pub fn deinit(self: *Store) void {
        self.reader.deinit();
        for (&self.uncertain) |*history| history.stamps.deinit(private);
    }
    pub fn oauthSealed(self: *Store, id: Provider) bool {
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        return self.uncertain[@backingInt(id)].sealed;
    }
    fn needsMarker(self: *Store, id: Provider) bool {
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        return self.uncertain[@backingInt(id)].needs_marker;
    }
    fn requireMarker(self: *Store, id: Provider, needed: bool) void {
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        self.uncertain[@backingInt(id)].needs_marker = needed;
    }
    fn unidentified(self: *Store, id: Provider) void {
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        const history = &self.uncertain[@backingInt(id)];
        history.needs_marker = true;
        // A torn intent can name a different account than either the receipt or the current
        // file. Never infer which OAuth token is safe from unchecked bytes, even after logout.
        history.sealed = true;
    }
    const Observation = union(enum) { check, confirmed, uncertain, deferred: OAuth };
    fn suspect(self: *Store, id: Provider, value: ?Credential, marked: bool) bool {
        return self.track(id, value, if (marked) .uncertain else .check);
    }
    fn track(self: *Store, id: Provider, value: ?Credential, observation: Observation) bool {
        return self.trackOperation(id, value, observation, null);
    }
    fn trackOperation(self: *Store, id: Provider, value: ?Credential, observation: Observation, operation: ?Operation) bool {
        const marked = observation != .check and observation != .confirmed;
        const current = value orelse return marked;
        if (current != .oauth) return marked;
        var digest = Deferred.token(current.oauth);
        defer std.crypto.secureZero(u8, &digest);
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        const known = &self.uncertain[@backingInt(id)];
        if (known.sealed) return true;
        if (known.stamps.items.len == 0 and !marked) return false;
        const grant = Deferred.fingerprint(private, current.oauth) catch {
            if (marked) known.sealed = true;
            return true;
        };
        if (!marked) return known.rejects(&digest, &grant, observation == .confirmed);
        known.record(private, .{ .operation = operation, .token = digest, .predecessor = grant, .state = switch (observation) {
            .uncertain => .unknown,
            .deferred => |v| .{ .issued = .{
                .changed_token = !std.mem.eql(u8, v.refresh, current.oauth.refresh),
                .successor = Deferred.fingerprint(private, v) catch {
                    known.sealed = true;
                    return true;
                },
            } },
            else => unreachable,
        } });
        return true;
    }
    // Observe the receipt before parsing auth.json. A damaged prefix forbids installation,
    // but doesn't erase evidence from an intact, checksummed body.
    fn observe(self: *Store, lane: *const Lane, id: Provider) ?Deferred {
        if (!lane.pending()) return null;
        self.requireMarker(id, true);
        if (lane.length == 1) {
            if (!lane.placeholder()) self.unidentified(id);
            return null;
        }
        // A partial restore can mix two operations. Observe each half independently;
        // only the matching receipt may replace an intent in history.
        const intent = lane.intent();
        if (intent) |prior| {
            self.reader.gate.lock();
            defer self.reader.gate.unlock();
            self.uncertain[@backingInt(id)].record(private, .{ .operation = prior.operation, .token = prior.token, .predecessor = prior.before, .state = .unknown });
        } else self.unidentified(id);
        const saved = Deferred.read(lane, id) catch return null;
        const next = saved.credential().oauth;
        self.reader.gate.lock();
        defer self.reader.gate.unlock();
        const history = &self.uncertain[@backingInt(id)];
        history.record(private, .{ .operation = saved.operation, .token = saved.before_token, .predecessor = saved.before, .state = .{ .issued = .{
            .changed_token = !std.mem.eql(u8, &saved.before_token, &Deferred.token(next)),
            .successor = Deferred.fingerprint(lane.arena, next) catch {
                history.sealed = true;
                return null;
            },
        } } });
        if (intent) |prior| {
            if (!std.mem.eql(u8, &prior.operation, &saved.operation) or !std.mem.eql(u8, &prior.token, &saved.before_token) or !std.mem.eql(u8, &prior.before, &saved.before)) return null;
        }
        return saved;
    }
    fn blocked(self: *Store, lane: *const Lane, id: Provider, value: ?Credential) bool {
        if (lane.pending()) return true;
        const denied = self.track(id, value, .confirmed);
        self.requireMarker(id, denied);
        return denied;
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
        return self.inspect(id, .api_key, cancel) catch |err| {
            if (err != error.Aborted) self.reader.forgetSecrets();
            return err;
        };
    }
    /// A literal-key command cannot resolve a pending exchange or replace a different login.
    pub fn changeKey(self: *Store, id: Provider, before: ?Bytes, after: ?Bytes, cancel: *const os.Cancel) !Outcome {
        try cancel.check();
        if (self.needsMarker(id)) return error.RotationNeedsReview;
        if (after) |value| {
            try validate(.{ .api_key = value });
            try requireLiteral(value);
            if (id == .openai) try @import("key.zig").validateOpenAI(value);
        } else if (before == null) {
            const found = try self.readKey(id, cancel) orelse return .unchanged;
            found.deinit();
            return error.CredentialChanged;
        }
        const dir = try self.reader.open(before == null) orelse return error.CredentialChanged;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        var lane = Lane.acquire(pool.allocator(), dir, &self.reader, lock_names[@backingInt(id)], .change_key, cancel) catch |err| {
            if (err == error.RotationNeedsReview) return self.needReview(id);
            return err;
        };
        defer lane.close();
        const guard = Guard{ .lane = &lane, .reader = &self.reader };
        var draft = try guard.readLocked(cancel);
        defer draft.target.close();
        try cancel.check();
        const previous = draft.data.values[@backingInt(id)];
        if (previous) |old| {
            if (old != .api_key) return error.CredentialChanged;
            try requireLiteral(old.api_key);
            if (before == null or !std.mem.eql(u8, old.api_key, before.?)) return error.CredentialChanged;
            if (after) |value| if (std.mem.eql(u8, old.api_key, value)) return .unchanged;
        } else if (before != null) return error.CredentialChanged;
        if (after) |value| draft.data.set(id, .{ .api_key = value }) else draft.data.values[@backingInt(id)] = null;
        if (try self.save(guard, &draft, cancel)) return error.AppliedButCleanupFailed;
        return .committed;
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
    /// Capture both revisions without keeping either lock across the host's local inspection.
    pub const Check = struct {
        pending: ?bool,
        kind: ?Kind = null,
        credentials: ?std.c.Stat = null,
        marker: ?std.c.Stat = null,

        fn same(before: ?std.c.Stat, after: ?std.c.Stat) bool {
            if (before == null or after == null) return before == null and after == null;
            return dirs.Directory.sameVersion(before.?, after.?);
        }
        pub fn verify(self: Check, store: *Store, id: Provider, inspected: ?Kind, cancel: *const os.Cancel) !void {
            try cancel.check();
            if (inspected == .oauth and store.oauthSealed(id)) return error.RotationNeedsReview;
            if (inspected != self.kind) return error.CredentialChanged;
            try self.verifyFiles(store, id, .availability);
        }
        fn verifyFiles(self: Check, store: *Store, id: Provider, comptime mode: Inspection) !void {
            const dir = try store.reader.open(false) orelse {
                if (self.credentials != null or self.marker != null) return error.CredentialChanged;
                return;
            };
            defer dir.close();
            const credentials = try tree.lookup(dir.root.fd, filename);
            const marker = try tree.lookup(dir.root.fd, lock_names[@backingInt(id)].ptr);
            if (mode == .api_key and marker != null and marker.?.size != 0) return store.needReview(id);
            if (!same(self.credentials, credentials) or !same(self.marker, marker)) return error.CredentialChanged;
        }
    };

    /// A missing lock is not evidence that a previously pending rotation was resolved.
    pub fn pending(self: *Store, id: Provider, cancel: *const os.Cancel) !?bool {
        return (try self.check(id, cancel)).pending;
    }
    pub fn check(self: *Store, id: Provider, cancel: *const os.Cancel) !Check {
        return self.inspect(id, .availability, cancel);
    }
    /// Borrow only the short-lived access value. The refresh credential stays in the store.
    pub fn withAccess(self: *Store, id: Provider, cancel: *const os.Cancel, receiver: anytype) !void {
        defer self.reader.forgetSecrets();
        const state = try self.check(id, cancel);
        if (state.pending == true) return error.RotationNeedsReview;
        const lease = try self.reader.borrow(cancel, false) orelse return error.AccountNotLoggedIn;
        defer lease.close();
        try lease.check(cancel);
        if (!Check.same(state.credentials, lease.version())) return error.CredentialChanged;
        const current = lease.data.values[@backingInt(id)] orelse return error.AccountNotLoggedIn;
        if (current != .oauth or current.oauth.context == null) return error.UnsupportedCredentialSource;
        try state.verify(self, id, .oauth, cancel);
        try receiver.accept(current.oauth.access, current.oauth.expires, current.oauth.context.?, state);
    }
    pub const DispatchLock = struct {
        dir: dirs.Directory,
        lane: Lane,
        held: bool = true,

        pub fn release(self: *DispatchLock) void {
            if (!self.held) return;
            self.held = false;
            self.lane.close();
            self.dir.close();
        }
    };
    /// Resolution may have blocked without a lock. Serialize final verification with other writers.
    pub fn pinDispatch(self: *Store, a: Allocator, id: Provider, revision: Check, cancel: *const os.Cancel) !DispatchLock {
        const dir = try self.reader.observeRoot() orelse return error.CredentialChanged;
        errdefer dir.close();
        const lane = try Lane.acquire(a, dir, &self.reader, lock_names[@backingInt(id)], .inspect, cancel);
        errdefer lane.close();
        if (lane.pending() or self.needsMarker(id)) return error.RotationNeedsReview;
        try self.reader.verifyTarget(dir.root);
        try revision.verify(self, id, .oauth, cancel);
        return .{ .dir = dir, .lane = lane };
    }
    // A literal-only transport cannot reconcile a pending exchange, even if its marker disappears.
    fn needReview(self: *Store, id: Provider) error{RotationNeedsReview} {
        self.requireMarker(id, true);
        return error.RotationNeedsReview;
    }
    const Inspection = enum { availability, api_key };
    fn inspect(self: *Store, id: Provider, comptime mode: Inspection, cancel: *const os.Cancel) !(if (mode == .api_key) ?Key else Check) {
        try cancel.check();
        if (mode == .api_key and self.needsMarker(id)) return error.RotationNeedsReview;
        const dir = try self.reader.observeRoot() orelse {
            if (mode == .availability) return .{ .pending = if (self.needsMarker(id)) true else null };
            try (Check{ .pending = null }).verifyFiles(self, id, mode);
            return null;
        };
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        const lane: ?Lane = Lane.acquire(pool.allocator(), dir, &self.reader, lock_names[@backingInt(id)], if (mode == .api_key) .api_key else .inspect, cancel) catch |err| switch (err) {
            error.FileNotFound => null,
            error.RotationNeedsReview => return self.needReview(id),
            else => return err,
        };
        defer if (lane) |lock| lock.close();
        // Capture the marker before the potentially blocking read, not after it.
        const marker = if (lane) |lock| try tree.stat(lock.fd) else null;
        if (mode == .api_key and marker != null and marker.?.size != 0) return self.needReview(id);
        try self.reader.verifyTarget(dir.root);
        if (mode == .availability) if (lane) |*lock| {
            _ = self.observe(lock, id);
        };
        const lease = try self.reader.borrow(cancel, false);
        defer if (lease) |v| v.close();
        if (lease) |v| try v.check(cancel);
        const current = if (lease) |v| v.data.values[@backingInt(id)] else null;
        const state = Check{
            .pending = if (mode == .api_key) false else if (lane) |*lock| self.blocked(lock, id, current) else if (self.needsMarker(id) or self.suspect(id, current, false)) true else null,
            .kind = if (current) |v| std.meta.activeTag(v) else null,
            .credentials = if (lease) |v| v.version() else null,
            .marker = marker,
        };
        if (mode == .availability) return state;
        try state.verifyFiles(self, id, mode);
        const value = current orelse return null;
        if (value != .api_key) return error.UnsupportedCredentialSource;
        try requireLiteral(value.api_key);
        const bytes = try private.dupe(u8, value.api_key);
        errdefer private.free(bytes);
        try lease.?.check(cancel);
        return .{ .bytes = bytes };
    }
    pub fn rotate(self: *Store, id: Provider, rotation: Rotation, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .{ .rotate = rotation }, cancel);
    }
    pub fn recover(self: *Store, id: Provider, cancel: *const os.Cancel) !Outcome {
        return self.write(id, .recover, cancel);
    }
    fn write(self: *Store, id: Provider, change: Change, cancel: *const os.Cancel) !Outcome {
        try cancel.check();
        const review = self.needsMarker(id) or switch (change) {
            .modify => change.modify.review,
            .delete => change.delete,
            else => false,
        };
        if (change == .rotate and review) return error.RotationNeedsReview;
        const dir = try self.reader.open(change == .modify) orelse return if (change == .recover or review) error.RotationNeedsReview else .unchanged;
        defer dir.close();
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        var lane = Lane.acquire(pool.allocator(), dir, &self.reader, lock_names[@backingInt(id)], if (change == .recover) .recover else if (review) .restore else .create, cancel) catch |err| {
            if (change == .recover and err == error.FileNotFound) return error.RotationNeedsReview;
            return err;
        };
        defer lane.close();
        const record = self.observe(&lane, id);
        const unrecognized = record == null and lane.needsInput() and (lane.length != 1 or !lane.validHeader());
        const guard = Guard{ .lane = &lane, .reader = &self.reader, .preserve_marker = unrecognized };
        if (change == .rotate and !lane.pending()) return self.exchange(guard, id, change.rotate, cancel);
        var draft = try guard.readLocked(cancel);
        defer draft.target.close();
        try cancel.check();
        const previous = draft.data.values[@backingInt(id)];
        const uncertain = self.blocked(&lane, id, previous);
        if (change == .rotate) return error.RotationNeedsReview;
        if (unrecognized and (change != .delete or previous == null)) return error.RotationNeedsReview;
        if (change == .recover) {
            if (!lane.pending()) return if (uncertain) error.RotationNeedsReview else .unchanged;
            if (!lane.validHeader()) return error.RotationNeedsReview;
            const saved = record orelse return error.RotationNeedsReview;
            const old = previous orelse return error.RotationNeedsReview;
            const value = saved.credential();
            try validate(value);
            if (self.suspect(id, value, false)) return error.RotationNeedsReview;
            if (old.same(value)) {
                try lane.clear();
                _ = self.track(id, value, .confirmed);
                self.requireMarker(id, false);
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
                    if (lane.pending()) try lane.clear();
                    self.requireMarker(id, false);
                    return .unchanged;
                }
            }
            draft.data.set(id, value);
        } else {
            if (previous == null) {
                if (lane.pending()) try lane.clear();
                self.requireMarker(id, false);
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
        {
            self.reader.gate.lock();
            defer self.reader.gate.unlock();
            try self.uncertain[@backingInt(id)].reserve(private);
        }
        const input = try Deferred.fingerprint(lane.arena, previous.oauth);
        lane.arm(input, Deferred.token(previous.oauth)) catch |err| {
            // No provider call yet. A partial intent must not look like an uncertain exchange.
            lane.clear() catch return error.RotationNeedsReview;
            return err;
        };
        const operation = lane.active.?;
        guard.verifyTarget(lane.dir.root) catch |err| {
            lane.clear() catch return error.RotationNeedsReview;
            return err;
        };
        cancel.check() catch |err| {
            lane.clear() catch return error.RotationNeedsReview;
            return err;
        };
        self.requireMarker(id, true);
        const value = op.request(op.ctx, previous.oauth) catch |err| {
            // A definitive refusal without issuance did not consume the old grant.
            if ((err == error.AccountRateLimited and id == .@"kimi-coding") or
                (err == error.MetaSetupRequired and id == .meta))
            {
                lane.clear() catch return error.RotationNeedsReview;
                self.requireMarker(id, false);
                return err;
            }
            _ = self.trackOperation(id, previous, .uncertain, operation);
            return switch (err) {
                error.AccountReauthorizationRequired => err,
                else => error.RotationOutcomeUnknown,
            };
        };
        const next = Credential{ .oauth = value };
        validate(next) catch {
            _ = self.trackOperation(id, previous, .uncertain, operation);
            return error.RotationNotSaved;
        };
        // The provider response is a fact even if the filesystem later rejects the write.
        _ = self.trackOperation(id, previous, .{ .deferred = value }, operation);
        if (self.suspect(id, next, false)) return error.RotationNotSaved;
        return self.finishRotation(guard, id, previous, next) catch |err| switch (err) {
            error.RotationDeferred, error.AppliedButCleanupFailed, error.AppliedButMarkerFailed, error.AppliedButCleanupAndMarkerFailed => return err,
            error.WriteOutcomeUnknown, error.StagingCleanupFailed => return err,
            else => return error.RotationNotSaved,
        };
    }
    fn finishRotation(self: *Store, guard: Guard, id: Provider, previous: Credential, next: Credential) !Outcome {
        // Nothing after the single-use exchange borrows the caller's cancellation source.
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
    // Return a cleanup failure separately: a confirmed file exchange still needs marker handling.
    fn save(self: *Store, guard: Guard, draft: *Draft, cancel: ?*const os.Cancel) !bool {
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
        return cleanup_failed;
    }
    fn publish(self: *Store, guard: Guard, id: Provider, draft: *Draft, cancel: ?*const os.Cancel) !Outcome {
        const cleanup_failed = try self.save(guard, draft, cancel);
        // Failure to remove the old staged file does not undo a confirmed publication.
        const marker_failure = if (cleanup_failed) error.AppliedButCleanupAndMarkerFailed else error.AppliedButMarkerFailed;
        if (guard.preserve_marker) return marker_failure;
        if (guard.lane.pending()) guard.lane.clear() catch return marker_failure;
        _ = self.track(id, draft.data.values[@backingInt(id)], .confirmed);
        self.requireMarker(id, false);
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

test "conflicting successors stay quarantined even if both have different refresh tokens" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    const old = Credential{ .oauth = .{ .access = "one", .refresh = "first", .expires = 1 } };
    var next = old;
    next.oauth.refresh = "second";
    var other = old;
    other.oauth.refresh = "third";
    try std.testing.expect(store.track(.openai, old, .{ .deferred = next.oauth }));
    try std.testing.expect(!store.track(.openai, next, .confirmed));
    try std.testing.expect(store.track(.openai, old, .{ .deferred = other.oauth }));
    try std.testing.expect(store.track(.openai, next, .confirmed));
    try std.testing.expect(store.track(.openai, other, .confirmed));
}

test "observing B to C then A to B does not strand the confirmed C" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    const a = Credential{ .oauth = .{ .access = "one", .refresh = "reusable", .expires = 1 } };
    var b = a;
    b.oauth.expires = 2;
    var c = a;
    c.oauth.expires = 3;
    try std.testing.expect(store.track(.openai, b, .{ .deferred = c.oauth }));
    try std.testing.expect(!store.track(.openai, c, .confirmed));
    try std.testing.expect(store.track(.openai, a, .{ .deferred = b.oauth }));
    try std.testing.expect(store.track(.openai, a, .confirmed));
    try std.testing.expect(store.track(.openai, b, .confirmed));
    try std.testing.expect(!store.track(.openai, c, .confirmed));
}

test "explaining an observed intent still checks later receipts for conflicting inputs" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    const a = Credential{ .oauth = .{ .access = "a", .refresh = "first", .expires = 1 } };
    const b = Credential{ .oauth = .{ .access = "b", .refresh = "second", .expires = 2 } };
    const c = Credential{ .oauth = .{ .access = "c", .refresh = "third", .expires = 3 } };
    const op: Operation = @splat(7);
    try std.testing.expect(store.trackOperation(.openai, a, .uncertain, op));
    try std.testing.expect(store.track(.openai, c, .{ .deferred = b.oauth }));
    try std.testing.expect(store.trackOperation(.openai, a, .{ .deferred = b.oauth }, op));
    try std.testing.expect(store.track(.openai, b, .confirmed));
}

test "uncertain refresh history never evicts a token and exhaustion is provider-local" {
    var store = try Store.init(.{ .name = "/var/empty" });
    defer store.deinit();
    var value = Credential{ .oauth = .{ .access = "example", .refresh = "", .expires = 1 } };
    var buf: [16]u8 = undefined;
    for (0..Store.History.limit + 1) |i| {
        value.oauth.refresh = try std.fmt.bufPrint(&buf, "test-{d}", .{i});
        try std.testing.expect(store.suspect(.openai, value, true));
    }
    value.oauth.refresh = "outside-budget";
    try std.testing.expect(store.suspect(.openai, value, false));
    try std.testing.expect(!store.suspect(.google, value, false));
    try std.testing.expect(!store.suspect(.openai, .{ .api_key = "example" }, false));
}
