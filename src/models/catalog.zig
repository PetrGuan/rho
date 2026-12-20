//! Offline public catalog -> one manifest and one JSON line per provider.
//! Pi packages/ai/scripts/{model-data,hydrate-model-catalog}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const cancel = @import("../platform.zig").Cancel{};
const msg = @import("../protocol/message.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

const format = "rho-catalog-v1";
const epoch = "1970-01-01T00:00:00.000Z";
const max_providers = 256;
const Lists = std.StringHashMapUnmanaged(Bytes);
const empty: Value = .{ .object = .empty };

pub fn slug(s: Bytes) bool {
    if (s.len == 0 or s.len > 128 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    return true;
}

fn before(_: void, a: Bytes, b: Bytes) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn providers(names: []Bytes) !void {
    if (names.len == 0 or names.len > max_providers) return error.InvalidProviderCount;
    std.mem.sortUnstable(Bytes, names, {}, before);
    for (names, 0..) |name, i| {
        if (!slug(name)) return error.InvalidProvider;
        if (i != 0 and eq(name, names[i - 1])) return error.DuplicateProvider;
    }
}

// A public aggregate may exceed the token budget of an individual shard. Index its
// lists without materializing all providers, then parse just one selected list at a time.
fn lists(a: Allocator, bytes: Bytes) !Lists {
    try limits.check(0, bytes.len, limits.max.frame);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    var scan = std.json.Scanner.initCompleteInput(a, bytes);
    defer scan.deinit();
    if (try scan.next() != .object_begin) return error.InvalidCatalog;
    var found: Lists = .empty;
    while (true) {
        try cancel.check();
        const name = switch (try scan.nextAllocMax(a, .alloc_if_needed, 128)) {
            .object_end => break,
            .string, .allocated_string => |s| s,
            else => return error.InvalidProvider,
        };
        if (!slug(name)) return error.InvalidProvider;
        if (found.count() >= max_providers) return error.InvalidProviderCount;
        if (found.contains(name)) return error.DuplicateProvider;
        if (try scan.next() != .array_begin) return error.InvalidModelList;
        const start = scan.cursor - 1;
        while (scan.stackHeight() > 1) {
            _ = try scan.next();
            if (scan.stackHeight() > limits.max.depth) return error.LimitExceeded;
        }
        try found.putNoClobber(a, name, bytes[start..scan.cursor]);
    }
    if (try scan.next() != .end_of_document) return error.InvalidCatalog;
    return found;
}

fn required(v: Value, key: Bytes) !Bytes {
    return try wire.str(v, key) orelse return error.MissingModelField;
}
fn identity(a: Allocator, model: Value) !Bytes {
    const kind = try required(model, "type");
    if (!eq(kind, "chat") and !eq(kind, "image") and !eq(kind, "classifier")) return error.InvalidModelType;
    const id = try required(model, "id");
    if (!msg.validModel(id)) return error.InvalidModelId;
    return a.print("{s}:{s}", .{ kind, id });
}
fn modalities(field: ?Value, output: bool) !void {
    const list = field orelse return error.InvalidModalities;
    if (list != .array or list.array.items.len == 0) return error.InvalidModalities;
    var image = false;
    for (list.array.items) |v| {
        if (v != .string) return error.InvalidModalities;
        if (eq(v.string, "image")) image = true else if (!eq(v.string, "text")) return error.InvalidModalities;
    }
    if (output and !image) return error.InvalidModalities;
}
fn positive(v: Value, key: Bytes) !void {
    const n = try wire.number(v, key) orelse return error.InvalidModelLimit;
    if (n == 0 or n > std.math.maxInt(u53)) return error.InvalidModelLimit;
}
fn validate(model: Value, provider: Bytes, api: Bytes) !void {
    if (!eq(try required(model, "provider"), provider)) return error.WrongProvider;
    if (!eq(try required(model, "api"), api)) return error.WrongApiGroup;
    if (!msg.validModel(try required(model, "name"))) return error.InvalidModelName;
    _ = try required(model, "baseUrl");
    for ([_]Bytes{ "headers", "apiKey", "auth" }) |key| if (wire.field(model, key) != null) return error.CatalogCredentialsUnsupported;
    try modalities(wire.field(model, "input"), false);
    const kind = try required(model, "type");
    if (eq(kind, "image")) {
        try modalities(wire.field(model, "output"), true);
    } else {
        if (wire.field(model, "output") != null) return error.InvalidModalities;
        try positive(model, "contextWindow");
        if (eq(kind, "chat")) {
            if ((wire.field(model, "reasoning") orelse Value.null) != .bool) return error.InvalidReasoning;
            try positive(model, "maxTokens");
        }
    }
    const prices = wire.field(model, "cost") orelse return error.InvalidModelCost;
    for ([_]Bytes{ "input", "output", "cacheRead", "cacheWrite" }) |key| {
        const price: f64 = switch (wire.field(prices, key) orelse return error.InvalidModelCost) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            else => return error.InvalidModelCost,
        };
        if (!std.math.isFinite(price) or price < 0) return error.InvalidModelCost;
    }
}

/// Legacy runtime caches omit the chat type. Normalize only the caller's detached copy.
pub fn validateCached(a: Allocator, provider: Bytes, models: Value) !void {
    if (models != .array) return error.InvalidModelList;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (models.array.items) |*model| {
        if (model.* != .object) return error.InvalidModel;
        if (!model.object.contains("type")) try model.object.put(a, "type", .{ .string = "chat" });
        const key = try identity(a, model.*);
        const api = try required(model.*, "api");
        if (!slug(api)) return error.InvalidApi;
        try validate(model.*, provider, api);
        if ((try seen.getOrPut(a, key)).found_existing) return error.DuplicateModel;
    }
}

fn group(a: Allocator, raw: Bytes) !Bytes {
    try wire.validate(a, raw, limits.max.frame);
    const models = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false });
    if (models != .array or models.array.items.len == 0) return error.EmptyShard;
    var groups = empty;
    for (models.array.items) |model| {
        const api = try required(model, "api");
        if (!slug(api)) return error.InvalidApi;
        const key = try identity(a, model);
        const g = try groups.object.getOrPut(a, api);
        if (!g.found_existing) g.value_ptr.* = empty;
        const entry = try g.value_ptr.object.getOrPut(a, key);
        if (entry.found_existing) return error.DuplicateModel;
        entry.value_ptr.* = model;
    }
    sortFields(&groups);
    return wire.encode(a, groups);
}
fn sortFields(obj: *Value) void {
    const Order = struct {
        keys: []const Bytes,
        pub fn lessThan(self: @This(), i: usize, j: usize) bool {
            return before({}, self.keys[i], self.keys[j]);
        }
    };
    obj.object.sortUnstable(Order{ .keys = obj.object.keys() });
}

