//! Public catalog refresh. A model request, account-specific filtering and credential
//! rotation are not part of this channel. Pi ai/src/models.ts and coding-agent
//! core/remote-catalog-provider.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const wire = @import("../protocol/wire.zig");
const models = @import("compose.zig");
const store = @import("store.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Reply = union(enum) {
    not_modified: ?Bytes,
    catalog: struct { body: Bytes, modified: ?u64 = null, etag: ?Bytes = null },
};
pub const Remote = struct {
    provider: models.Provider,
    source: Bytes,
    ctx: *anyopaque,
    configured: *const fn (*anyopaque, Ticket) anyerror!bool,
    // Response bytes must be allocated in the supplied arena or outlive refresh.
    fetch: *const fn (*anyopaque, Allocator, Ticket, ?Bytes) anyerror!Reply,
};
pub const Result = enum { updated, revalidated, fresh, unconfigured };
pub const State = struct {
    generation: u64 = 0,
    phase: enum { idle, restoring, checking, fetching, publishing, ready, failed, cancelled } = .idle,
    cache: models.Cache = .missing,
    count: ?usize = null,
    configured: ?bool = null,
};
const Slot = struct {
    gate: Gate = .{},
    state: State = .{},
    active: usize = 0,

    fn release(self: *Slot) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.active -= 1;
    }
    fn begin(self: *Slot, cancel: *const os.Cancel) !Ticket {
        self.gate.lock();
        defer self.gate.unlock();
        try cancel.check();
        // One stalled call and its successor. Superseding a callback does not release its memory.
        if (self.active >= 2) return error.CatalogBusy;
        self.active += 1;
        errdefer self.active -= 1;
        // A fetch never holds the publication slot. An accepted write, on the other
        // hand, must finish before the next generation restores its baseline.
        const observed = self.state.generation;
        while (self.state.generation == observed and self.state.phase == .publishing) try self.gate.waitCancellable(cancel);
        if (self.state.generation != observed) return error.Superseded;
        try cancel.check();
        const generation = try std.math.add(u64, observed, 1);
        self.state = .{ .generation = generation, .phase = .restoring };
        return .{ .slot = self, .generation = generation, .cancel = cancel };
    }
};
test "a publication waiter cannot overtake a generation admitted before it reacquires the gate" {
    const Waiter = struct {
        slot: *Slot,
        result: anyerror!void = undefined,
        fn run(self: *@This()) void {
            _ = self.slot.begin(&.{}) catch |err| {
                self.result = err;
                return;
            };
            self.slot.release();
            self.result = {};
        }
    };
    var slot = Slot{ .active = 1, .state = .{ .generation = 1, .phase = .publishing } };
    defer slot.gate.deinit();
    var waiter = Waiter{ .slot = &slot };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
    const start = os.nowMs(.MONOTONIC);
    slot.gate.lock();
    while (slot.active != 2 and os.nowMs(.MONOTONIC) - start < 1000) slot.gate.waitCancellable(&.{}) catch break;
    const waiting = slot.active == 2;
    // Hold the mutex across the exact schedule: A releases its slot and C takes it before B wakes.
    slot.state = .{ .generation = 2, .phase = .checking };
    slot.gate.wake();
    slot.gate.unlock();
    thread.join();
    try std.testing.expect(waiting);
    try std.testing.expectError(error.Superseded, waiter.result);
    try std.testing.expectEqual(1, slot.active);
    try std.testing.expectEqual(2, slot.state.generation);
    try std.testing.expectEqual(.checking, slot.state.phase);
}

pub const Ticket = struct {
    slot: *Slot,
    generation: u64,
    cancel: *const os.Cancel,

    pub fn check(self: Ticket) !void {
        self.slot.gate.lock();
        defer self.slot.gate.unlock();
        try self.current();
    }
    fn current(self: Ticket) !void {
        if (self.slot.state.generation != self.generation) return error.Superseded;
        try self.cancel.check();
    }
    fn advance(self: Ticket, state: State) !void {
        self.slot.gate.lock();
        defer self.slot.gate.unlock();
        try self.current();
        self.slot.state = state;
    }
};

