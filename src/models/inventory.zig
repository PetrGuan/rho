//! Offline metadata only. Never construct a provider, inspect credentials or load project data.
const std = @import("std");
const os = @import("../platform.zig");
const listing = @import("../platform/listing.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const cli = @import("../cli.zig");
const http = @import("../providers/http.zig");
const store = @import("store.zig");
const models = @import("compose.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const empty = Value{ .object = .empty };

const tree = @import("../platform/path.zig");
const file = "models.json";

// A cache lock can delay the second layer. Never print rows assembled across a replacement.
const Inputs = struct {
    root: ?dirs.Directory = null,
    models: ?std.c.Stat = null,
    cache: ?std.c.Stat = null,

    fn open(a: Allocator, cwd: Bytes, user: ?dirs.Location) !Inputs {
        const location = user orelse return .{};
        const dir = try location.openUserFile(a, cwd, file, false) orelse return .{};
        errdefer dir.close();
        return .{ .root = dir, .models = try tree.lookup(dir.root.fd, file), .cache = try tree.lookup(dir.root.fd, store.filename) };
    }
    fn close(self: Inputs) void {
        if (self.root) |dir| dir.close();
    }
    fn same(before: ?std.c.Stat, after: ?std.c.Stat) bool {
        if (before == null or after == null) return before == null and after == null;
        return dirs.Directory.sameVersion(before.?, after.?);
    }
    fn verify(self: Inputs, latest: Inputs) !void {
        if (self.root) |dir| {
            const now = latest.root orelse return error.FileChanged;
            if (!tree.sameFile(try tree.stat(dir.root.fd), try tree.stat(now.root.fd))) return error.FileChanged;
        } else if (latest.root != null) return error.FileChanged;
        if (!same(self.models, latest.models) or !same(self.cache, latest.cache)) return error.FileChanged;
    }
    fn definitions(self: Inputs, a: Allocator) !Value {
        const info = self.models orelse return empty;
        const raw = try self.root.?.readVersion(a, file, info);
        const data = try @import("../store/document.zig").object(a, raw);
        if (data.object.count() == 0) return empty;
        const entries = data.object.get("providers") orelse return error.InvalidModelConfig;
        if (data.object.count() != 1 or entries != .object) return error.InvalidModelConfig;
        return entries;
    }
};

fn matches(row: models.Model, filter: Bytes) bool {
    // Search never breaks a tie for an actual request. Keep non-ASCII code points intact.
    var words = std.mem.tokenizeAny(u8, filter, &std.ascii.whitespace);
    while (words.next()) |word| {
        for ([_]Bytes{ @tagName(row.provider), row.id, row.name, @tagName(row.type), row.api }) |label| {
            if (std.ascii.findIgnoreCase(label, word) != null) break;
        } else return false;
    }
    return true;
}

fn printText(a: Allocator, rows: []const models.Model) !void {
    const parts = try a.alloc(Bytes, rows.len + 1);
    parts[0] = "provider\ttype\tid\tapi\tadapter\tcontext\tmax-out\torigin\tname\n";
    for (rows, parts[1..]) |m, *part| {
        const context = if (m.contextWindow) |n| try a.print("{d}", .{n}) else "-";
        const maximum = if (m.maxTokens) |n| try a.print("{d}", .{n}) else "-";
        part.* = try a.print("{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}{s}\t{s}\n", .{ @tagName(m.provider), @tagName(m.type), m.id, m.api, if (m.adapter) "yes" else "no", context, maximum, @tagName(m.origin), if (m.overridden) "+override" else "", m.name });
    }
    try listing.send(1, parts, 5000);
}

fn warn(s: Bytes) void {
    listing.send(2, &.{s}, 200) catch {};
}

pub fn list(a: Allocator, gpa: Allocator, cwd: Bytes, options: *const cli.Options) u8 {
    return run(a, gpa, cwd, options) catch |err| switch (err) {
        error.Aborted => 1,
        error.OutputStalled, error.WriteFailed => blk: {
            // stderr may be the very same full pipe as stdout.
            warn("rho: model list output incomplete\n");
            break :blk 1;
        },
        else => blk: {
            var buf: [192]u8 = undefined;
            warn(std.fmt.bufPrint(&buf, "rho: {s}\n", .{@errorName(err)}) catch "rho: model list failed\n");
            break :blk 1;
        },
    };
}
fn run(a: Allocator, gpa: Allocator, cwd: Bytes, options: *const cli.Options) !u8 {
    const filter = options.list_models.?;
    if (filter.len > 128) return error.InvalidModelFilter;
    if (options.base_url) |url| _ = try http.loopback(a, url);
    const user = try dirs.Location.agent(a, cwd, options.agent_dir);
    const result = try snapshot(a, gpa, cwd, user, options.provider, options.base_url, filter);
    var partial = result.unsupportedProviders != 0 and options.provider == null;
    if (partial) warn("rho: models.json contains unregistered providers\n");
    for (result.providers) |status| if (status.problem) |problem| {
        partial = true;
        warn(try a.print("rho: {s}: {s}\n", .{ @tagName(status.provider), @tagName(problem) }));
    };
    if (options.selected == .json) {
        try wire.checkFrame(gpa, result);
        try listing.send(1, &.{ try wire.encode(a, result), "\n" }, 5000);
    } else try printText(a, result.models);
    return if (partial) 1 else 0;
}

pub const Snapshot = struct { providers: []const models.Status, models: []const models.Model, unsupportedProviders: usize };

/// All rows borrow the supplied arena. No output or account lookup during composition.
pub fn snapshot(a: Allocator, gpa: Allocator, cwd: Bytes, user: ?dirs.Location, constraint: ?models.Provider, base: ?Bytes, filter: Bytes) !Snapshot {
    const inputs = try Inputs.open(a, cwd, user);
    defer inputs.close();
    const config = try inputs.definitions(a);
    if (@hasDecl(@import("root"), "inventoryBoundary")) @import("root").inventoryBoundary();
    const cancel = os.Cancel{};
    const cache: store.Snapshot = if (inputs.cache) |info| blk: {
        var cache_file = try store.Store.init(gpa, user.?);
        defer cache_file.deinit();
        break :blk try cache_file.reader.snapshot(a, inputs.root.?.root, info, &cancel);
    } else .{};
    const now: u64 = @intCast(@max(os.nowMs(.REALTIME), 0));
    var unsupported: usize = 0;
    for (config.object.keys()) |name| {
        if (std.meta.stringToEnum(models.Provider, name) == null) unsupported += 1;
    }
    var statuses: std.ArrayList(models.Status) = .empty;
    var rows: std.ArrayList(models.Model) = .empty;
    for (std.enums.values(models.Provider)) |provider| {
        if (constraint != null and constraint.? != provider) continue;
        try cancel.check();
        const name = @tagName(provider);
        var invalid = false;
        const entry = cache.read(a, name) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => blk: {
                invalid = true;
                break :blk null;
            },
        };
        const source = if (provider == .openai) http.openai_base else base;
        var view = try models.compose(a, provider, entry, config.object.get(name), source, now);
        if (invalid) {
            view.status.cache = .invalid;
            if (view.status.problem == null) view.status.problem = .InvalidModelCache;
        }
        try statuses.append(a, view.status);
        for (view.models) |row| if (matches(row, filter)) try rows.append(a, row);
    }
    if (@hasDecl(@import("root"), "inventoryBoundary")) @import("root").inventoryBoundary();
    const latest = try Inputs.open(a, cwd, user);
    defer latest.close();
    try inputs.verify(latest);
    try cancel.check();
    return .{ .providers = statuses.items, .models = rows.items, .unsupportedProviders = unsupported };
}
