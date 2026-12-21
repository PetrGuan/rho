const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const Gate = @import("../runtime.zig").Gate;
const wire = @import("../protocol/wire.zig");
const Store = @import("store.zig").Store;
const temp = @import("../store/fixture.zig");
const refresh = @import("refresh.zig");
const Runtime = refresh.Runtime;
const Bytes = []const u8;

fn catalog(comptime id: Bytes) Bytes {
    return "[{\"type\":\"chat\",\"id\":\"" ++ id ++ "\",\"name\":\"model\",\"api\":\"openai-completions\",\"input\":[\"text\"],\"reasoning\":false,\"maxTokens\":20,\"contextWindow\":200,\"cost\":{\"input\":1,\"output\":2,\"cacheRead\":0,\"cacheWrite\":0}}]";
}

const Peer = struct {
    runtime: *Runtime,
    gate: Gate = .{},
    block: enum { none, check, fetch } = .none,
    entered: bool = false,
    released: bool = false,
    provider: @import("compose.zig").Provider = .local,
    enabled: bool = true,
    auth_error: bool = false,
    fetch_error: bool = false,
    cancel: os.Cancel = .{},
    result: anyerror!refresh.Result = undefined,
    checks: usize = 0,
    calls: usize = 0,
    observed: refresh.State = .{},
    payload: Bytes = catalog("first"),
    source: Bytes = "fixture",
    tag: ?Bytes = null,
    conditional: bool = false,
    revalidate: bool = false,

    fn remote(self: *Peer) refresh.Remote {
        return .{ .provider = self.provider, .source = self.source, .ctx = self, .configured = check, .fetch = fetch };
    }
    fn check(ctx: *anyopaque, _: refresh.Ticket) !bool {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        self.checks += 1;
        self.observed = self.runtime.state(self.provider);
        if (self.block == .check) self.stall();
        if (self.auth_error) return error.AuthReadFailed;
        return self.enabled;
    }
    fn fetch(ctx: *anyopaque, _: std.mem.Allocator, _: refresh.Ticket, validator: ?Bytes) !refresh.Reply {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.conditional = validator != null;
        if (self.block == .fetch) self.stall();
        if (self.fetch_error) return error.MirrorFailed;
        if (self.revalidate) return .{ .not_modified = null };
        return .{ .catalog = .{ .body = self.payload, .etag = self.tag, .modified = 1893456000000 } };
    }
    fn run(self: *Peer) void {
        self.result = self.runtime.refresh(self.remote(), true, &self.cancel);
        self.gate.lock();
        defer self.gate.unlock();
        self.entered = true;
        self.gate.wake();
    }
    fn start(self: *Peer) !std.Thread {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        self.gate.lock();
        defer self.gate.unlock();
        while (!self.entered) self.gate.wait();
        return thread;
    }
    fn stall(self: *Peer) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.entered = true;
        self.gate.wake();
        while (!self.released) self.gate.wait();
    }
    fn release(self: *Peer) void {
        self.gate.lock();
        self.released = true;
        self.gate.wake();
        self.gate.unlock();
    }
    fn finish(self: *Peer, thread: std.Thread) void {
        self.release();
        thread.join();
    }
};

fn expectModel(cache: *Store, want: Bytes) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = (try cache.read(arena.allocator(), "local", &.{})).?;
    const list = v.object.get("models").?.array.items;
    try t.expectEqual(1, list.len);
    try t.expectEqualStrings(want, (try wire.str(list[0], "id")).?);
}

test "cache is restored before a failed configuration check; no implicit fetch or losing a provider" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    var p = Peer{ .runtime = &r, .tag = "W/\"one\"" };
    try t.expectEqual(.updated, try r.refresh(p.remote(), false, &.{}));
    try t.expect(p.observed.count == null and !p.conditional);
    try t.expectEqual(.fresh, try r.refresh(p.remote(), false, &.{}));
    try t.expectEqual(1, p.calls);
    p.auth_error = true;
    try t.expectError(error.AuthReadFailed, r.refresh(p.remote(), true, &.{}));
    try t.expectEqual(.checking, p.observed.phase);
    try t.expectEqual(.fresh, p.observed.cache);
    try t.expectEqual(1, p.observed.count.?);
    try t.expect(p.observed.configured == null and r.state(.local).phase == .failed);
    p.auth_error = false;
    p.enabled = false;
    try t.expectEqual(.unconfigured, try r.refresh(p.remote(), true, &.{}));
    try t.expectEqual(false, r.state(.local).configured.?);
    try t.expectEqual(1, p.calls);
    p.enabled = true;
    p.revalidate = true;
    try t.expectEqual(.revalidated, try r.refresh(p.remote(), true, &.{}));
    try t.expect(p.conditional);
    p.source = "different";
    try t.expectError(error.UnexpectedNotModified, r.refresh(p.remote(), true, &.{}));
    try t.expect(!p.conditional and p.observed.count == null);
    try expectModel(&cache, "first");
    try t.expect(refresh.validTag("W/\"valid\"") and !refresh.validTag("*"));
    try t.expect(!refresh.validTag("\"x\"\r\nextra: 1") and !refresh.validTag("\"a\",\"b\""));
}

