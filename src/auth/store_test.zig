const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const temp = @import("../store/fixture.zig");
const dirs = @import("../store/directory.zig");
const tree = @import("../platform/path.zig");
const auth = @import("store.zig");
const Store = auth.Store;
const Bytes = []const u8;
const file = "auth.json";
const sample = auth.Credential{ .api_key = "synthetic-only" };

const Change = struct {
    next: ?auth.Credential = null,
    previous: ?auth.Kind = null,
    calls: usize = 0,
    cancel: ?*os.Cancel = null,
    fn make(self: *Change) auth.Modify {
        return .{ .ctx = self, .apply = apply };
    }
    fn apply(ctx: *anyopaque, prev: ?auth.Credential) !?auth.Credential {
        const self: *Change = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.previous = if (prev) |v| std.meta.activeTag(v) else null;
        if (self.cancel) |token| token.stop();
        return self.next;
    }
};
fn replace(dir: dirs.Directory, raw: Bytes) !void {
    const target = try @import("../platform/replace.zig").Target.open(dir.root, file, true, &.{});
    defer target.close();
    try target.commit(raw, &.{});
}
fn expectKey(store: *Store) !void {
    const key = (try store.readKey(.openai, &.{})).?;
    defer key.deinit();
    try t.expect(std.mem.eql(u8, key.bytes, sample.api_key));
    key.bytes[0] = 'X';
}

test "modify returning null preserves the file and the old provider, delete is separate" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    var other = try Store.init(location);
    defer other.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    var edit = Change{};
    try t.expectEqual(.unchanged, try store.modify(.openai, edit.make(), &.{}));
    try t.expectEqual(.unchanged, try store.delete(.openai, &.{}));
    try t.expect(edit.previous == null and (try tree.lookup(dir.root.fd, file)) == null);
    edit.next = sample;
    try t.expectEqual(.committed, try store.modify(.openai, edit.make(), &.{}));
    const stamp = (try tree.lookup(dir.root.fd, file)).?;
    try t.expectEqual(0o600, stamp.mode & 0o777);
    const revision = store.reader.generation;
    try expectKey(&store);
    try expectKey(&store);
    try t.expectEqual(revision + 1, store.reader.generation);
    edit.next = null;
    try t.expectEqual(.unchanged, try store.modify(.openai, edit.make(), &.{}));
    try t.expectEqual(.api_key, edit.previous.?);
    try t.expect(dirs.Directory.sameVersion(stamp, (try tree.lookup(dir.root.fd, file)).?));
    edit.next = .{ .oauth = .{ .access = "synthetic-access", .refresh = "synthetic-refresh", .expires = 1000 } };
    try t.expectEqual(.committed, try other.modify(.anthropic, edit.make(), &.{}));
    try t.expectEqual(.committed, try store.delete(.openai, &.{}));
    try t.expect(try store.readKey(.openai, &.{}) == null);
    try t.expectError(error.UnsupportedCredentialSource, store.readKey(.anthropic, &.{}));
    const remaining = try store.list(&.{});
    try t.expectEqual(1, remaining.len);
    try t.expectEqual(auth.Info{ .providerId = .anthropic, .type = .oauth }, remaining.rows[0]);
    try t.expectEqual(.committed, try other.delete(.anthropic, &.{}));
    try t.expectEqual(0, (try store.list(&.{})).len);
}

test "unchanged API keys and OAuth values preserve the revision, a changed field commits" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    var edit = Change{ .next = sample };
    const changes = [_]auth.Credential{
        sample,                                                                .{ .api_key = "synthetic-next" },
        .{ .oauth = .{ .access = "first", .refresh = "abc", .expires = 20 } }, .{ .oauth = .{ .access = "first", .refresh = "abc", .expires = 21 } },
        .{ .oauth = .{ .access = "other", .refresh = "abc", .expires = 21 } }, .{ .oauth = .{ .access = "other", .refresh = "def", .expires = 21 } },
    };
    for (changes) |value| {
        edit.next = value;
        try t.expectEqual(.committed, try store.modify(.openai, edit.make(), &.{}));
        const before = (try tree.lookup(dir.root.fd, file)).?;
        try t.expectEqual(.unchanged, try store.modify(.openai, edit.make(), &.{}));
        try t.expect(dirs.Directory.sameVersion(before, (try tree.lookup(dir.root.fd, file)).?));
    }
}

test "deleting a missing credential never invalidates an unrelated active reader" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    var store = try Store.init(.{ .name = path });
    defer store.deinit();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    const lease = (try store.reader.borrow(&.{}, false)).?;
    defer lease.close();
    try t.expectEqual(.unchanged, try store.delete(.google, &.{}));
    try lease.check(&.{});
    try t.expectEqual(1, store.lastList().?.len);
}

