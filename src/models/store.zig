//! Provider cache, not user model declarations or credentials. Share one Store per user root.
//! Pi coding-agent/src/core/models-store.ts and ai/src/models-store.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const catalog = @import("catalog.zig");
const Gate = @import("../runtime.zig").Gate;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const filename = "models-store.json";

// Preserve unrelated provider data, including numbers outside binary64 precision.
const Entry = struct {
    bytes: Bytes,
    pub fn jsonParse(a: Allocator, scan: *std.json.Scanner, opts: std.json.ParseOptions) !Entry {
        return .{ .bytes = (try wire.Span.jsonParse(a, scan, opts)).bytes };
    }
    pub fn jsonStringify(self: Entry, w: *std.json.Stringify) !void {
        try w.beginWriteRaw();
        try w.writer.writeAll(self.bytes);
        w.endWriteRaw();
    }
};
const Table = std.json.ArrayHashMap(Entry);
fn index(a: Allocator, bytes: Bytes) !Table {
    const raw = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    try wire.validate(a, raw, limits.max.frame);
    return std.json.parseFromSliceLeaky(Table, a, raw, .{});
}

fn decode(a: Allocator, provider: Bytes, bytes: Bytes) !Value {
    const entry = try wire.parse(a, bytes);
    const models = wire.field(entry, "models") orelse return error.MissingModels;
    for (entry.object.keys()) |key| {
        const field = std.meta.stringToEnum(enum { models, lastModified, checkedAt, etag, source }, key) orelse return error.InvalidModelCacheField;
        switch (field) {
            .models => {},
            .lastModified, .checkedAt => _ = try wire.number(entry, key) orelse return error.InvalidModelTimestamp,
            .etag, .source => {
                const text = try wire.str(entry, key) orelse return error.InvalidModelSource;
                if (text.len > 4096 or std.mem.findAny(u8, text, "\x00\r\n") != null) return error.InvalidModelSource;
            },
        }
    }
    try catalog.validateCached(a, provider, models);
    return entry;
}

const Load = struct {
    version: std.c.Stat,
    pool: std.heap.ArenaAllocator,
    cancel: os.Cancel = .{},
    thread: ?std.Thread = null,
    readers: usize = 1,
    done: bool = false,
    result: anyerror!Table = undefined,
};

