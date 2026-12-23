//! MCP OAuth state, keyed by server name and exact URL. A rotation that cannot
//! be confirmed remains sealed; a stale refresh token must never be replayed.
//! Pi mcp/src/oauth/auth-provider.ts and extensions/mcp/oauth.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const dirs = @import("../store/directory.zig");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const Target = @import("../platform/replace.zig").Target;
const private = @import("../auth/key.zig").private;
const wire = @import("../protocol/wire.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const filename = "mcp-auth.json";
const lock = ".auth-mcp.lock";
const maximum = 1024 * 1024;
const field_limit = 16384;
// Three JSON strings at worst-case escaping plus names, account and version.
const rotation_room = 3 * field_limit * 6 + 512;
// A JSON escape can produce a separate scanner token for each decoded byte.
const rotation_tokens = 3 * field_limit + 512;

fn canonicalScope(a: Allocator, raw: Bytes) !Bytes {
    if (raw.len > field_limit) return error.InvalidMcpGrant;
    var list: std.ArrayList(Bytes) = .empty;
    var words = std.mem.tokenizeScalar(u8, raw, ' ');
    while (words.next()) |word| {
        for (word) |b| if (b < 33 or b > 126 or b == '"' or b == '\\') return error.InvalidMcpGrant;
        try list.append(a, word);
    }
    std.mem.sortUnstable(Bytes, list.items, {}, struct {
        fn less(_: void, left: Bytes, right: Bytes) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    var used: usize = 0;
    for (list.items) |word| {
        if (used != 0 and std.mem.eql(u8, list.items[used - 1], word)) continue;
        list.items[used] = word;
        used += 1;
    }
    return std.mem.join(a, " ", list.items[0..used]);
}

pub const Stop = struct {
    caller: *const os.Cancel = &.{},
    shutdown: *const os.Cancel = &.{},
    pub fn check(self: Stop) !void {
        try self.caller.check();
        try self.shutdown.check();
    }
};

pub const Tokens = struct {
    access: Bytes,
    refresh: ?Bytes = null,
    scope: ?Bytes = null,
    pub fn jsonStringify(_: Tokens, _: *std.json.Stringify) !void {
        @compileError("MCP credentials are private");
    }
};

const Grant = struct {
    access: Bytes,
    refresh: Bytes,
    scope: Bytes,
    account: Bytes,
    version: u64,
    pending: bool = false,

    pub fn jsonStringify(_: Grant, _: *std.json.Stringify) !void {
        @compileError("Do not serialize an MCP grant outside its private store");
    }
    fn validate(self: Grant) !void {
        for ([_]Bytes{ self.access, self.refresh, self.account, self.scope }) |s| {
            if (s.len > field_limit or !std.unicode.utf8ValidateSlice(s)) return error.InvalidMcpGrant;
            for (s) |b| if (b < 32 or b == 127) return error.InvalidMcpGrant;
        }
        if (self.access.len == 0 or self.refresh.len == 0 or self.account.len != 32 or self.version > std.math.maxInt(i64)) return error.InvalidMcpGrant;
    }
    fn same(self: Grant, other: Grant) bool {
        return self.version == other.version and std.mem.eql(u8, self.account, other.account) and
            std.mem.eql(u8, self.access, other.access) and std.mem.eql(u8, self.refresh, other.refresh) and std.mem.eql(u8, self.scope, other.scope);
    }
};

const Locked = struct {
    dir: dirs.Directory,
    fd: c_int,
    location: dirs.Location,
    key: [64]u8,

    fn release(self: Locked) void {
        _ = c.close(self.fd);
        self.dir.close();
    }
    pub fn verifyTarget(self: Locked, root: tree.Root) !void {
        var scratch = std.heap.ArenaAllocator.init(private);
        defer scratch.deinit();
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const dir = try self.location.openUserFile(scratch.allocator(), try os.cwd(&buf), filename, false) orelse return error.FileChanged;
        defer dir.close();
        if (!tree.sameFile(try tree.stat(root.fd), try tree.stat(dir.root.fd))) return error.FileChanged;
        const now = try tree.lookup(root.fd, lock) orelse return error.FileChanged;
        if (!tree.sameFile(now, try tree.stat(self.fd)) or now.size != 0) return error.FileChanged;
        try dir.validate(now);
        try os.requireNoAcl(self.fd);
    }
    fn load(self: *const Locked, a: Allocator, target: Target) !Value {
        const original = target.original orelse return .{ .object = .empty };
        try self.dir.validate(original.info);
        if (original.info.size > maximum) return error.McpStoreFull;
        try os.requireNoAcl(original.fd);
        const doc = try wire.parseLimited(a, try target.read(a, null), maximum);
        if (doc != .object or doc.object.count() > 128) return error.InvalidMcpGrant;
        return doc;
    }
    fn read(self: *const Locked, doc: Value) !Grant {
        const row = wire.field(doc, &self.key) orelse return error.McpAuthorizationRequired;
        const pending = wire.field(row, "pending") orelse return error.InvalidMcpGrant;
        if (pending != .bool) return error.InvalidMcpGrant;
        const grant: Grant = .{
            .access = try wire.str(row, "access") orelse return error.InvalidMcpGrant,
            .refresh = try wire.str(row, "refresh") orelse return error.InvalidMcpGrant,
            .scope = try wire.str(row, "scope") orelse return error.InvalidMcpGrant,
            .account = try wire.str(row, "account") orelse return error.InvalidMcpGrant,
            .version = try wire.number(row, "version") orelse return error.InvalidMcpGrant,
            .pending = pending.bool,
        };
        try grant.validate();
        return grant;
    }
    fn save(self: *const Locked, a: Allocator, target: Target, doc: *Value, grant: ?Grant, reserve: bool) !void {
        var row_size: usize = 0;
        var row_tokens: usize = 0;
        if (grant) |g| {
            try g.validate();
            const row = try wire.encode(a, .{ .access = g.access, .refresh = g.refresh, .scope = g.scope, .account = g.account, .version = g.version, .pending = g.pending });
            row_size = row.len;
            if (reserve) row_tokens = try wire.tokenCount(a, row, maximum);
            try doc.object.put(a, &self.key, try wire.parse(a, row));
        } else _ = doc.object.orderedRemove(&self.key);
        if (doc.object.count() > 128) return error.McpStoreFull;
        const data = try wire.encode(a, doc.*);
        const tokens = wire.tokenCount(a, data, maximum) catch |err| switch (err) {
            error.LimitExceeded => return error.McpStoreFull,
            else => return err,
        };
        if (reserve and (data.len -| row_size > maximum - rotation_room or
            tokens -| row_tokens > @import("../limits.zig").max.tokens - rotation_tokens)) return error.McpStoreFull;
        try target.commitGuarded(data, null, self.*);
    }
};

pub const Store = struct {
    location: dirs.Location,
    key: [64]u8,
    contended: ?*std.atomic.Value(bool) = null,

    pub fn init(location: dirs.Location, name: Bytes, url: Bytes) !Store {
        if (location.project or name.len == 0 or url.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.InvalidMcpServer;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(name);
        hash.update("\x00");
        hash.update(url);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return .{ .location = location, .key = std.fmt.bytesToHex(digest, .lower) };
    }

    fn acquire(self: Store, a: Allocator, create: bool, stop: Stop) !Locked {
        try stop.check();
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const cwd = try os.cwd(&buf);
        const dir = try self.location.openUserFile(a, cwd, filename, create) orelse return error.McpAuthorizationRequired;
        errdefer dir.close();
        if (try tree.lookup(dir.root.fd, lock)) |info| try dir.validate(info);
        const fd = try std.posix.openat(dir.root.fd, lock, .{ .CREAT = true, .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true, .ACCMODE = .RDWR }, 0o600);
        errdefer _ = c.close(fd);
        const deadline = os.nowMs(.MONOTONIC) + 15_000;
        while (!try dirs.Directory.tryLock(fd)) {
            if (self.contended) |flag| flag.store(true, .release);
            try stop.check();
            if (os.nowMs(.MONOTONIC) >= deadline) return error.McpRefreshBusy;
            var fds: [0]c.pollfd = .{};
            _ = c.poll(&fds, 0, 10);
        }
        try stop.check();
        const locked: Locked = .{ .dir = dir, .fd = fd, .key = self.key, .location = self.location };
        try locked.verifyTarget(dir.root);
        return locked;
    }

    pub fn set(self: Store, tokens: ?Tokens, stop: Stop) !void {
        var pool = std.heap.ArenaAllocator.init(private);
        defer pool.deinit();
        const a = pool.allocator();
        const locked = try self.acquire(a, tokens != null, stop);
        defer locked.release();
        const target = try Target.open(locked.dir.root, filename, true, stop.caller);
        defer target.close();
        var doc = try locked.load(a, target);
        var id: [16]u8 = undefined;
        c.arc4random_buf(&id, id.len);
        const account = std.fmt.bytesToHex(id, .lower);
        try stop.check();
        try locked.save(a, target, &doc, if (tokens) |v| .{
            .account = &account,
            .version = 1,
            .access = v.access,
            .refresh = v.refresh orelse return error.InvalidMcpGrant,
            .scope = try canonicalScope(a, v.scope orelse ""),
        } else null, false);
    }

    pub fn get(self: Store, a: Allocator, stop: Stop) !Grant {
        const locked = try self.acquire(a, false, stop);
        defer locked.release();
        const target = try Target.open(locked.dir.root, filename, false, stop.caller);
        defer target.close();
        const current = try locked.read(try locked.load(a, target));
        if (current.pending) return error.McpRotationNeedsReview;
        return current;
    }
};

pub const Provider = struct {
    store: Store,
    ctx: *anyopaque,
    /// A bounded exchange owned by the host. Once started, the answer must be persisted.
    rotate: *const fn (*anyopaque, Allocator, Bytes, Bytes) anyerror!Tokens,

    pub fn refresh(self: Provider, a: Allocator, stale: Grant, stop: Stop) !Grant {
        const locked = try self.store.acquire(a, false, stop);
        defer locked.release();
        {
            const target = try Target.open(locked.dir.root, filename, false, stop.caller);
            defer target.close();
            var doc = try locked.load(a, target);
            var current = try locked.read(doc);
            if (current.pending) return error.McpRotationNeedsReview;
            if (!std.mem.eql(u8, current.account, stale.account) or !std.mem.eql(u8, current.scope, stale.scope)) return error.McpAuthorizationRequired;
            if (!current.same(stale)) {
                if (current.version <= stale.version) return error.McpRotationNeedsReview;
                return current;
            }
            try stop.check();
            current.pending = true;
            try locked.save(a, target, &doc, current, true);
        }
        const tokens = self.rotate(self.ctx, a, stale.refresh, stale.scope) catch return error.McpRefreshFailed;
        // No cancellation checks beyond this point, not even during process shutdown.
        const target = try Target.open(locked.dir.root, filename, false, null);
        defer target.close();
        var doc = try locked.load(a, target);
        const marker = try locked.read(doc);
        if (!marker.pending or !marker.same(stale)) return error.McpRotationNeedsReview;
        var next: Grant = .{
            .account = stale.account,
            .version = stale.version + 1,
            .access = tokens.access,
            .refresh = tokens.refresh orelse stale.refresh,
            .scope = try canonicalScope(a, tokens.scope orelse stale.scope),
        };
        next.pending = !std.mem.eql(u8, next.scope, stale.scope) or std.mem.eql(u8, next.access, stale.access);
        try locked.save(a, target, &doc, next, false);
        if (next.pending) return error.McpAuthorizationRequired;
        return next;
    }
};

test "stale authorizations never cross accounts and a scope change seals the rotated state" {
    const t = std.testing;
    const fixture = @import("../store/fixture.zig");
    const path = try fixture.directory();
    defer fixture.cleanup(path);
    const store = try Store.init(.{ .name = path }, "server", "https://example.invalid/mcp");
    var pool = std.heap.ArenaAllocator.init(private);
    defer pool.deinit();
    const a = pool.allocator();
    const Fake = struct {
        calls: usize = 0,
        fn rotate(ctx: *anyopaque, _: Allocator, _: Bytes, _: Bytes) !Tokens {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .access = "next", .refresh = "rotated", .scope = "read write" };
        }
    };
    var fake: Fake = .{};
    const provider: Provider = .{ .store = store, .ctx = &fake, .rotate = Fake.rotate };
    const initial: Tokens = .{ .access = "example", .refresh = "fixture", .scope = "read" };
    try store.set(initial, .{});
    const old = try store.get(a, .{});
    try store.set(initial, .{});
    try t.expectError(error.McpAuthorizationRequired, provider.refresh(a, old, .{}));
    try t.expectEqual(0, fake.calls);
    const grant = try store.get(a, .{});
    try t.expectError(error.McpAuthorizationRequired, provider.refresh(a, grant, .{}));
    try t.expectError(error.McpRotationNeedsReview, provider.refresh(a, grant, .{}));
    try t.expectEqual(1, fake.calls);
    try store.set(.{ .access = "previous", .refresh = "original", .scope = "write read write" }, .{});
    const rotated = try provider.refresh(a, try store.get(a, .{}), .{});
    try t.expect(!rotated.pending and std.mem.eql(u8, rotated.scope, "read write"));
}

test "a nearly full store refuses rotation before the issuer consumes a grant" {
    try crowdedStore('x', 25);
    try crowdedStore('\\', 3);
}

fn crowdedStore(comptime ch: u8, count: usize) !void {
    const t = std.testing;
    const fixture = @import("../store/fixture.zig");
    const path = try fixture.directory();
    defer fixture.cleanup(path);
    const store = try Store.init(.{ .name = path }, "one", "https://example.invalid/mcp");
    try store.set(.{ .access = "a", .refresh = "r" }, .{});
    const filler: [field_limit]u8 = @splat(ch);
    for (0..count) |i| {
        var buf: [16]u8 = undefined;
        const other = try Store.init(.{ .name = path }, try std.fmt.bufPrint(&buf, "other-{d}", .{i}), "https://example.invalid/mcp");
        try other.set(.{ .access = &filler, .refresh = &filler }, .{});
    }
    const Fake = struct {
        fn rotate(_: *anyopaque, _: Allocator, _: Bytes, _: Bytes) !Tokens {
            return error.UnexpectedRefresh;
        }
    };
    var pool = std.heap.ArenaAllocator.init(private);
    defer pool.deinit();
    const a = pool.allocator();
    const provider: Provider = .{ .store = store, .ctx = &pool, .rotate = Fake.rotate };
    try t.expectError(error.McpStoreFull, provider.refresh(a, try store.get(a, .{}), .{}));
    try t.expect(!(try store.get(a, .{})).pending);
}