test "failed explicit reload preserves prior metadata, never authorizes with stale bytes or overwrites corruption" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    try store.reload(&.{});
    try t.expectEqual(1, store.lastList().?.len);
    for ([_]Bytes{ "{bad", "[]", "{\"openai\":{}}", "{\"openai\":{\"type\":\"api_key\",\"key\":32}}", "{\"openai\":null,\"openai\":null}" }) |bad| {
        try replace(dir, bad);
        const before = (try tree.lookup(dir.root.fd, file)).?;
        try t.expectError(error.InvalidCredentialStore, store.reload(&.{}));
        try t.expect(store.reader.current == null);
        try t.expectError(error.InvalidCredentialStore, store.list(&.{}));
        try t.expectError(error.InvalidCredentialStore, store.readKey(.openai, &.{}));
        try t.expectError(error.InvalidCredentialStore, store.modify(.openai, edit.make(), &.{}));
        try t.expectError(error.InvalidCredentialStore, store.delete(.openai, &.{}));
        try t.expectEqual(1, edit.calls);
        try t.expectEqual(.openai, store.lastList().?.rows[0].providerId);
        try t.expect(dirs.Directory.sameVersion(before, (try tree.lookup(dir.root.fd, file)).?));
    }
    try replace(dir, "\xef\xbb\xbf{\"google\":{\"type\":\"api_key\",\"key\":\"!do-not-run\"}}");
    try store.reload(&.{});
    try t.expectEqual(.google, store.lastList().?.rows[0].providerId);
    try t.expectError(error.UnsupportedCredentialSource, store.readKey(.google, &.{}));
    try t.expectEqual(0, std.c.unlinkat(dir.root.fd, file, 0));
    try t.expectEqual(0, (try store.list(&.{})).len);
    try t.expect(store.lastList() == null);
}

test "a failed revision check drops secret data even when no replacement can be loaded" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    try expectKey(&store);
    const fd = try std.posix.openat(dir.root.fd, file, .{}, 0);
    defer _ = std.c.close(fd);
    try t.expectEqual(0, std.c.fchmod(fd, 0o644));
    try t.expectError(error.UnsafeStateFile, store.reload(&.{}));
    try t.expect(store.reader.current == null);
    try t.expectEqual(.openai, store.lastList().?.rows[0].providerId);
    try t.expectEqual(0, std.c.fchmod(fd, 0o600));
    try expectKey(&store);
}

test "an empty key comparison detects a login that appeared without creating a missing file" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    try t.expectEqual(.unchanged, try store.changeKey(.openai, null, null, &.{}));
    try t.expect(try tree.lookup(dir.root.fd, ".auth-openai.lock") == null);
    try replace(dir, "{\"openai\":{\"type\":\"api_key\",\"key\":\"unexpected\"}}");
    try t.expectError(error.CredentialChanged, store.changeKey(.openai, null, null, &.{}));
}

test "an exact prior string cannot authorize deleting a dynamic source as a literal key" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    for ([_]Bytes{ "$OPENAI_API_KEY", "!never" }) |raw| {
        var edit = Change{ .next = .{ .api_key = raw } };
        _ = try store.modify(.openai, edit.make(), &.{});
        const before = (try tree.lookup(dir.root.fd, file)).?;
        try t.expectError(error.UnsupportedCredentialSource, store.changeKey(.openai, raw, null, &.{}));
        try t.expectError(error.UnsupportedCredentialSource, store.changeKey(.openai, raw, "literal", &.{}));
        try t.expect(dirs.Directory.sameVersion(before, (try tree.lookup(dir.root.fd, file)).?));
    }
}

test "key changes compare the previous account under lock and never consume rotation state" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    try t.expectEqual(.committed, try store.changeKey(.openai, null, sample.api_key, &.{}));
    try t.expectEqual(.unchanged, try store.changeKey(.openai, sample.api_key, sample.api_key, &.{}));
    try t.expectError(error.CredentialChanged, store.changeKey(.openai, "different", null, &.{}));
    try t.expectError(error.UnsupportedCredentialSource, store.changeKey(.openai, sample.api_key, "!never", &.{}));
    const dir = (try location.open(false)).?;
    defer dir.close();
    const before = (try tree.lookup(dir.root.fd, file)).?;
    const fd = try std.posix.openat(dir.root.fd, ".auth-openai.lock", .{ .ACCMODE = .WRONLY }, 0);
    defer _ = std.c.close(fd);
    try os.write(fd, "\x01");
    try t.expectError(error.RotationNeedsReview, store.changeKey(.openai, sample.api_key, null, &.{}));
    try t.expectEqual(1, (try tree.stat(fd)).size);
    try t.expectEqual(0, std.c.unlinkat(dir.root.fd, ".auth-openai.lock", 0));
    try t.expectError(error.RotationNeedsReview, store.changeKey(.openai, sample.api_key, "different", &.{}));
    try t.expect(dirs.Directory.sameVersion(before, (try tree.lookup(dir.root.fd, file)).?));
}