test "late availability, late body and late errors cannot revert a faster publication" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    for (0..4) |n| {
        var old = Peer{ .runtime = &r, .block = if (n < 2) .check else .fetch, .payload = catalog("obsolete"), .auth_error = n == 1, .fetch_error = n == 3 };
        defer old.gate.deinit();
        var current = Peer{ .runtime = &r, .payload = if (n % 2 == 0) catalog("even") else catalog("odd") };
        var other = Peer{ .runtime = &r, .provider = .openai, .payload = catalog("other") };
        var latest: refresh.State = undefined;
        {
            const thread = try old.start();
            defer old.finish(thread);
            const pending = r.state(.local);
            try t.expect(pending.phase == if (n < 2) .checking else @as(@FieldType(refresh.State, "phase"), .fetching));
            try t.expectEqual(.updated, try r.refresh(other.remote(), true, &.{}));
            try t.expectEqual(pending, r.state(.local));
            try t.expectEqual(.updated, try r.refresh(current.remote(), true, &.{}));
            latest = r.state(.local);
            try t.expect(latest.generation == pending.generation + 1 and latest.phase == .ready);
        }
        try t.expectError(error.Superseded, old.result);
        try t.expectEqual(latest, r.state(.local));
        try t.expectEqual(@as(usize, @intFromBool(n >= 2)), old.calls);
        try expectModel(&cache, if (n % 2 == 0) "even" else "odd");
    }
}

test "an invalid cached projection cannot skip a fetch or provide its validator" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    const bad = comptime "{\"models\":[{\"provider\":\"local\",\"baseUrl\":\"fixture\"," ++ catalog("bad\\u009b")[2..] ++ ",\"source\":\"fixture\",\"lastModified\":0,\"etag\":\"\\\"bad\\\"\",\"checkedAt\":";
    const body = try t.allocator.print("{s}{d}}}", .{ bad, os.nowMs(.REALTIME) });
    defer t.allocator.free(body);
    try cache.update("local", body, &.{});
    var peer = Peer{ .runtime = &r };
    try t.expectEqual(.updated, try r.refresh(peer.remote(), false, &.{}));
    try t.expect(!peer.conditional and peer.observed.cache == .invalid);
    try expectModel(&cache, "first");
}

test "superseded checks occupy their own provider slots until their callbacks exit" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    var a = Peer{ .runtime = &r, .block = .check };
    defer a.gate.deinit();
    var b = Peer{ .runtime = &r, .block = .check };
    defer b.gate.deinit();
    var next = Peer{ .runtime = &r, .payload = catalog("latest") };
    {
        const first = try a.start();
        defer a.finish(first);
        const second = try b.start();
        defer b.finish(second);
        const before = r.state(.local);
        try t.expectError(error.CatalogBusy, r.refresh(next.remote(), true, &.{}));
        try t.expectEqual(before, r.state(.local));
        try t.expectEqual(0, next.checks);
        var other = Peer{ .runtime = &r, .provider = .openai };
        try t.expectEqual(.updated, try r.refresh(other.remote(), true, &.{}));
    }
    try t.expectError(error.Superseded, a.result);
    try t.expectEqual(.updated, try b.result);
    try t.expectEqual(.updated, try r.refresh(next.remote(), true, &.{}));
    try expectModel(&cache, "latest");
}

test "a new check waits for an accepted save, but can withdraw independently" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    var p = Peer{ .runtime = &r, .block = .fetch };
    defer p.gate.deinit();
    const thread = try p.start();
    {
        defer p.finish(thread);
        const dir = (try cache.reader.location.open(false)).?;
        defer dir.close();
        try dir.lock();
        p.release();
        const start = os.nowMs(.MONOTONIC);
        var none: [0]std.c.pollfd = .{};
        while (r.state(.local).phase != .publishing) {
            if (os.nowMs(.MONOTONIC) - start > 750) return error.PublishTimeout;
            _ = std.c.poll(&none, 0, 1);
        }
        var next = Peer{ .runtime = &r };
        next.cancel.stop();
        try t.expectError(error.Aborted, r.refresh(next.remote(), true, &next.cancel));
        try t.expectEqual(1, r.state(.local).generation);
        try t.expectEqual(0, next.checks);
    }
    try t.expectEqual(.updated, try p.result);
    try expectModel(&cache, "first");
    try t.expectEqual(.fresh, try r.refresh(p.remote(), false, &.{}));
    try t.expectEqual(1, p.calls);
}

test "one cancelled caller cannot publish a late reply or clear the last model list" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var cache = try Store.init(t.allocator, .{ .name = path });
    defer cache.deinit();
    var r = Runtime{ .cache = &cache };
    defer r.deinit();
    var initial = Peer{ .runtime = &r };
    _ = try r.refresh(initial.remote(), true, &.{});
    var late = Peer{ .runtime = &r, .block = .fetch, .payload = catalog("cancelled") };
    defer late.gate.deinit();
    const thread = try late.start();
    late.cancel.stop();
    late.finish(thread);
    try t.expectError(error.Aborted, late.result);
    const last = r.state(.local);
    try t.expect(last.phase == .cancelled and last.count.? == 1);
    try t.expectError(error.Aborted, r.refresh(initial.remote(), true, &late.cancel));
    try t.expectEqual(last, r.state(.local));
    try expectModel(&cache, "first");
}
