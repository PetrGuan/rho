//! Provider cache, not user model declarations or credentials. Share one Store per user root.
//! Pi coding-agent/src/core/models-store.ts and ai/src/models-store.ts (MIT, Earendil Inc.).
const std = @import("std");
const os = @import("../platform.zig");
const tree = @import("../platform/path.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const catalog = @import("catalog.zig");
const Reader = @import("../store/reader.zig").Reader(Snapshot, filename, false);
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
    pub const max_bytes = limits.max.frame;
    pub fn parse(a: Allocator, bytes: Bytes) !Snapshot {
        return .{ .table = try index(a, bytes, false) };
    }
    pub fn read(self: Snapshot, a: Allocator, provider: Bytes) !?Value {
        const entry = self.table.map.get(provider) orelse return null;
        return try decode(a, provider, entry);
    }
};

pub const Store = struct {
    reader: Reader,
    pub fn init(gpa: Allocator, user: dirs.Location) !Store {
        return .{ .reader = try Reader.init(gpa, user) };
    }
    pub fn deinit(self: *Store) void {
        self.reader.deinit();
    }
    /// Retain only the selected provider's original bytes while a remote check runs.
    pub fn prior(self: *Store, a: Allocator, provider: Bytes, cancel: *const os.Cancel) !Prior {
        if (!catalog.slug(provider)) return error.InvalidProvider;
        try cancel.check();
        const dir = try self.reader.open(false) orelse return .{};
        errdefer dir.close();
        var result = Prior{ .directory = dir };
        if (try self.reader.borrow(cancel, false)) |lease| {
            defer lease.close();
            if (lease.data.table.map.get(provider)) |bytes| result.bytes = try a.dupe(u8, bytes);
        }
        try self.reader.verifyTarget(dir.root);
        return result;
    }
    /// Materialize just this entry in the caller's arena, never a view into cached bytes.
    pub fn read(self: *Store, a: Allocator, provider: Bytes, cancel: *const os.Cancel) !?Value {
        if (!catalog.slug(provider)) return error.InvalidProvider;
        const lease = try self.reader.borrow(cancel, false) orelse return null;
        defer lease.close();
        const detached = try lease.data.read(a, provider);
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
        var pool = std.heap.ArenaAllocator.init(self.reader.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        if (entry) |bytes| {
            _ = try decode(a, provider, bytes);
            _ = pool.reset(.free_all);
        }
        try cancel.check();
        const original = if (prior_value) |before| before.directory else null;
        const dir = try self.reader.open(entry != null and original == null) orelse {
            if (original != null) return error.CatalogChanged;
            return;
        };
        defer dir.close();
        if (original) |pinned| if (!tree.sameFile(try tree.stat(pinned.root.fd), try tree.stat(dir.root.fd))) return error.CatalogChanged;
        try dir.lockWith(cancel);
        try self.reader.verifyTarget(dir.root);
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
                try self.reader.verifyTarget(dir.root);
                const current = try tree.lookup(dir.root.fd, filename) orelse return error.FileChanged;
                if (!dirs.Directory.sameVersion(target.original.?.info, current)) return error.FileChanged;
                return;
            };
            if (!table.map.contains(provider)) try table.order.append(a, provider);
            try table.map.put(a, provider, raw);
        } else if (!table.map.remove(provider)) return;
        const data = try std.mem.concat(a, u8, &.{ try wire.encode(a, table), "\n" });
        try wire.validate(a, data, limits.max.frame);
        try self.reader.verifyTarget(dir.root);
        try target.commitGuarded(data, cancel, &self.reader);
    }
};