// Pi sorts structure keys as UTF-16 strings, including IDs containing non-BMP characters.
const Key = struct {
    units: []const u16,
    name: Bytes,
    api: Bytes,
    fn less(_: void, left: Key, right: Key) bool {
        return std.mem.lessThan(u16, left.units, right.units);
    }
};
fn structure(a: Allocator, tmp: Allocator, provider: Bytes, line: Bytes) !Value {
    const groups = try wire.parse(tmp, line);
    if (groups != .object or groups.object.count() == 0) return error.EmptyShard;
    var keys: std.ArrayList(Key) = .empty;
    for (groups.object.keys(), groups.object.values()) |api, items| {
        if (!slug(api) or items != .object or items.object.count() == 0) return error.InvalidApiGroup;
        const saved = try a.dupe(u8, api);
        for (items.object.keys(), items.object.values()) |key, model| {
            if (!eq(try identity(tmp, model), key)) return error.WrongModelKey;
            try validate(model, provider, api);
            try keys.append(tmp, .{ .units = try std.unicode.utf8ToUtf16LeAlloc(tmp, key), .name = key, .api = saved });
        }
    }
    std.mem.sortUnstable(Key, keys.items, {}, Key.less);
    var result = empty;
    for (keys.items) |key| {
        if (result.object.contains(key.name)) return error.DuplicateModel;
        try result.object.put(a, try a.dupe(u8, key.name), .{ .string = key.api });
    }
    return result;
}
fn hash(a: Allocator, data: Bytes, include_lf: bool) !Bytes {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(data);
    if (include_lf) h.update("\n");
    return a.dupe(u8, &std.fmt.bytesToHex(h.finalResult(), .lower));
}
const Manifest = struct {
    format: Bytes,
    schemaVersion: u8 = 6,
    generatedAt: Bytes = epoch,
    structureHash: Bytes,
    files: Value,
};
fn inspect(a: Allocator, names: []const Bytes, body: Bytes) !Manifest {
    if (body.len == 0 or body[body.len - 1] != '\n') return error.IncompleteSnapshot;
    const count = std.mem.countScalar(u8, body, '\n');
    if (count < names.len) return error.MissingShard;
    if (count > names.len) return error.ExtraShard;
    var index = empty;
    var files = empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    for (names) |provider| {
        try cancel.check();
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const line = lines.next().?;
        const models = try structure(a, scratch.allocator(), provider, line);
        try index.object.put(a, provider, models);
        const filename = try a.print("{s}.json", .{provider});
        // The virtual file includes its terminating LF.
        try files.object.put(a, filename, .{ .string = try hash(a, line, true) });
    }
    sortFields(&files);
    return .{ .format = format, .structureHash = try hash(a, try wire.encode(a, index), false), .files = files };
}