pub const Store = struct {
    gpa: Allocator,
    location: dirs.Location,
    gate: Gate = .{},
    current: ?Load = null,
    generation: u64 = 0,

    /// Borrow the resolved user Location and a thread-safe allocator through the last caller.
    pub fn init(gpa: Allocator, user: dirs.Location) !Store {
        if (user.project) return error.InvalidAgentDir;
        return .{ .gpa = gpa, .location = user };
    }
    pub fn deinit(self: *Store) void {
        if (self.current) |*job| {
            std.debug.assert(job.readers == 0 and job.thread == null);
            job.pool.deinit();
        }
        self.gate.deinit();
    }

    fn open(self: *Store, create: bool) !?dirs.Directory {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        return self.location.openUserFile(scratch.allocator(), try os.cwd(&buf), filename, create);
    }
    // The inode alone does not pin private permissions or a Pi directory alias across a wait.
    pub fn verifyTarget(self: *Store, root: tree.Root) !void {
        const live = try self.open(false) orelse return error.FileChanged;
        defer live.close();
        if (!tree.sameFile(try tree.stat(live.root.fd), try tree.stat(root.fd))) return error.FileChanged;
    }
    fn revision(self: *Store) !?std.c.Stat {
        const dir = try self.open(false) orelse return null;
        defer dir.close();
        const info = try tree.lookup(dir.root.fd, filename) orelse return null;
        try dir.validate(info);
        return info;
    }
    fn load(self: *Store, job: *Load) !Table {
        const dir = try self.open(false) orelse return error.FileChanged;
        defer dir.close();
        try dir.lockWith(&job.cancel);
        try self.verifyTarget(dir.root);
        try job.cancel.check();
        const a = job.pool.allocator();
        const bytes = try dir.readVersion(a, filename, job.version);
        try job.cancel.check();
        const table = try index(a, bytes);
        try self.verifyTarget(dir.root);
        const actual = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
        if (!dirs.Directory.sameVersion(job.version, actual)) return error.FileChanged;
        return table;
    }
    fn worker(self: *Store, job: *Load) void {
        const result = self.load(job);
        self.gate.lock();
        defer self.gate.unlock();
        job.result = result;
        job.done = true;
        self.gate.wake();
    }
    fn acquire(self: *Store, cancel: *const os.Cancel) !?*Load {
        while (true) {
            try cancel.check();
            self.gate.lock();
            const generation = self.generation;
            self.gate.unlock();
            const version = try self.revision();
            self.gate.lock();
            defer self.gate.unlock();
            try cancel.check();
            // A slower stat must not evict a newer load installed while the gate was free.
            if (generation != self.generation) continue;
            const info = version orelse {
                if (self.current) |*job| if (job.readers == 0) {
                    job.pool.deinit();
                    self.current = null;
                };
                return null;
            };
            if (self.current) |*job| {
                if (!job.cancel.stopped() and dirs.Directory.sameVersion(job.version, info) and (!job.done or !std.meta.isError(job.result))) {
                    job.readers += 1;
                    return job;
                }
                if (job.readers != 0) {
                    while (generation == self.generation and self.current != null and self.current.?.readers != 0) try self.gate.waitCancellable(cancel);
                    continue;
                }
                job.pool.deinit();
                self.current = null;
            }
            self.generation = try std.math.add(u64, self.generation, 1);
            self.current = .{ .version = info, .pool = std.heap.ArenaAllocator.init(self.gpa) };
            const job = &self.current.?;
            errdefer self.current = null;
            job.thread = try std.Thread.spawn(.{}, worker, .{ self, job });
            return job;
        }
    }
    fn release(self: *Store, job: *Load) void {
        self.gate.lock();
        defer self.gate.unlock();
        if (job.readers == 1) {
            if (!job.done) {
                job.cancel.stop();
                while (!job.done) self.gate.wait();
            }
            if (job.thread) |thread| thread.join();
            job.thread = null;
        }
        job.readers -= 1;
        if (job.readers != 0) return;
        if (job.cancel.stopped() or std.meta.isError(job.result)) {
            job.pool.deinit();
            self.current = null;
        }
        self.gate.wake();
    }
    /// Materialize just this entry in the caller's arena, never a view into cached bytes.
    pub fn read(self: *Store, a: Allocator, provider: Bytes, cancel: *const os.Cancel) !?Value {
        if (!catalog.slug(provider)) return error.InvalidProvider;
        const job = try self.acquire(cancel) orelse return null;
        defer self.release(job);
        const item = blk: {
            self.gate.lock();
            defer self.gate.unlock();
            while (!job.done) try self.gate.waitCancellable(cancel);
            try cancel.check();
            break :blk (try job.result).map.get(provider) orelse return null;
        };
        const detached = try decode(a, provider, item.bytes);
        try cancel.check();
        return detached;
    }

    /// Null deletes a provider. Never merge against the reader's cached revision.
    pub fn update(self: *Store, provider: Bytes, entry: ?Bytes, cancel: *const os.Cancel) !void {
        try cancel.check();
        if (!catalog.slug(provider)) return error.InvalidProvider;
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        if (entry) |bytes| {
            _ = try decode(a, provider, bytes);
            _ = pool.reset(.free_all);
        }
        try cancel.check();
        const dir = try self.open(entry != null) orelse return;
        defer dir.close();
        try dir.lockWith(cancel);
        try self.verifyTarget(dir.root);
        const target = try @import("../platform/replace.zig").Target.open(dir.root, filename, true, cancel);
        defer target.close();
        var table: Table = if (target.original) |file| blk: {
            try dir.validate(file.info);
            try os.requireNoAcl(file.fd);
            break :blk try index(a, try target.read(a, cancel));
        } else .{};
        if (entry) |bytes| {
            const raw = std.mem.trim(u8, bytes, " \r\n\t");
            if (table.map.get(provider)) |old| if (std.mem.eql(u8, old.bytes, raw)) {
                try cancel.check();
                try self.verifyTarget(dir.root);
                const current = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
                if (!dirs.Directory.sameVersion(target.original.?.info, current)) return error.FileChanged;
                return;
            };
            try table.map.put(a, provider, .{ .bytes = raw });
        } else if (!table.map.orderedRemove(provider)) return;
        const data = try std.mem.concat(a, u8, &.{ try wire.encode(a, table), "\n" });
        try wire.validate(a, data, limits.max.frame);
        try self.verifyTarget(dir.root);
        try target.commitGuarded(data, cancel, self);
    }
};