fn now() u64 {
    return @intCast(@max(0, os.nowMs(.REALTIME)));
}

/// Never reflect an arbitrary saved string into a request header.
pub fn validTag(value: Bytes) bool {
    if (value.len > 256) return false;
    const tag = opaqueTag(value);
    if (tag.len < 2 or tag[0] != '"' or tag[tag.len - 1] != '"') return false;
    for (tag[1 .. tag.len - 1]) |ch| if (ch < 0x21 or ch > 0x7e or ch == '"') return false;
    return true;
}

fn opaqueTag(value: Bytes) Bytes {
    return std.mem.cutPrefix(u8, value, "W/") orelse value;
}

fn validator(entry: Value) !?Bytes {
    if (entry.object.get("models").?.array.items.len == 0) return null;
    const tag = try wire.str(entry, "etag") orelse return null;
    return if (validTag(tag)) tag else null;
}

fn revalidate(a: Allocator, tmp: Allocator, raw: Bytes, checked: u64) !Bytes {
    // A 304 moves the freshness window, not the model data or its numeric spelling.
    var entry = try std.json.parseFromSliceLeaky(Value, tmp, raw, .{ .parse_numbers = false });
    try entry.object.put(tmp, "checkedAt", .{ .integer = @intCast(checked) });
    return wire.encode(a, entry);
}

fn pack(a: Allocator, tmp: Allocator, provider: Bytes, source: Bytes, response: Reply, checked: u64) !Bytes {
    const data = response.catalog;
    if (data.etag) |tag| if (!validTag(tag)) return error.InvalidCatalogTag;
    const body = try wire.parse(tmp, data.body);
    const list = if (body == .array) body else wire.field(body, "models") orelse return error.MissingModelMetadata;
    if (body == .object and body.object.count() != 1) return error.InvalidCatalogResponse;
    if (list != .array or list.array.items.len > 1024) return error.InvalidModelList;
    for (list.array.items) |*row| {
        if (row.* != .object or wire.field(row.*, "type") == null) return error.InvalidModelType;
        for (row.object.keys()) |key| _ = std.meta.stringToEnum(enum { type, id, provider, name, api, baseUrl, input, output, reasoning, contextWindow, maxTokens, cost, compat }, key) orelse return error.UnknownModelField;
        try models.checkPublicMetadata(row.*);
        for ([_]Bytes{ "provider", "baseUrl" }, [_]Bytes{ provider, source }) |key, expected| {
            if (row.object.get(key)) |field| {
                if (field != .string or !std.mem.eql(u8, field.string, expected)) return error.CatalogSourceMismatch;
            } else try row.object.put(tmp, key, .{ .string = expected });
        }
    }
    try @import("catalog.zig").validateCached(tmp, provider, list);
    const value = .{ .models = list, .source = source, .etag = data.etag, .lastModified = data.modified orelse 0, .checkedAt = checked };
    if (try wire.encodedSize(value) > @import("../limits.zig").max.frame) return error.LimitExceeded;
    return wire.encode(a, value);
}

