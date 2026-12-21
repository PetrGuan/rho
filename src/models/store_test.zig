const std = @import("std");
const t = std.testing;
const os = @import("../platform.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const Store = @import("store.zig").Store;
const Bytes = []const u8;
const one =
    \\{"models":[{"id":"m1","name":"first","provider":"one","api":"test","baseUrl":"","input":["text"],"cost":{"input":0,"output":1,"cacheRead":0,"cacheWrite":0},"contextWindow":1024,"maxTokens":256,"reasoning":false,"compat":{"value":9007199254740993.0}}],"checkedAt":100,"etag":"\"v1\""}
;
const two =
    \\{"models":[],"lastModified":50,"checkedAt":200,"source":"example"}
;
const name = "models-store.json";

// A real user Location must be outside the checkout, including its .zig-cache/tmp.
pub fn directory() ![:0]u8 {
    var salt: [16]u8 = undefined;
    std.c.arc4random_buf(&salt, salt.len);
    const path = try t.allocator.printSentinel("/private/tmp/rho-models-{s}", .{std.fmt.bytesToHex(salt, .lower)}, 0);
    errdefer t.allocator.free(path);
    if (std.c.mkdir(path.ptr, 0o700) != 0) return error.CreateDirectoryFailed;
    return path;
}
pub fn cleanup(path: [:0]u8) void {
    defer t.allocator.free(path);
    std.Io.Dir.cwd().deleteTree(t.io, path) catch @panic("test store cleanup");
}
fn first(v: std.json.Value) *std.json.Value {
    return &v.object.get("models").?.array.items[0];
}

test "model store returns detached copies and rereads the whole file when merging one provider" {
    const path = try directory();
    defer cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(t.allocator, location);
    defer store.deinit();
    var other = try Store.init(t.allocator, location);
    defer other.deinit();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try store.update("one", null, &.{});
    try t.expect(try store.read(a, "one", &.{}) == null);
    try t.expectEqual(0, store.generation);
    try store.update("one", one, &.{});
    const x = (try store.read(a, "one", &.{})).?;
    try t.expectEqualStrings("chat", (try wire.str(first(x).*, "type")).?);
    first(x).object.getPtr("name").?.* = .{ .string = "changed" };
    first(x).object.getPtr("cost").?.object.getPtr("output").?.* = .{ .integer = 14 };
    try store.update("one", "  " ++ one ++ "\r\n", &.{});
    const old = (try store.read(a, "one", &.{})).?;
    try t.expectEqualStrings("first", (try wire.str(first(old).*, "name")).?);
    try t.expectEqual(1, (try wire.number(first(old).object.get("cost").?, "output")).?);
    try t.expect(try store.read(a, "missing", &.{}) == null);
    try t.expectEqual(1, store.generation);
    try other.update("two", two, &.{});
    try store.update("third", "{\"models\":[]}", &.{});
    const y = (try store.read(a, "two", &.{})).?;
    try t.expectEqual(200, (try wire.number(y, "checkedAt")).?);
    try t.expectEqual(0, y.object.get("models").?.array.items.len);
    try t.expectEqual(2, store.generation);
    const dir = (try location.open(false)).?;
    defer dir.close();
    const bytes = (try dir.read(a, name)).?;
    try t.expect(std.mem.find(u8, bytes, one) != null);
    try other.update("one", null, &.{});
    try t.expect(try store.read(a, "one", &.{}) == null);
    try t.expectEqual(3, store.generation);
    try t.expectEqualStrings("\"v1\"", (try wire.str(old, "etag")).?);
    try t.expect(try store.read(a, "third", &.{}) != null);
    try t.expectEqual(0, std.c.unlinkat(dir.root.fd, name, 0));
    try t.expect(try store.read(a, "third", &.{}) == null);
    try t.expect(store.current == null);
}

const Reader = struct {
    cancel: os.Cancel = .{},
    key: Bytes,
    value: ?u64 = null,
    failure: ?anyerror = null,
    fn run(self: *Reader, store: *Store) void {
        var pool = std.heap.ArenaAllocator.init(t.allocator);
        defer pool.deinit();
        const entry = store.read(pool.allocator(), self.key, &self.cancel) catch |err| {
            self.failure = err;
            return;
        };
        if (entry) |v| self.value = wire.number(v, "checkedAt") catch unreachable;
    }
};
fn awaitReaders(store: *Store, count: usize) !void {
    const start = os.nowMs(.MONOTONIC);
    store.gate.lock();
    defer store.gate.unlock();
    while (store.current == null or store.current.?.readers != count or store.current.?.done) {
        if (os.nowMs(.MONOTONIC) - start > 750) return error.ReaderTimeout;
        try store.gate.waitCancellable(&.{});
    }
}

test "a shared reload survives one withdrawal and only the last cancellation stops the worker" {
    const path = try directory();
    defer cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(t.allocator, location);
    defer store.deinit();
    try store.update("one", one, &.{});
    try store.update("two", two, &.{});
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    for ([_]bool{ false, true }, 0..) |both, i| {
        if (both) try store.update("two", "{\"models\":[],\"checkedAt\":201}", &.{});
        const lock = (try location.open(false)).?;
        var locked = true;
        defer if (locked) lock.close();
        try lock.lock();
        var x = Reader{ .key = "one" };
        var y = Reader{ .key = "two" };
        const first_thread = try std.Thread.spawn(.{}, Reader.run, .{ &x, &store });
        var joined = false;
        defer if (!joined) first_thread.join();
        try awaitReaders(&store, 1);
        const second_thread = try std.Thread.spawn(.{}, Reader.run, .{ &y, &store });
        var finished = false;
        defer if (!finished) second_thread.join();
        try awaitReaders(&store, 2);
        x.cancel.stop();
        first_thread.join();
        joined = true;
        try t.expectEqual(error.Aborted, x.failure.?);
        try awaitReaders(&store, 1);
        try t.expect(!store.current.?.cancel.stopped());
        if (both) y.cancel.stop() else {
            lock.close();
            locked = false;
        }
        second_thread.join();
        finished = true;
        try t.expectEqual(i + 1, store.generation);
        if (both) {
            try t.expectEqual(error.Aborted, y.failure.?);
            try t.expect(store.current == null);
            lock.close();
            locked = false;
        } else {
            const job = &store.current.?;
            try t.expect(job.done and job.readers == 0 and job.thread == null and !job.cancel.stopped());
            try t.expect(y.failure == null);
            try t.expectEqual(200, y.value.?);
        }
        try t.expect(try store.read(pool.allocator(), "one", &.{}) != null);
        try t.expectEqual(i + 1 + @as(usize, @intFromBool(both)), store.generation);
    }
}

test "cancelling a writer blocked on the directory lock leaves no delayed update" {
    const Delay = struct {
        fn stop(token: *os.Cancel) void {
            var fds: [0]std.c.pollfd = .{};
            _ = std.c.poll(&fds, 0, 30);
            token.stop();
        }
    };
    const path = try directory();
    defer cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(t.allocator, location);
    defer store.deinit();
    try store.update("one", one, &.{});
    {
        const lock = (try location.open(false)).?;
        defer lock.close();
        try lock.lock();
        var cancel: os.Cancel = .{};
        const thread = try std.Thread.spawn(.{}, Delay.stop, .{&cancel});
        defer thread.join();
        try t.expectError(error.Aborted, store.update("two", two, &cancel));
    }
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    try t.expect(try store.read(pool.allocator(), "one", &.{}) != null);
    try t.expect(try store.read(pool.allocator(), "two", &.{}) == null);
}

test "a revision displaced while waiting for the directory lock cannot be published under its old key" {
    const path = try directory();
    defer cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(t.allocator, location);
    defer store.deinit();
    try store.update("one", one, &.{});
    var reader = Reader{ .key = "one" };
    {
        const lock = (try location.open(false)).?;
        var locked = true;
        defer if (locked) lock.close();
        try lock.lock();
        const thread = try std.Thread.spawn(.{}, Reader.run, .{ &reader, &store });
        defer thread.join();
        try awaitReaders(&store, 1);
        const target = try @import("../platform/replace.zig").Target.open(lock.root, name, false, &.{});
        defer target.close();
        try target.commit("{\"one\":{\"models\":[],\"checkedAt\":300}}", &.{});
        lock.close();
        locked = false;
    }
    try t.expectEqual(error.FileChanged, reader.failure.?);
    try t.expect(store.current == null);
    reader = .{ .key = "one" };
    reader.run(&store);
    try t.expectEqual(300, reader.value.?);
    try t.expectEqual(2, store.generation);
}

test "a broken revision is never served as an old success or overwritten by a partial update" {
    const path = try directory();
    defer cleanup(path);
    const location = dirs.Location{ .name = path };
    var store = try Store.init(t.allocator, location);
    defer store.deinit();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectError(error.InvalidAgentDir, Store.init(t.allocator, .{ .name = path, .project = true }));
    try t.expectError(error.WrongProvider, store.update("two", one, &.{}));
    try t.expectError(error.InvalidModelCacheField, store.update("two", "{\"models\":[],\"apiKey\":\"synthetic\"}", &.{}));
    try store.update("one", one, &.{});
    try t.expect(try store.read(a, "one", &.{}) != null);
    const dir = (try location.open(false)).?;
    defer dir.close();
    const target = try @import("../platform/replace.zig").Target.open(dir.root, name, false, &.{});
    try target.commit("{\"one\":1,\"one\":2}", &.{});
    target.close();
    try t.expectError(error.DuplicateField, store.read(a, "one", &.{}));
    try t.expectError(error.DuplicateField, store.update("two", two, &.{}));
    try t.expectEqualStrings("{\"one\":1,\"one\":2}", (try dir.read(a, name)).?);
    const next = try @import("../platform/replace.zig").Target.open(dir.root, name, false, &.{});
    try next.commit("\xef\xbb\xbf{\"one\":{\"models\":false}}", &.{});
    next.close();
    try store.update("two", two, &.{});
    try t.expectError(error.InvalidModelList, store.read(a, "one", &.{}));
    try t.expect(try store.read(a, "two", &.{}) != null);
}
