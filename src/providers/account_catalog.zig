//! Account-scoped metadata for native hosts. It grants no CLI endpoint or credential.
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub const Rates = struct {
    input: f64 = 0,
    output: f64 = 0,
    cacheRead: f64 = 0,
    cacheWrite: f64 = 0,
};
pub const Tier = struct { inputTokensAbove: u64, rates: Rates };
pub const Model = struct {
    id: Bytes,
    type: @import("../models/compose.zig").Kind = .chat,
    api: Bytes,
    image_input: bool = false,
    image_with_text: bool = false,
    contextWindow: u64 = 0,
    maxTokens: u64 = 0,
    cost: Rates = .{},
    tiers: []const Tier = &.{},
};

pub fn rows(a: Allocator, data: Bytes) ![]const Value {
    const value = wire.field(try wire.parse(a, data), "data") orelse return error.InvalidAccountCatalog;
    if (value != .array) return error.InvalidAccountCatalog;
    try limits.check(0, value.array.items.len, 4096);
    return value.array.items;
}
pub fn id(row: Value) ?Bytes {
    const key = (wire.str(row, "id") catch null) orelse return null;
    return if (msg.validModel(key)) key else null;
}
pub fn baseUrl(url: Bytes) !Bytes {
    const base = std.mem.trimEnd(u8, url, "/");
    const uri = std.Uri.parse(base) catch return error.InvalidAccountEndpoint;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.host == null or uri.user != null or uri.password != null or
        uri.query != null or uri.fragment != null or std.mem.findScalar(u8, base, '\\') != null) return error.InvalidAccountEndpoint;
    for (base) |ch| if (ch <= 32 or ch == 127) return error.InvalidAccountEndpoint;
    return base;
}
