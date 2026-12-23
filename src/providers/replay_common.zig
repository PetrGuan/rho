//! Request-only helpers shared by the native provider codecs.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Blocks = std.ArrayList(wire.Raw);
pub const Strict = struct { name: Bytes, policy: enum { prefer, require } };

pub fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}
pub fn nonblank(value: Bytes) !bool {
    var it = (try std.unicode.Utf8View.init(value)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp != 0x85 and !@import("../cli.zig").whitespace(cp)) return true;
    }
    return false;
}
pub fn raw(a: Allocator, value: anytype) !wire.Raw {
    if (try wire.encodedSize(value) > limits.max.record) return error.LimitExceeded;
    return .{ .bytes = try wire.encode(a, value) };
}
pub fn object(a: Allocator, value: wire.Raw) !wire.Raw {
    if (try wire.parse(a, value.bytes) != .object) return error.InvalidToolObject;
    return value;
}
pub fn mapId(a: Allocator, id: Bytes) !Bytes {
    if (id.len == 0) return error.InvalidToolId;
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    var it = (try std.unicode.Utf8View.init(id)).iterator();
    while (it.nextCodepoint()) |ch| {
        if (n == buf.len) break;
        buf[n] = if (ch < 128 and (std.ascii.isAlphanumeric(@intCast(ch)) or ch == '-' or ch == '_')) @intCast(ch) else '_';
        n += 1;
    }
    return a.dupe(u8, buf[0..n]);
}
pub fn strictLimit(message: Bytes) bool {
    for ([_]Bytes{ "The compiled grammar is too large", "Too many strict tools (", "Schemas contains too many parameters with union types (" }) |phrase| {
        if (std.mem.find(u8, message, phrase) != null) return true;
    }
    return false;
}
pub fn projected(a: Allocator, opts: anytype, m: msg.Message, budget: *usize) ![]const msg.Block {
    if (opts.images != .enabled) return @import("chat_context.zig").blocks(a, .{ .id = opts.model, .images = opts.images }, m);
    return @import("../attachments.zig").project(a, m.content, opts.resize, budget);
}

pub const Batch = struct {
    pub const Call = struct { source: Bytes, id: Bytes, name: Bytes, position: usize, answered: bool = false };
    calls: std.ArrayList(Call) = .empty,
    truncated: std.ArrayList(Bytes) = .empty,
    remaining: usize = 0,

    pub fn add(self: *Batch, a: Allocator, call: msg.Call) !Bytes {
        return self.addMapped(a, call, try mapId(a, call.id));
    }
    pub fn addMapped(self: *Batch, a: Allocator, call: msg.Call, id: Bytes) !Bytes {
        for (self.calls.items) |prior| if (eq(prior.id, id)) return error.ToolIdCollision;
        try limits.check(self.calls.items.len, 1, limits.max.blocks);
        try self.calls.append(a, .{ .source = call.id, .id = id, .name = call.name, .position = self.calls.items.len });
        self.remaining += 1;
        return id;
    }
    pub fn skip(self: *Batch, a: Allocator, id: Bytes) !void {
        try limits.check(self.truncated.items.len, 1, limits.max.blocks);
        try self.truncated.append(a, id);
    }
    pub fn answer(self: *Batch, m: msg.Message) !?Call {
        for (self.truncated.items, 0..) |id, i| if (eq(m.toolCallId orelse "", id)) {
            _ = self.truncated.swapRemove(i);
            return null;
        };
        for (self.calls.items) |*call| {
            if (!eq(m.toolCallId orelse "", call.source)) continue;
            if (call.answered) return error.DuplicateToolResult;
            if (m.toolName) |name| if (!eq(name, call.name)) return error.ToolIdentityChanged;
            call.answered = true;
            self.remaining -= 1;
            return call.*;
        }
        return error.OrphanToolResult;
    }
    pub fn boundary(self: *Batch) !void {
        if (self.remaining != 0) return error.MissingToolResult;
        self.calls.clearRetainingCapacity();
        self.truncated.clearRetainingCapacity();
    }
};