test "a rotation marker retires cached secrets without interrupting another reader" {
    for ([_]bool{ false, true }) |shared| {
        const path = try temp.directory();
        defer temp.cleanup(path);
        const location = dirs.Location{ .name = path };
        var store = try Store.init(location);
        defer store.deinit();
        var edit = Change{ .next = sample };
        _ = try store.modify(.openai, edit.make(), &.{});
        try expectKey(&store);
        const dir = (try location.open(false)).?;
        defer dir.close();
        {
            const lease = if (shared) try store.reader.borrow(&.{}, false) else null;
            defer if (lease) |v| v.close();
            const marker = try std.posix.openat(dir.root.fd, ".auth-openai.lock", .{ .ACCMODE = .WRONLY }, 0);
            defer _ = std.c.close(marker);
            try os.write(marker, "\x00");
            try t.expectEqual(0, std.c.unlinkat(dir.root.fd, file, 0));
            try t.expectError(error.RotationNeedsReview, store.readKey(.openai, &.{}));
            if (lease) |v| try v.check(&.{});
        }
        try t.expect(store.reader.current == null);
        try t.expectEqual(1, store.lastList().?.len);
    }
}

test "readKey discards cached secrets after the user directory is revoked or moved" {
    const parent = try temp.directory();
    defer temp.cleanup(parent);
    const path = try t.allocator.printSentinel("{s}/agent", .{parent}, 0);
    defer t.allocator.free(path);
    const moved = try t.allocator.printSentinel("{s}/moved", .{parent}, 0);
    defer t.allocator.free(moved);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    const dir = (try location.open(false)).?;
    defer dir.close();
    try expectKey(&store);
    try t.expectEqual(0, std.c.fchmod(dir.root.fd, 0o755));
    try t.expectError(error.UnsafeStateDirectory, store.readKey(.openai, &.{}));
    const revoked = store.reader.current == null and store.lastList().?.len == 1;
    try t.expectEqual(0, std.c.fchmod(dir.root.fd, 0o700));
    try expectKey(&store);
    try t.expectEqual(0, std.c.rename(path.ptr, moved.ptr));
    try t.expect(try store.readKey(.openai, &.{}) == null);
    try t.expect(store.reader.current == null and store.lastList() == null);
    try t.expect(revoked);
}

test "cancellation and invalid changes return without publishing a replacement" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    const dir = (try location.open(false)).?;
    defer dir.close();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    const before = (try tree.lookup(dir.root.fd, file)).?;
    var cancel: os.Cancel = .{};
    edit.next = .{ .api_key = "never-published" };
    edit.cancel = &cancel;
    try t.expectError(error.Aborted, store.modify(.openai, edit.make(), &cancel));
    try t.expectError(error.Aborted, store.modify(.openai, edit.make(), &cancel));
    try t.expectEqual(2, edit.calls);
    edit.next = .{ .api_key = "not-a-key\n" };
    edit.cancel = null;
    try t.expectError(error.InvalidCredentialStore, store.modify(.openai, edit.make(), &.{}));
    try t.expect(dirs.Directory.sameVersion(before, (try tree.lookup(dir.root.fd, file)).?));
    try expectKey(&store);
}

const Query = struct {
    cancel: os.Cancel = .{},
    reload: bool,
    failure: ?anyerror = null,
    fn run(self: *Query, store: *Store) void {
        if (self.reload) {
            store.reload(&self.cancel) catch |err| {
                self.failure = err;
            };
        } else {
            _ = store.list(&self.cancel) catch |err| {
                self.failure = err;
                return;
            };
        }
    }
};
test "coalesced credential readers withdraw individually and join the last cancelled reload" {
    const path = try temp.directory();
    defer temp.cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(location);
    defer store.deinit();
    var edit = Change{ .next = sample };
    _ = try store.modify(.openai, edit.make(), &.{});
    try store.reload(&.{});
    for ([_]bool{ false, true }) |last| {
        const generation = store.reader.generation;
        const lock = (try location.open(false)).?;
        var locked = true;
        defer if (locked) lock.close();
        try lock.lock();
        var first = Query{ .reload = true };
        var second = Query{ .reload = false };
        const a = try std.Thread.spawn(.{}, Query.run, .{ &first, &store });
        var a_done = false;
        defer if (!a_done) a.join();
        try temp.awaitReaders(&store, 1);
        const b = try std.Thread.spawn(.{}, Query.run, .{ &second, &store });
        var b_done = false;
        defer if (!b_done) b.join();
        try temp.awaitReaders(&store, 2);
        first.cancel.stop();
        a.join();
        a_done = true;
        try t.expectEqual(error.Aborted, first.failure.?);
        try temp.awaitReaders(&store, 1);
        try t.expect(!store.reader.current.?.cancel.stopped());
        if (last) second.cancel.stop() else {
            lock.close();
            locked = false;
        }
        b.join();
        b_done = true;
        try t.expectEqual(generation + 1, store.reader.generation);
        try t.expectEqual(last, store.reader.current == null);
        if (last) try t.expectEqual(error.Aborted, second.failure.?) else try t.expect(second.failure == null);
        try t.expectEqual(.openai, store.lastList().?.rows[0].providerId);
    }
    try expectKey(&store);
}
