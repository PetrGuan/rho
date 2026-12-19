//! Pi core/tools/file-mutation-queue.ts (MIT, Earendil Inc.).
//! Reserve in call order before spawning. Only the workers resolve keys or touch the filesystem.
const std = @import("std");
const limits = @import("../limits.zig");
const os = @import("../platform.zig");
const rt = @import("../runtime.zig");
const unicode = @import("../platform/unicode.zig");
const Bytes = []const u8;

/// Canonical names are only comparison keys. They are never used to open a file.
pub fn keys(a: std.mem.Allocator, cwd: Bytes, names: []const Bytes) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    for (names) |name| {
        const path = try std.fs.path.resolveAlloc(a, &.{ cwd, name });
        try result.append(a, try unicode.normalize(a, path, .path_key));
        const z = std.posix.toPosixPath(path) catch continue;
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        const real = std.mem.span(std.c.realpath(&z, &buf) orelse continue);
        if (!std.mem.eql(u8, path, real) and std.unicode.utf8ValidateSlice(real)) {
            try result.append(a, try unicode.normalize(a, real, .path_key));
        }
    }
    return result.items;
}

/// Creating a/b may create the directory a. Sibling names still run independently.
fn conflict(a: Bytes, b: Bytes) bool {
    const short, const long = if (a.len < b.len) .{ a, b } else .{ b, a };
    const tail = std.mem.cutPrefix(u8, long, short) orelse return false;
    return tail.len == 0 or tail[0] == '/';
}

pub const Entry = struct { names: ?[]const Bytes = null };

pub const Queue = struct {
    gate: rt.Gate = .{},
    entries: [limits.max.tasks]*Entry = undefined,
    len: usize = 0,

    pub fn reserve(self: *Queue, entry: *Entry) !void {
        self.gate.lock();
        defer self.gate.unlock();
        if (self.len == self.entries.len) return error.TooManyMutations;
        self.entries[self.len] = entry;
        self.len += 1;
    }

    fn blocked(self: *Queue, entry: *Entry) bool {
        for (self.entries[0..self.len]) |prior| {
            if (prior == entry) return false;
            const before = prior.names orelse return true;
            for (before) |key| {
                for (entry.names.?) |name| if (conflict(key, name)) return true;
            }
        }
        unreachable;
    }

    pub fn wait(self: *Queue, entry: *Entry, names: []const Bytes, cancel: *const os.Cancel) !void {
        self.gate.lock();
        defer self.gate.unlock();
        entry.names = names;
        self.gate.wake();
        while (self.blocked(entry)) {
            try cancel.check();
            self.gate.wait();
        }
        try cancel.check();
    }

    /// Caller holds the reservation until every syscall has returned, even if cancelled.
    pub fn release(self: *Queue, entry: *Entry) void {
        self.gate.lock();
        defer self.gate.unlock();
        for (self.entries[0..self.len], 0..) |item, i| {
            if (item != entry) continue;
            self.len -= 1;
            std.mem.copyForwards(*Entry, self.entries[i..self.len], self.entries[i + 1 .. self.len + 1]);
            self.gate.wake();
            return;
        }
        unreachable;
    }
};

test "a target conflicts with its ancestors, not siblings or partial component prefixes" {
    var q: Queue = .{};
    defer q.gate.deinit();
    var first: Entry = .{};
    var second: Entry = .{ .names = &.{"/work/a"} };
    try q.reserve(&first);
    try q.reserve(&second);
    try std.testing.expect(q.blocked(&second)); // Second resolved before first.
    first.names = &.{"/work/a/b/c"};
    try std.testing.expect(q.blocked(&second));
    std.mem.swap(?[]const Bytes, &first.names, &second.names);
    try std.testing.expect(q.blocked(&second));
    first.names = &.{ "/work/a/b/d", "/work/a/bb", "/work/ab" };
    try std.testing.expect(!q.blocked(&second));
}

test "cancel does not release a pending mutation; candidate aliases queue, unrelated paths progress" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "first" });
    try tmp.dir.symLink(t.io, "file", "alias", .{});
    var q: Queue = .{};
    defer q.gate.deinit();
    var first: Entry = .{};
    var other: Entry = .{};
    var last: Entry = .{};
    var cancelled: os.Cancel = .{};
    const Waiting = struct {
        q: *Queue,
        entry: Entry = .{},
        names: []const Bytes,
        started: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.q.release(&self.entry);
            self.q.wait(&self.entry, self.names, &.{}) catch unreachable;
            self.started.store(true, .release);
        }
    };
    var second: Waiting = .{ .q = &q, .names = try keys(a, cwd, &.{ "missing", "./file" }) };
    try q.reserve(&first);
    try q.reserve(&second.entry);
    try q.reserve(&other);
    try q.reserve(&last);
    const thread = try std.Thread.spawn(.{}, Waiting.run, .{&second});
    try q.wait(&first, try keys(a, cwd, &.{"alias"}), &cancelled);
    cancelled.stop();
    try q.wait(&other, try keys(a, cwd, &.{"separate"}), &.{});
    q.release(&other);
    const last_names = try keys(a, cwd, &.{"MISSING"});
    q.gate.lock();
    last.names = last_names;
    const blocked = q.blocked(&second.entry) and q.blocked(&last);
    q.gate.unlock();
    const premature = second.started.load(.acquire);
    q.release(&first);
    thread.join();
    try t.expect(blocked and !premature and second.started.load(.acquire));
    try q.wait(&last, last.names.?, &.{});
    q.release(&last);
    try t.expectEqual(0, q.len);
}
