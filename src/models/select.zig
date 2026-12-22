//! An explicit scope may select a local model, never a provider or a paid default.
const std = @import("std");
const cli = @import("../cli.zig");
const dirs = @import("../store/directory.zig");
const listing = @import("../platform/listing.zig");
const inventory = @import("inventory.zig");
const resolve = @import("resolve.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn pick(a: Allocator, catalog: inventory.Snapshot, query: resolve.Query) !?resolve.Choice {
    const matches = try resolve.resolve(a, catalog.models, query);
    if (matches.len > 1) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "rho: ambiguous model; use --provider or choose one of: ");
        for (matches, 0..) |match, i| {
            if (i != 0) try out.appendSlice(a, ", ");
            try out.print(a, "{s}/{s}", .{ @tagName(match.provider), match.id });
        }
        try out.append(a, '\n');
        try listing.send(2, &.{out.items}, 200);
        return null;
    }
    return matches[0];
}

/// Keep the literal --model path independent of external metadata unless syntax requires a lookup.
/// Returns false only after reporting an ambiguity with the verified catalog's candidates.
pub fn apply(owned: Allocator, gpa: Allocator, cwd: Bytes, user: ?dirs.Location, launch: *const cli.Options, options: *cli.Options) !bool {
    if (launch.session) |choice| if (choice == .list or choice == .import) return true;
    if (launch.scope == null and (launch.model == null or resolve.suffix(launch.model.?) == null)) return true;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = options.provider.?;
    const catalog = try inventory.snapshot(a, gpa, cwd, user, launch.provider, options.base_url, "");
    for (catalog.providers) |status| if (status.problem != null) return error.InvalidSelectionCatalog;
    var first: ?resolve.Choice = null;
    if (launch.scope) |patterns| {
        var entries = std.mem.splitScalar(u8, patterns, ',');
        var count: usize = 0;
        while (entries.next()) |entry| {
            const text = std.mem.trim(u8, entry, &std.ascii.whitespace);
            if (text.len == 0) continue;
            count += 1;
            if (count > 32) return error.InvalidModelScope;
            const row = try pick(a, catalog, .{ .text = text, .provider = launch.provider }) orelse return false;
            if (row.custom) return error.ModelNotFound;
            if (row.provider != provider) return error.ModelProviderRequired;
            if (!row.adapter) return error.UnsupportedModelAdapter;
            if (first == null) first = row;
        }
        if (first == null) return error.InvalidModelScope;
    }
    if (launch.model) |text| {
        const row = try pick(a, catalog, .{ .text = text, .provider = provider, .thinking = if (launch.explicit_thinking) launch.thinking else null, .qualified = launch.explicit_provider }) orelse return false;
        if (!row.adapter) return error.UnsupportedModelAdapter;
        if (row.custom) try listing.send(2, &.{"rho: model not listed for the selected provider; using custom model id\n"}, 200);
        options.model = try owned.dupe(u8, row.id);
        if (row.thinking) |level| {
            options.thinking = level;
            options.explicit_thinking = true;
        }
    } else if (provider == .local) {
        const row = first.?;
        options.model = try owned.dupe(u8, row.id);
        if (!launch.explicit_thinking) options.thinking = row.thinking orelse options.thinking;
    } else if (options.model == null) return error.ModelProviderRequired;
    return true;
}
