//! An explicit scope may select a local model, never a provider or a paid default.
const std = @import("std");
const cli = @import("../cli.zig");
const dirs = @import("../store/directory.zig");
const listing = @import("../platform/listing.zig");
const inventory = @import("inventory.zig");
const resolve = @import("resolve.zig");
const scope = @import("scope.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

fn pick(a: Allocator, catalog: inventory.Snapshot, query: resolve.Query) !resolve.Choice {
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
        return error.AmbiguousModelReported;
    }
    return matches[0];
}

/// Keep the literal --model path independent of external metadata unless syntax requires a lookup.
pub fn apply(owned: Allocator, gpa: Allocator, cwd: Bytes, user: ?dirs.Location, launch: *const cli.Options, options: *cli.Options) !void {
    if (launch.session) |choice| if (choice == .list or choice == .import) return;
    if (launch.scope == null and (launch.model == null or resolve.suffix(launch.model.?) == null)) return;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = options.provider.?;
    const catalog = try inventory.snapshot(a, gpa, cwd, user, launch.provider, options.base_url, "");
    for (catalog.providers) |status| if (status.problem != null) return error.InvalidSelectionCatalog;
    var list: scope.List = .{};
    if (launch.scope) |patterns| {
        var entries = std.mem.splitScalar(u8, patterns, ',');
        var count: usize = 0;
        while (entries.next()) |entry| {
            const text = std.mem.trim(u8, entry, &std.ascii.whitespace);
            if (text.len == 0) continue;
            count += 1;
            if (count > 32) return error.InvalidModelScope;
            // Literal bracketed IDs must go through the same cross-provider tie check as any ID.
            const exact = pick(a, catalog, .{ .text = text, .provider = launch.provider }) catch |err| switch (err) {
                error.ModelNotFound => null,
                else => return err,
            };
            if (exact == null or exact.?.custom) {
                if (!scope.isPattern(text)) return error.ModelNotFound;
                if (provider != .local) return error.LocalScopeRequired;
                try list.expand(a, catalog.models, text, options.thinking, launch.explicit_thinking);
                continue;
            }
            const row = exact.?;
            if (row.provider != provider) return error.ModelProviderRequired;
            if (!row.adapter) return error.UnsupportedModelAdapter;
            try list.add(a, row.id, if (launch.explicit_thinking) launch.thinking else row.thinking orelse options.thinking);
        }
        if (list.members.items.len == 0) return error.InvalidModelScope;
        if (provider == .local) {
            for (list.members.items) |*member| for (catalog.models) |model| {
                if (model.type != .chat or model.provider != .local or !std.mem.eql(u8, model.id, member.id)) continue;
                member.images = std.mem.findScalar(@TypeOf(model.input[0]), model.input, .image) != null;
                if (model.inputLimits) |profile| member.resize = profile.images.resize;
                break;
            };
            options.scoped_models = try list.own(owned);
        }
    }
    if (launch.model) |text| {
        const row = try pick(a, catalog, .{ .text = text, .provider = provider, .thinking = if (launch.explicit_thinking) launch.thinking else null, .qualified = launch.explicit_provider });
        if (!row.adapter) return error.UnsupportedModelAdapter;
        if (row.custom) try listing.send(2, &.{"rho: model not listed for the selected provider; using custom model id\n"}, 200);
        options.model = try owned.dupe(u8, row.id);
        if (row.thinking) |level| {
            options.thinking = level;
            options.explicit_thinking = true;
        }
    } else if (provider == .local) {
        const row = list.members.items[0];
        options.model = try owned.dupe(u8, row.id);
        options.thinking = row.thinking;
    } else if (options.model == null) return error.ModelProviderRequired;
}
