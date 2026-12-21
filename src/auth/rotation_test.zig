const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const temp = @import("../store/fixture.zig");
const dirs = @import("../store/directory.zig");
const auth = @import("store.zig");
const sync = @import("runtime.zig");
const Gate = @import("../runtime.zig").Gate;

const expired = sync.Change{ .login = .{ .oauth = .{ .access = "first", .refresh = "previous", .expires = 10 } } };
const Issuer = struct {
    gate: Gate = .{},
    calls: usize = 0,
    expected: []const u8 = "previous",
    mode: enum { pause, fail, invalid, success } = .pause,
    fn action(self: *Issuer) sync.Change {
        return .{ .rotate = .{ .ctx = self, .expires_by = 10, .request = exchange } };
    }
    fn exchange(ctx: *anyopaque, current: auth.OAuth) !auth.OAuth {
        const self: *Issuer = @ptrCast(@alignCast(ctx));
        self.gate.lock();
        defer self.gate.unlock();
        self.calls += 1;
        self.gate.wake();
        if (!std.mem.eql(u8, current.refresh, self.expected)) return error.UnexpectedCredential;
        const start = os.nowMs(.MONOTONIC);
        while (self.mode == .pause) {
            if (os.nowMs(.MONOTONIC) - start > 3000) return error.IssuerTimeout;
            try self.gate.waitCancellable(&.{});
        }
        if (self.mode == .fail) return error.FakeTransport;
        return .{ .access = "second", .refresh = if (self.mode == .invalid) "" else "replacement", .expires = 20 };
    }
    fn wait(self: *Issuer) !void {
        self.gate.lock();
        defer self.gate.unlock();
        const start = os.nowMs(.MONOTONIC);
        while (self.calls == 0) {
            if (os.nowMs(.MONOTONIC) - start > 1000) return error.IssuerTimeout;
            try self.gate.waitCancellable(&.{});
        }
    }
    fn release(self: *Issuer) void {
        self.gate.lock();
        defer self.gate.unlock();
        self.mode = .success;
        self.gate.wake();
    }
};

fn inspect(ctx: *anyopaque, id: auth.Provider, cancel: *const os.Cancel) !sync.Availability {
    const store: *auth.Store = @ptrCast(@alignCast(ctx));
    const list = try store.list(cancel);
    for (list.rows[0..list.len]) |info| if (info.providerId == id) return .{ .stored = info.type, .configured = true, .available_models = 1 };
    return .{};
}

const Worker = struct {
    old: sync.Runtime,
    issuer: *Issuer,
    cancel: os.Cancel = .{},
    result: sync.Receipt = undefined,
    fn run(self: *Worker) void {
        self.result = self.old.change(.openai, self.issuer.action(), &self.cancel);
    }
};

test "retirement cannot cancel a rotation after exchange starts; the replacement observes the new disk value" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try auth.Store.init(location);
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const local = sync.Local{ .ctx = &store, .inspect = inspect };
    const first = try owner.replace(local);
    var cancel = os.Cancel{};
    try t.expectEqual(.committed, first.change(.openai, expired, &cancel).synchronized);
    var issuer = Issuer{};
    defer issuer.gate.deinit();
    var w = Worker{ .old = first, .issuer = &issuer };
    var next: sync.Runtime = undefined;
    {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&w});
        defer thread.join();
        defer issuer.release();
        try issuer.wait();
        next = try owner.replace(local);
        try t.expect(w.cancel.stopped());
        try t.expectError(error.CredentialBusy, next.refresh(.openai, &cancel));
        try t.expect(try next.view(.openai) == null);
    }
    try t.expectEqual(.committed, w.result.unsynchronized.storage);
    try t.expectEqual(error.RuntimeRetired, w.result.unsynchronized.cause);
    try t.expectEqual(.unchanged, next.change(.openai, issuer.action(), &cancel).synchronized);
    try t.expectEqual(.oauth, (try next.view(.openai)).?.stored.?);
    const dir = (try location.open(false)).?;
    defer dir.close();
    {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        const bytes = (try dir.read(pool.allocator(), "auth.json")).?;
        try t.expect(std.mem.find(u8, bytes, "replacement") != null and std.mem.find(u8, bytes, "previous") == null);
    }
    try t.expectEqual(.committed, next.change(.openai, .logout, &cancel).synchronized);
    try t.expectEqual(.unchanged, next.change(.openai, issuer.action(), &cancel).synchronized);
    try t.expectEqual(1, issuer.calls);
    try t.expectEqual(sync.Availability{}, (try next.view(.openai)).?);
    owner.close();
}

