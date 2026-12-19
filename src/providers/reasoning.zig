//! Chat Completions replay metadata, not user-visible text or tool parameters.
// Pi packages/ai/src/api/openai-completions-reasoning.ts. Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}
const Kind = enum {
    @"reasoning.text",
    @"reasoning.summary",
    @"reasoning.encrypted",
    fn key(self: Kind) Bytes {
        return switch (self) {
            .@"reasoning.text" => "text",
            .@"reasoning.summary" => "summary",
            .@"reasoning.encrypted" => "data",
        };
    }
};

fn kind(value: Value, stream: bool) ?Kind {
    const tag = (wire.str(value, "type") catch return null) orelse return null;
    const which = std.meta.stringToEnum(Kind, tag) orelse return null;
    _ = wire.str(value, "id") catch return null;
    if (wire.field(value, "format")) |field| if (field != .string) return null;
    if (wire.field(value, "index")) |index| switch (index) {
        .integer => |i| if (i < 0) return null,
        .number_string => |text| _ = std.fmt.parseInt(u64, text, 10) catch return null,
        else => return null,
    };
    const signature = wire.str(value, "signature") catch return null;
    if ((wire.str(value, which.key()) catch return null) == null) {
        if (!stream or which != .@"reasoning.text" or (signature orelse return null).len == 0) return null;
    }
    return which;
}

pub fn valid(value: Value) bool {
    if (value != .array or value.array.items.len == 0) return false;
    for (value.array.items) |item| if (kind(item, false) == null) return false;
    return true;
}

pub const Legacy = struct { key: Bytes, raw: Bytes };
pub fn parsed(a: Allocator, raw: Bytes) !?Value {
    wire.validate(a, raw, limits.max.frame) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.LimitExceeded => return error.ReasoningSignatureTooLarge,
        else => return null,
    };
    return std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false }) catch |err| {
        if (err == error.OutOfMemory) return err;
        return null;
    };
}

pub fn encryptedKey(a: Allocator, v: Value) !?Bytes {
    if (kind(v, false) != .@"reasoning.encrypted") return null;
    const id = try wire.str(v, "id") orelse return null;
    const data = (try wire.str(v, "data")).?;
    if (id.len == 0 or data.len == 0) return null;
    // The temporary tree has already passed wire.validate's depth check.
    order(v);
    return try wire.encode(a, v);
}

fn order(v: Value) void {
    if (v == .array) for (v.array.items) |item| order(item);
    if (v != .object) return;
    const Order = struct {
        keys: []const Bytes,
        pub fn lessThan(self: @This(), x: usize, y: usize) bool {
            return std.mem.lessThan(u8, self.keys[x], self.keys[y]);
        }
    };
    var fields = v.object;
    fields.sortUnstable(Order{ .keys = fields.keys() });
    for (fields.values()) |field| order(field);
}

pub fn legacy(a: Allocator, input: Bytes) !?Legacy {
    const raw = std.mem.trim(u8, input, " \t\r\n");
    if (raw.len == 0 or raw[0] != '{') return null;
    const v = try parsed(a, raw) orelse return null;
    return .{ .key = try encryptedKey(a, v) orelse return null, .raw = raw };
}

/// Extend one adjacent detail at a time. New metadata is owned by the turn, never the SSE packet.
pub const Stream = struct {
    items: std.ArrayList(Value) = .empty,
    text: std.ArrayList(u8) = .empty,
    bytes: usize = 0,
    last: ?Kind = null,
    index: ?u64 = null,

    fn compatible(self: *const Stream, delta: Value) !bool {
        const prior = self.items.getLast();
        for ([_]Bytes{ "id", "format", "signature" }) |key| {
            const left = try wire.str(prior, key) orelse continue;
            const right = try wire.str(delta, key) orelse continue;
            if (left.len != 0 and right.len != 0 and !eq(left, right)) return false;
        }
        return true;
    }

    pub fn add(self: *Stream, a: Allocator, scratch: Allocator, delta: Value) !void {
        const which = kind(delta, true) orelse return;
        const index = try wire.number(delta, "index");
        const merge = self.last == which and which != .@"reasoning.encrypted" and (self.index == null or index == null or self.index == index) and try self.compatible(delta);
        const key = which.key();
        const body = try wire.str(delta, key) orelse "";
        if (merge) {
            const previous = &self.items.items[self.items.items.len - 1];
            inline for (.{ "id", "format", "signature" }) |field| {
                const present = try wire.str(previous.*, field);
                const update = try wire.str(delta, field);
                if ((present == null or present.?.len == 0) and update != null and update.?.len != 0) {
                    try limits.check(self.bytes, update.?.len, limits.max.frame);
                    self.bytes += update.?.len;
                    try previous.object.put(a, field, .{ .string = try a.dupe(u8, update.?) });
                }
            }
            if (self.index == null and index != null) {
                self.index = index;
                try previous.object.put(a, "index", .{ .integer = @intCast(index.?) });
            }
            try limits.check(self.bytes, body.len, limits.max.frame);
            self.bytes += body.len;
            const dest = previous.object.getPtr(key).?;
            if (self.text.items.len == 0) try self.text.appendSlice(a, dest.string);
            try self.text.appendSlice(a, body);
            dest.* = .{ .string = self.text.items };
        } else {
            try limits.check(self.items.items.len, 1, limits.max.blocks);
            const raw = try wire.encode(scratch, delta);
            try limits.check(self.bytes, raw.len, limits.max.frame);
            self.bytes += raw.len;
            var value = try wire.parse(a, try a.dupe(u8, raw));
            if ((try wire.str(value, key)) == null) try value.object.put(a, key, .{ .string = "" });
            try self.items.append(a, value);
            self.text = .empty;
            self.last = which;
            self.index = index;
        }
    }
    pub fn signature(self: *const Stream, a: Allocator) !Bytes {
        const raw = try wire.encode(a, self.items.items);
        try wire.validate(a, raw, limits.max.frame);
        return raw;
    }
};
