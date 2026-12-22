//! Pure reference selection, not a network route. Pi core/model-resolver.ts (MIT, Earendil Inc.).
const std = @import("std");
const msg = @import("../protocol/message.zig");
const Model = @import("compose.zig").Model;
const Provider = msg.ProviderId;
const Thinking = msg.Thinking;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Query = struct {
    text: Bytes,
    provider: ?Provider = null,
    thinking: ?Thinking = null,
    configured: std.EnumSet(Provider) = .empty,
    inline_key: bool = false,
    // Direct --model routing may already have consumed one prefix.
    qualified: bool = true,

    fn usable(self: Query, provider: Provider) bool {
        return !self.inline_key and self.configured.contains(provider);
    }
};

pub const Choice = struct {
    provider: Provider,
    id: Bytes,
    thinking: ?Thinking,
    custom: bool,
    adapter: bool,

    fn less(_: void, a: Choice, b: Choice) bool {
        return std.mem.lessThan(u8, @tagName(a.provider), @tagName(b.provider));
    }
};
const Suffix = struct { base: Bytes, level: Thinking };
pub fn suffix(text: Bytes) ?Suffix {
    const i = std.mem.findScalarLast(u8, text, ':') orelse return null;
    const level = std.meta.stringToEnum(Thinking, text[i + 1 ..]) orelse return null;
    return .{ .base = text[0..i], .level = level };
}

const Prefix = struct { provider: Provider, rest: Bytes };
fn prefix(q: Query) ?Prefix {
    if (!q.qualified) return null;
    const pair = std.mem.cutScalar(u8, q.text, '/') orelse return null;
    for (std.enums.values(Provider)) |provider| {
        if (q.provider != null and provider != q.provider.?) continue;
        if (std.ascii.eqlIgnoreCase(pair[0], @tagName(provider))) return .{ .provider = provider, .rest = pair[1] };
    }
    return null;
}

/// A unique match doesn't require credentials. On ambiguity return the complete, sorted tie.
/// All strings borrow the catalog or query. Callers must check adapter and route separately.
pub fn resolve(a: Allocator, rows: []const Model, q: Query) ![]const Choice {
    if (!msg.validModel(q.text)) return error.InvalidModel;
    const split = prefix(q);
    const id = if (split) |hint| hint.rest else q.text;
    if (id.len == 0) return error.InvalidModel;
    const tail = suffix(id);
    // Look for literal IDs before peeling a level. Avoid recursive calls on long colon chains.
    var attempt = id;
    var requested = q.thinking;
    while (attempt.len != 0) {
        const text = q.text[0 .. q.text.len - (id.len - attempt.len)];
        if (try exact(a, rows, q, split, text, attempt, requested)) |found| return found;
        const s = suffix(attempt) orelse break;
        if (requested == null) requested = s.level;
        attempt = s.base;
    }
    if (attempt.len == 0) return error.InvalidModel;
    const provider = q.provider orelse if (split) |hint| hint.provider else return error.ModelNotFound;
    const custom = if (q.thinking == null) tail else null;
    return a.dupe(Choice, &.{.{
        .provider = provider,
        .id = if (custom) |s| s.base else id,
        .thinking = if (custom) |s| s.level else q.thinking,
        .custom = true,
        .adapter = true,
    }});
}

fn exact(a: Allocator, rows: []const Model, q: Query, split: ?Prefix, text: Bytes, id: Bytes, level: ?Thinking) !?[]const Choice {
    const count = std.enums.values(Provider).len;
    const Hit = struct { row: ?*const Model = null, priority: u8 = 0, tied: bool = false };
    var found: [count]Hit = @splat(.{});
    var named: ?Provider = null;
    var wrong_kind = false;
    var literal_case = false;
    for (rows) |*row| {
        if (q.provider != null and row.provider != q.provider.?) continue;
        const direct = split != null and row.provider == split.?.provider and std.ascii.eqlIgnoreCase(row.id, id);
        if (!direct and !std.ascii.eqlIgnoreCase(row.id, text)) continue;
        if (row.type != .chat) {
            wrong_kind = true;
            continue;
        }
        const slot = &found[@backingInt(row.provider)];
        const same_case = std.mem.eql(u8, row.id, if (direct) id else text);
        if (split == null and same_case) literal_case = true;
        const priority: u8 = (if (direct) @as(u8, 3) else 1) + @as(u8, @intFromBool(same_case));
        if (priority > slot.priority) {
            slot.* = .{ .priority = priority, .row = row };
        } else if (priority == slot.priority) slot.tied = true;
        if (split != null and row.provider == split.?.provider) named = row.provider;
    }
    var matches: [count]Choice = undefined;
    var n: usize = 0;
    var usable: usize = 0;
    var chosen: usize = 0;
    for (found) |entry| if (entry.row) |row| {
        if (literal_case and entry.priority == 1) continue;
        if (entry.tied) return error.AmbiguousModelCase;
        matches[n] = .{ .provider = row.provider, .id = row.id, .thinking = level, .custom = false, .adapter = row.adapter };
        if (q.usable(row.provider)) {
            if (usable == 0 or named == row.provider) chosen = n;
            usable += 1;
        } else if (named == row.provider and usable == 0) chosen = n;
        n += 1;
    };
    if (n == 0) return if (wrong_kind) error.NotChatModel else null;
    if (n == 1 or usable == 1 or (named != null and (usable == 0 or q.usable(named.?)))) return try a.dupe(Choice, matches[chosen..][0..1]);
    std.mem.sortUnstable(Choice, matches[0..n], {}, Choice.less);
    return try a.dupe(Choice, matches[0..n]);
}

test "provider ties are independent of catalog order and an inline key disables account selection" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var rows = [_]Model{
        .{ .provider = .openai, .id = "a/b", .type = .chat, .api = "test", .name = "one" },
        .{ .provider = .local, .id = "a/b", .type = .chat, .api = "test", .name = "two" },
    };
    for (0..2) |_| {
        var query = Query{ .text = "a/b:high", .configured = .initOne(.openai) };
        const one = try resolve(a, &rows, query);
        try t.expect(one.len == 1 and one[0].provider == .openai and one[0].thinking == .high);
        query.inline_key = true;
        const both = try resolve(a, &rows, query);
        try t.expect(both.len == 2 and both[0].provider == .local and both[1].provider == .openai);
        std.mem.reverse(Model, &rows);
    }
    try t.expectError(error.ModelNotFound, resolve(a, &rows, .{ .text = "missing/custom" }));
    const custom = try resolve(a, &rows, .{ .provider = .local, .text = "local/custom:low", .thinking = .off });
    try t.expect(custom[0].custom and custom[0].thinking == .off);
    try t.expectEqualStrings("custom:low", custom[0].id);
}