test "an already queued rotation cannot resubmit a credential whose exchange outcome is unknown" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var store = try auth.Store.init(.{ .name = path });
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const r = try owner.replace(.{ .ctx = &store, .inspect = inspect });
    var cancel = os.Cancel{};
    try t.expectEqual(.committed, r.change(.openai, expired, &cancel).synchronized);
    var issuer = Issuer{};
    defer issuer.gate.deinit();
    var first = Worker{ .old = r, .issuer = &issuer };
    var queued = Worker{ .old = r, .issuer = &issuer };
    {
        const one = try std.Thread.spawn(.{}, Worker.run, .{&first});
        defer one.join();
        defer issuer.release();
        try issuer.wait();
        const two = try std.Thread.spawn(.{}, Worker.run, .{&queued});
        defer two.join();
        owner.gate.lock();
        const start = os.nowMs(.MONOTONIC);
        while (owner.len != 2 and os.nowMs(.MONOTONIC) - start < 1000) owner.gate.waitCancellable(&.{}) catch break;
        const waiting = owner.len == 2;
        owner.gate.unlock();
        issuer.gate.lock();
        issuer.mode = .fail;
        issuer.gate.wake();
        issuer.gate.unlock();
        try t.expect(waiting);
    }
    try t.expectEqual(error.RotationOutcomeUnknown, first.result.rotation_unsaved);
    try t.expectEqual(1, issuer.calls);
    try t.expect(queued.result == .review_required);
    try t.expectError(error.RotationNeedsReview, r.refresh(.openai, &cancel));
}

test "a restored auth file without its marker cannot authorize replaying an uncertain token" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try auth.Store.init(location);
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const r = try owner.replace(.{ .ctx = &store, .inspect = inspect });
    var cancel = os.Cancel{};
    var issuer = Issuer{ .mode = .fail };
    defer issuer.gate.deinit();
    try t.expectEqual(.committed, r.change(.openai, expired, &cancel).synchronized);
    try t.expect(r.change(.openai, issuer.action(), &cancel) == .rotation_unsaved);
    const dir = (try location.open(false)).?;
    defer dir.close();
    try t.expectEqual(0, std.c.unlinkat(dir.root.fd, ".auth-openai.lock", 0));
    try t.expect(r.change(.openai, expired, &cancel) == .review_required);
    try t.expectError(error.RotationNeedsReview, r.refresh(.openai, &cancel));
    try t.expect(r.change(.openai, issuer.action(), &cancel) == .review_required);
    try t.expectEqual(1, issuer.calls);
    if (try store.pending(.openai, &cancel) != null) try t.expectEqual(0, std.c.unlinkat(dir.root.fd, ".auth-openai.lock", 0));
    const replacement = sync.Change{ .login = .{ .oauth = .{ .access = "fresh", .refresh = "changed", .expires = 2000 } } };
    const saved = r.change(.openai, replacement, &cancel);
    try t.expect(saved == .synchronized and saved.synchronized == .committed);
    try t.expect((try r.refresh(.openai, &cancel)).configured);
}

test "restoring an old empty marker cannot clear a lost exchange with the same refresh token" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try auth.Store.init(location);
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const local = sync.Local{ .ctx = &store, .inspect = inspect };
    const r = try owner.replace(local);
    var cancel = os.Cancel{};
    var issuer = Issuer{ .mode = .fail };
    defer issuer.gate.deinit();
    try t.expectEqual(.committed, r.change(.openai, expired, &cancel).synchronized);
    try t.expect(r.change(.openai, issuer.action(), &cancel) == .rotation_unsaved);
    const dir = (try location.open(false)).?;
    defer dir.close();
    const marker = try std.posix.openat(dir.root.fd, ".auth-openai.lock", .{ .ACCMODE = .RDWR }, 0);
    defer _ = std.c.close(marker);
    try t.expectEqual(0, std.c.ftruncate(marker, 0));
    const next = try owner.replace(local);
    try t.expect(next.change(.openai, .recover, &cancel) == .review_required);
    try t.expectError(error.RotationNeedsReview, next.refresh(.openai, &cancel));
    try t.expect(next.change(.openai, issuer.action(), &cancel) == .review_required);
    try t.expectEqual(1, issuer.calls);
    var peer = try auth.Store.init(location);
    defer peer.deinit();
    try t.expectEqual(.committed, try peer.delete(.openai, &cancel));
    try t.expect(!(try next.refresh(.openai, &cancel)).configured);
}