/// One instance per store, shared by all callers. Inspect while a check is stalled;
/// join callers before deinit. No host callback runs under a gate or a file lock.
pub const Runtime = struct {
    cache: *store.Store,
    slots: [std.enums.values(models.Provider).len]Slot = @splat(.{}),

    pub fn deinit(self: *Runtime) void {
        for (&self.slots) |*slot| {
            std.debug.assert(slot.active == 0);
            slot.gate.deinit();
        }
    }
    pub fn state(self: *Runtime, provider: models.Provider) State {
        const slot = &self.slots[@backingInt(provider)];
        slot.gate.lock();
        defer slot.gate.unlock();
        return slot.state;
    }
    pub fn refresh(self: *Runtime, remote: Remote, force: bool, cancel: *const os.Cancel) !Result {
        if (!@import("../protocol/message.zig").validModel(remote.source)) return error.InvalidModelSource;
        const slot = &self.slots[@backingInt(remote.provider)];
        const ticket = try slot.begin(cancel);
        defer slot.release();
        var pool = std.heap.ArenaAllocator.init(self.cache.reader.gpa);
        defer pool.deinit();
        var next = State{ .generation = ticket.generation };
        const outcome = self.run(pool.allocator(), ticket, &next, remote, force);
        slot.gate.lock();
        defer slot.gate.unlock();
        if (slot.state.generation != ticket.generation) return error.Superseded;
        defer slot.gate.wake();
        if (outcome) |result| {
            // A confirmed publication cannot be rolled back by a late cancellation.
            next.phase = .ready;
            slot.state = next;
            return result;
        } else |err| {
            slot.state.phase = if (err == error.Aborted) .cancelled else .failed;
            return err;
        }
    }
    fn run(self: *Runtime, a: Allocator, ticket: Ticket, next: *State, remote: Remote, force: bool) !Result {
        const provider = @tagName(remote.provider);
        const prior = try self.cache.prior(a, provider, ticket.cancel);
        defer prior.close();
        // Don't retain both decoded catalogs and the HTTP body across the locked merge.
        var scratch = std.heap.ArenaAllocator.init(self.cache.reader.gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        var tag: ?Bytes = null;
        var modified: ?u64 = null;
        if (prior.bytes) |raw| {
            const entry = try store.decode(tmp, provider, raw);
            const status = (try models.compose(tmp, remote.provider, entry, null, remote.source, now())).status;
            next.cache = status.cache;
            next.count = if (status.problem == null) status.cachedModels else null;
            if (try wire.str(entry, "source")) |name| if (std.mem.eql(u8, name, remote.source)) {
                modified = try wire.number(entry, "lastModified");
                if (modified != null and (status.cache == .fresh or status.cache == .stale)) if (try validator(entry)) |v| {
                    tag = try a.dupe(u8, v);
                };
            };
            _ = scratch.reset(.free_all);
        }
        next.phase = .checking;
        try ticket.advance(next.*);
        next.configured = try remote.configured(remote.ctx, ticket);
        try ticket.check();
        if (!next.configured.?) return .unconfigured;
        if (!force and next.cache == .fresh and modified != null) return .fresh;
        next.phase = .fetching;
        try ticket.advance(next.*);
        const response = try remote.fetch(remote.ctx, tmp, ticket, tag);
        try ticket.check();
        if (response == .catalog and (response.catalog.modified orelse 0) < (modified orelse 0)) return error.StaleCatalogDate;
        const checked = now();
        const raw = switch (response) {
            .not_modified => |returned| blk: {
                const sent = tag orelse return error.UnexpectedNotModified;
                // If-None-Match uses weak comparison; the opaque bytes are case-sensitive.
                if (returned) |value| if (!validTag(value) or !std.mem.eql(u8, opaqueTag(value), opaqueTag(sent))) return error.CatalogTagMismatch;
                break :blk try revalidate(a, tmp, prior.bytes.?, checked);
            },
            .catalog => try pack(a, tmp, provider, remote.source, response, checked),
        };
        const result: Result = if (response == .not_modified) .revalidated else .updated;
        _ = scratch.reset(.free_all);
        const candidate = try store.decode(tmp, provider, raw);
        const status = (try models.compose(tmp, remote.provider, candidate, null, remote.source, checked)).status;
        if (status.problem != null or status.cache != .fresh) return error.InvalidRemoteCatalog;
        _ = scratch.reset(.free_all);
        next.phase = .publishing;
        try ticket.advance(next.*);
        try self.cache.change(provider, raw, prior, ticket.cancel);
        next.cache = status.cache;
        next.count = status.cachedModels;
        return result;
    }
};
