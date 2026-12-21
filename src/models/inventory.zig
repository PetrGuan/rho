//! Offline metadata only. Never construct a provider, inspect credentials or load project data.
const std = @import("std");
const os = @import("../platform.zig");
const dirs = @import("../store/directory.zig");
const wire = @import("../protocol/wire.zig");
const cli = @import("../cli.zig");
const http = @import("../providers/http.zig");
const Store = @import("store.zig").Store;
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
        return .{ .root = dir, .models = try tree.lookup(dir.root.fd, file), .cache = try tree.lookup(dir.root.fd, @import("store.zig").filename) };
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
    var words = std.mem.tokenizeAny(u8, filter, " \t\n\r");
    while (words.next()) |word| {
        for ([_]Bytes{ @tagName(row.provider), row.id, row.name, @tagName(row.type), row.api }) |label| {
            if (std.ascii.findIgnoreCase(label, word) != null) break;
        } else return false;
    }
    return true;
}

fn printText(a: Allocator, rows: []const models.Model) !void {
    try os.write(1, "provider\ttype\tid\tapi\tadapter\tcontext\tmax-out\torigin\tname\n");
    for (rows) |m| {
        const context = if (m.contextWindow) |n| try a.print("{d}", .{n}) else "-";
        const maximum = if (m.maxTokens) |n| try a.print("{d}", .{n}) else "-";
        try os.write(1, try a.print("{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}{s}\t{s}\n", .{ @tagName(m.provider), @tagName(m.type), m.id, m.api, if (m.adapter) "yes" else "no", context, maximum, @tagName(m.origin), if (m.overridden) "+override" else "", m.name }));
    }
}

pub fn list(a: Allocator, gpa: Allocator, cwd: Bytes, options: *const cli.Options) !u8 {
    const filter = options.list_models.?;
    if (filter.len > 128) return error.InvalidModelFilter;
    if (options.base_url) |url| _ = try http.loopback(a, url);
    const user = try dirs.Location.agent(a, cwd, options.agent_dir);
    const inputs = try Inputs.open(a, cwd, user);
    defer inputs.close();
    const config = try inputs.definitions(a);
    var store = if (inputs.cache != null) try Store.init(gpa, user.?) else null;
    defer if (store) |*s| s.deinit();
    const cancel = os.Cancel{};
    const now: u64 = @intCast(@max(os.nowMs(.REALTIME), 0));
    var unsupported: usize = 0;
    if (options.provider == null) for (config.object.keys()) |name| {
        if (std.meta.stringToEnum(models.Provider, name) == null) unsupported += 1;
    };
    if (unsupported != 0) try os.write(2, "rho: models.json contains unregistered providers\n");
    var partial = unsupported != 0;
    var statuses: std.ArrayList(models.Status) = .empty;
    var rows: std.ArrayList(models.Model) = .empty;
    for (std.enums.values(models.Provider)) |provider| {
        if (options.provider != null and options.provider.? != provider) continue;
        try cancel.check();
        const name = @tagName(provider);
        var invalid = false;
        const entry = if (store) |*s| s.read(a, name, &cancel) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory => return err,
            else => blk: {
                invalid = true;
                break :blk null;
            },
        } else null;
        const source = if (provider == .openai) http.openai_base else options.base_url;
        var view = try models.compose(a, provider, entry, config.object.get(name), source, now);
        if (invalid) {
            view.status.cache = .invalid;
            if (view.status.problem == null) view.status.problem = .InvalidModelCache;
        }
        if (view.status.problem) |problem| {
            partial = true;
            try os.write(2, try a.print("rho: {s}: {s}\n", .{ name, @tagName(problem) }));
        }
        try statuses.append(a, view.status);
        for (view.models) |row| if (matches(row, filter)) try rows.append(a, row);
    }
    const latest = try Inputs.open(a, cwd, user);
    defer latest.close();
    try inputs.verify(latest);
    try cancel.check();
    if (options.selected == .json) {
        const result = .{ .providers = statuses.items, .models = rows.items, .unsupportedProviders = unsupported };
        try wire.checkFrame(gpa, result);
        try os.write(1, try wire.encode(a, result));
        try os.write(1, "\n");
    } else try printText(a, rows.items);
    return if (partial) 1 else 0;
}