test "two observed uncertain exchanges are both remembered across a backup restore" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try auth.Store.init(location);
    defer store.deinit();
    var peer = try auth.Store.init(location);
    defer peer.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    var other = sync.Owner{ .storage = .file(&peer) };
    defer other.deinit();
    const r = try owner.replace(.{ .ctx = &store, .inspect = inspect });
    const b = try other.replace(.{ .ctx = &peer, .inspect = inspect });
    var cancel = os.Cancel{};
    var issuer = Issuer{ .mode = .fail };
    defer issuer.gate.deinit();
    try t.expectEqual(.committed, r.change(.openai, expired, &cancel).synchronized);
    try t.expect(r.change(.openai, issuer.action(), &cancel) == .rotation_unsaved);
    var second = expired;
    second.login.oauth.refresh = "another";
    issuer.expected = "another";
    try t.expectEqual(.committed, b.change(.openai, second, &cancel).synchronized);
    try t.expect((try r.refresh(.openai, &cancel)).configured);
    try t.expect(b.change(.openai, issuer.action(), &cancel) == .rotation_unsaved);
    try t.expectError(error.RotationNeedsReview, r.refresh(.openai, &cancel));
    const dir = (try location.open(false)).?;
    defer dir.close();
    const marker = try std.posix.openat(dir.root.fd, ".auth-openai.lock", .{ .ACCMODE = .RDWR }, 0);
    defer _ = std.c.close(marker);
    try t.expectEqual(0, std.c.ftruncate(marker, 0));
    try t.expect(r.change(.openai, .recover, &cancel) == .review_required);
    try t.expect(r.change(.openai, expired, &cancel) == .review_required);
    try t.expect(r.change(.openai, issuer.action(), &cancel) == .review_required);
    try t.expectEqual(2, issuer.calls);
}

test "explicit login with the same API key reconciles a leftover pending marker" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try auth.Store.init(location);
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const r = try owner.replace(.{ .ctx = &store, .inspect = inspect });
    var cancel = os.Cancel{};
    const login = sync.Change{ .login = .{ .api_key = "synthetic-only" } };
    try t.expectEqual(.committed, r.change(.openai, login, &cancel).synchronized);
    const dir = (try location.open(false)).?;
    defer dir.close();
    const marker = try std.posix.openat(dir.root.fd, ".auth-openai.lock", .{ .ACCMODE = .RDWR }, 0);
    defer _ = std.c.close(marker);
    try t.expectEqual(0, std.c.ftruncate(marker, 1));
    try t.expectError(error.RotationNeedsReview, r.refresh(.openai, &cancel));
    try t.expectEqual(.unchanged, r.change(.openai, login, &cancel).synchronized);
    try t.expect((try r.refresh(.openai, &cancel)).configured);
    try t.expectEqual(false, (try store.pending(.openai, &cancel)).?);
}

test "a failed or invalid rotation never becomes an ordinary retryable pre-commit cancellation" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var store = try auth.Store.init(.{ .name = path });
    defer store.deinit();
    var owner = sync.Owner{ .storage = .file(&store) };
    defer owner.deinit();
    const r = try owner.replace(.{ .ctx = &store, .inspect = inspect });
    var cancel = os.Cancel{};
    var issuer = Issuer{ .mode = .fail };
    defer issuer.gate.deinit();
    try t.expectEqual(.committed, r.change(.openai, expired, &cancel).synchronized);
    try t.expectEqual(error.RotationOutcomeUnknown, r.change(.openai, issuer.action(), &cancel).rotation_unsaved);
    try t.expectEqual(1, issuer.calls);
    try t.expect(try r.view(.openai) == null);
    try t.expect(r.change(.openai, expired, &cancel) == .review_required);
    try t.expectEqual(.committed, r.change(.openai, .logout, &cancel).synchronized);
    var fresh = expired;
    fresh.login.oauth.refresh = "different";
    issuer.expected = "different";
    try t.expectEqual(.committed, r.change(.openai, fresh, &cancel).synchronized);
    issuer.mode = .invalid;
    try t.expectEqual(error.RotationNotSaved, r.change(.openai, issuer.action(), &cancel).rotation_unsaved);
    try t.expectEqual(2, issuer.calls);
    try t.expect(try r.view(.openai) == null);
    cancel.stop();
    try t.expectEqual(error.Aborted, r.change(.openai, issuer.action(), &cancel).not_started);
    try t.expectEqual(2, issuer.calls);
}
