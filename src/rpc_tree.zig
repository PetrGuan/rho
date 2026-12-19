//! Pi SessionManager.getTree(): raw entries, resolved labels and timestamp-ordered siblings.
// Copyright (c) 2026 Earendil Inc. (MIT).
const std = @import("std");
const os = @import("platform.zig");
const wire = @import("protocol/wire.zig");
const views = @import("rpc_views.zig");
const Output = @import("modes.zig").Output;
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Item = struct {
    entry: Bytes,
    parent: ?usize,
    first: ?usize = null,
    next: ?usize = null,
    time: i64 = std.math.maxInt(i64),
    label: ?Bytes = null,
    stamp: ?Bytes = null,

    fn before(items: []const Item, l: usize, r: usize) bool {
        const x = items[l];
        const y = items[r];
        if (x.parent != y.parent) return (x.parent orelse items.len) < (y.parent orelse items.len);
        if (x.parent != null and x.time != y.time) return x.time < y.time;
        return l < r;
    }
};

const Tree = struct {
    items: []const Item,
    first: ?usize = null,

    // A normal long conversation can have thousands of levels. Walk the
    // parent links rather than consuming call stack or nesting the JSON encoder.
    pub fn jsonStringify(self: Tree, w: *std.json.Stringify) !void {
        try w.beginWriteRaw();
        const writer = w.writer;
        try writer.writeByte('[');
        var cursor = self.first;
        while (cursor) |i| {
            const item = self.items[i];
            try writer.writeAll("{\"entry\":");
            var parts = std.mem.tokenizeAny(u8, item.entry, "\r\n");
            while (parts.next()) |s| try writer.writeAll(s);
            if (item.label) |value| {
                try writer.writeAll(",\"label\":");
                try writer.writeAll(value);
                if (item.stamp) |stamp| {
                    try writer.writeAll(",\"labelTimestamp\":");
                    try writer.writeAll(stamp);
                }
            }
            try writer.writeAll(",\"children\":[");
            if (item.first != null) {
                cursor = item.first;
                continue;
            }
            while (cursor) |at| {
                try writer.writeAll("]}");
                if (self.items[at].next) |next| {
                    try writer.writeByte(',');
                    cursor = next;
                    break;
                }
                cursor = self.items[at].parent;
            }
        }
        try writer.writeByte(']');
        w.endWriteRaw();
    }
};

pub const Result = struct { tree: Tree, leafId: std.json.Value };

/// Idle owner only: raw rows and the offset index must describe the same snapshot.
pub fn build(a: Allocator, out: *Output) !Result {
    const s = out.session;
    const snapshot = try views.entries(a, out, null);
    const items = try a.alloc(Item, snapshot.entries.len);
    const order = try a.alloc(usize, items.len);
    for (snapshot.entries, 0..) |row, i| {
        order[i] = i;
        const parent = if (s.journal) |j| j.index.nodes.items[i].parent else if (i == 0) null else i - 1;
        items[i] = .{ .entry = row.bytes, .parent = parent };
    }
    if (s.journal) |j| {
        for (j.index.nodes.items, items) |node, *item| {
            var pool = std.heap.ArenaAllocator.init(s.gpa);
            defer pool.deinit();
            const row = try wire.parseLimited(pool.allocator(), item.entry, limits.max.record);
            const stamp = wire.str(row, "timestamp") catch null;
            if (stamp) |text| item.time = os.parseTimestamp(text) catch std.math.maxInt(i64);
            if (node.kind != .label) continue;
            const target = try wire.str(row, "targetId") orelse return error.InvalidLabel;
            const pos = j.index.ids.get(target) orelse continue;
            const label = try wire.str(row, "label") orelse "";
            items[pos].label = if (label.len == 0) null else try wire.encode(a, label);
            items[pos].stamp = if (label.len != 0 and stamp != null) try wire.encode(a, stamp.?) else null;
        }
        std.mem.sortUnstable(usize, order, @as([]const Item, items), Item.before);
    }
    var roots: ?usize = null;
    var reverse = std.mem.reverseIterator(order);
    while (reverse.next()) |i| {
        const head = if (items[i].parent) |p| &items[p].first else &roots;
        items[i].next = head.*;
        head.* = i;
    }
    return .{ .tree = .{ .items = items, .first = roots }, .leafId = snapshot.leafId };
}
