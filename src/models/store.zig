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
const Table = struct {
    map: std.StringHashMapUnmanaged(Bytes) = .empty,
    // Only edits need the original key order. Readers retain byte spans, not JSON trees.
    order: std.ArrayList(Bytes) = .empty,
    pub fn jsonStringify(self: Table, w: *std.json.Stringify) !void {
        try w.beginObject();
        for (self.order.items) |key| {
            const value = self.map.get(key) orelse continue;
            try w.objectField(key);
            try w.beginWriteRaw();
            try w.writer.writeAll(value);
            w.endWriteRaw();
        }
        try w.endObject();
    }
};
fn index(a: Allocator, bytes: Bytes, comptime writing: bool) !Table {
    const raw = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    try wire.validate(a, raw, limits.max.frame);
    var s = std.json.Scanner.initCompleteInput(a, raw);
    defer s.deinit();
    if (try s.next() != .object_begin) return error.InvalidModelCache;
    var table: Table = .{};
    while (true) {
        const key = switch (try s.nextAlloc(a, .alloc_if_needed)) {
            .object_end => break,
            .string, .allocated_string => |k| k,
            else => return error.InvalidModelCache,
        };
        const item = try table.map.getOrPut(a, key);
        if (item.found_existing) return error.DuplicateField;
        item.value_ptr.* = (try wire.Span.jsonParse(a, &s, .{})).bytes;
        if (writing) try table.order.append(a, key);
    }
    return table;
}

pub fn decode(a: Allocator, provider: Bytes, bytes: Bytes) !Value {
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

/// The index borrows the snapshot arena. Decode each provider into its consumer's own arena.
pub const Snapshot = struct {
    table: Table = .{},
    pub fn read(self: Snapshot, a: Allocator, provider: Bytes) !?Value {
        const entry = self.table.map.get(provider) orelse return null;
        return try decode(a, provider, entry);
    }
};

const Load = struct {
    version: std.c.Stat,
    pool: std.heap.ArenaAllocator,
    cancel: os.Cancel = .{},
    thread: ?std.Thread = null,
    readers: usize = 1,
    done: bool = false,
    result: anyerror!Snapshot = undefined,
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
    /// One-shot inventory and the coalesced reader use the same locked, revision-bound load.
    pub fn snapshot(self: *Store, a: Allocator, root: ?tree.Root, version: std.c.Stat, cancel: *const os.Cancel) !Snapshot {
        const dir = try self.open(false) orelse return error.FileChanged;
        defer dir.close();
        if (root) |pinned| if (!tree.sameFile(try tree.stat(pinned.fd), try tree.stat(dir.root.fd))) return error.FileChanged;
        try dir.lockWith(cancel);
        try self.verifyTarget(dir.root);
        try cancel.check();
        const bytes = dir.readVersion(a, filename, version) catch |err| return if (err == error.FileNotFound) error.FileChanged else err;
        try cancel.check();
        const table = try index(a, bytes, false);
        try self.verifyTarget(dir.root);
        const actual = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
        if (!dirs.Directory.sameVersion(version, actual)) return error.FileChanged;
        try cancel.check();
        return .{ .table = table };
    }
    fn worker(self: *Store, job: *Load) void {
        const result = self.snapshot(job.pool.allocator(), null, job.version, &job.cancel);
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
    fn wait(self: *Store, job: *Load, cancel: *const os.Cancel) !Snapshot {
        self.gate.lock();
        defer self.gate.unlock();
        while (!job.done) try self.gate.waitCancellable(cancel);
        try cancel.check();
        return job.result;
    }
    /// Retain only the selected provider's original bytes while a remote check runs.
    pub fn prior(self: *Store, a: Allocator, provider: Bytes, cancel: *const os.Cancel) !Prior {
        if (!catalog.slug(provider)) return error.InvalidProvider;
        try cancel.check();
        const dir = try self.open(false) orelse return .{};
        errdefer dir.close();
        var result = Prior{ .directory = dir };
        if (try self.acquire(cancel)) |job| {
            defer self.release(job);
            const loaded = try self.wait(job, cancel);
            if (loaded.table.map.get(provider)) |bytes| result.bytes = try a.dupe(u8, bytes);
        }
        try self.verifyTarget(dir.root);
        return result;
    }
    /// Materialize just this entry in the caller's arena, never a view into cached bytes.
    pub fn read(self: *Store, a: Allocator, provider: Bytes, cancel: *const os.Cancel) !?Value {
        if (!catalog.slug(provider)) return error.InvalidProvider;
        const job = try self.acquire(cancel) orelse return null;
        defer self.release(job);
        const loaded = try self.wait(job, cancel);
        const detached = try loaded.read(a, provider);
        try cancel.check();
        return detached;
    }

    /// Null deletes a provider. Never merge against the reader's cached revision.
    pub fn update(self: *Store, provider: Bytes, entry: ?Bytes, cancel: *const os.Cancel) !void {
        return self.change(provider, entry, null, cancel);
    }
    pub const Prior = struct {
        directory: ?dirs.Directory = null,
        bytes: ?Bytes = null,
        pub fn close(self: Prior) void {
            if (self.directory) |dir| dir.close();
        }
        fn matches(self: Prior, current: ?Bytes) bool {
            if (self.bytes == null or current == null) return self.bytes == null and current == null;
            return std.mem.eql(u8, self.bytes.?, current.?);
        }
    };
    pub fn change(self: *Store, provider: Bytes, entry: ?Bytes, prior_value: ?Prior, cancel: *const os.Cancel) !void {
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
        const original = if (prior_value) |before| before.directory else null;
        const dir = try self.open(entry != null and original == null) orelse {
            if (original != null) return error.CatalogChanged;
            return;
        };
        defer dir.close();
        if (original) |pinned| if (!tree.sameFile(try tree.stat(pinned.root.fd), try tree.stat(dir.root.fd))) return error.CatalogChanged;
        try dir.lockWith(cancel);
        try self.verifyTarget(dir.root);
        const target = try @import("../platform/replace.zig").Target.open(dir.root, filename, true, cancel);
        defer target.close();
        var table: Table = if (target.original) |file| blk: {
            try dir.validate(file.info);
            try os.requireNoAcl(file.fd);
            break :blk try index(a, try target.read(a, cancel), true);
        } else .{};
        // Compare under the directory lock. A different provider's edit is not a conflict.
        if (prior_value) |before| if (!before.matches(table.map.get(provider))) return error.CatalogChanged;
        if (entry) |bytes| {
            const raw = std.mem.trim(u8, bytes, " \r\n\t");
            if (table.map.get(provider)) |old| if (std.mem.eql(u8, old, raw)) {
                try cancel.check();
                try self.verifyTarget(dir.root);
                const current = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
                if (!dirs.Directory.sameVersion(target.original.?.info, current)) return error.FileChanged;
                return;
            };
            if (!table.map.contains(provider)) try table.order.append(a, provider);
            try table.map.put(a, provider, raw);
        } else if (!table.map.remove(provider)) return;
        const data = try std.mem.concat(a, u8, &.{ try wire.encode(a, table), "\n" });
        try wire.validate(a, data, limits.max.frame);
        try self.verifyTarget(dir.root);
        try target.commitGuarded(data, cancel, self);
    }
};