pub fn generate(a: Allocator, source: Bytes, names: []const Bytes) !Bytes {
    const all = try lists(a, source);
    var body: std.ArrayList(u8) = .empty;
    for (names) |name| {
        try cancel.check();
        var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer scratch.deinit();
        const line = try group(scratch.allocator(), all.get(name) orelse return error.MissingProvider);
        try limits.append(a, &body, line, limits.max.frame);
        try limits.append(a, &body, "\n", limits.max.frame);
    }
    const manifest = try inspect(a, names, body.items);
    const header = try wire.encode(a, manifest);
    try limits.check(body.items.len, header.len + 1, limits.max.frame);
    return std.mem.concat(a, u8, &.{ header, "\n", body.items });
}

/// Expected providers come from the build, not the file under test. Only a previous
/// generation being displaced may have a different provider set.
pub fn check(a: Allocator, raw: Bytes, expected: ?[]const Bytes) !void {
    try limits.check(0, raw.len, limits.max.frame);
    const cut = std.mem.findScalar(u8, raw, '\n') orelse return error.IncompleteSnapshot;
    const header = try wire.parse(a, raw[0..cut]);
    if (!eq(try required(header, "format"), format) or try wire.number(header, "schemaVersion") != 6) return error.InvalidManifest;
    if (!eq(try required(header, "generatedAt"), epoch)) return error.InvalidCatalogTimestamp;
    const files = wire.field(header, "files") orelse return error.MissingShard;
    if (files != .object or files.object.count() > max_providers) return error.InvalidManifest;
    const names = try a.alloc(Bytes, files.object.count());
    for (files.object.keys(), names) |filename, *name| name.* = std.mem.cutSuffix(u8, filename, ".json") orelse return error.InvalidManifest;
    try providers(names);
    if (expected) |wanted| {
        if (names.len != wanted.len) return error.ProviderSetMismatch;
        for (names, wanted) |actual, want| if (!eq(actual, want)) return error.ProviderSetMismatch;
    }
    const calculated = try inspect(a, names, raw[cut + 1 ..]);
    for (files.object.keys()) |filename| {
        if (!eq(try required(files, filename), try required(calculated.files, filename))) return error.ShardHashMismatch;
    }
    if (!eq(try required(header, "structureHash"), calculated.structureHash)) return error.StructureHashMismatch;
    if (!eq(try wire.encode(a, calculated), raw[0..cut])) return error.InvalidManifest;
}
