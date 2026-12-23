//! Visibility is a property of the list, never of the journal or its selected leaf.
const std = @import("std");
const records = @import("../store/records.zig");
const Journal = @import("../store/journal.zig").Journal;
const Terminal = @import("../platform/tty.zig").Terminal;
const wire = @import("../protocol/wire.zig");
const Bytes = []const u8;

fn visible(nodes: []const records.Node, start: ?usize, all: bool) ?usize {
    var cursor = start;
    while (cursor) |i| {
        if (all or nodes[i].kind != .context_edit) break;
        cursor = nodes[i].parent;
    }
    return cursor;
}

fn label(a: std.mem.Allocator, node: records.Node, source: records.Source) !Bytes {
    if (node.kind != .context_edit) return if (node.role) |role| @tagName(role) else @tagName(node.kind);
    const value = try node.read(a, source);
    const target = try records.string(value, "targetId");
    const replacement = wire.field(value, "replacement") orelse return error.InvalidContextEdit;
    return a.print("[context {s}: {s}]", .{ if (replacement == .null) @as(Bytes, "omit") else "replace", target });
}

pub fn draw(term: *Terminal, j: *const Journal, all: bool) !void {
    const nodes = j.index.nodes.items;
    const selected = visible(nodes, j.index.leaf(), all);
    var start = nodes.len;
    var count: usize = 0;
    while (start > 0 and count < 48) {
        start -= 1;
        if (all or nodes[start].kind != .context_edit) count += 1;
    }
    try term.write("Recent entries (* = current). /tree ID selects; user text returns as a draft.\r\n");
    for (nodes[start..], start..) |node, i| {
        if (!all and node.kind == .context_edit) continue;
        var row = std.heap.ArenaAllocator.init(j.gpa);
        defer row.deinit();
        const kind = try label(row.allocator(), node, j.source());
        try term.write(if (i == selected) "* " else "  ");
        try term.display(node.id, false);
        try term.write("  ");
        try term.display(kind, false);
        if (visible(nodes, node.parent, all)) |p| {
            try term.write("  <- ");
            try term.display(nodes[p].id, false);
        }
        try term.write("\r\n");
    }
}

test "a hidden edit points to the nearest visible ancestor and all mode never prints replacement content" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const omit = "{\"targetId\":\"a\",\"replacement\":null}";
    const replace = "{\"targetId\":\"a\",\"replacement\":{\"content\":\"secret\"}}";
    const nodes = [_]records.Node{
        .{ .id = "a", .parent = null, .kind = .message, .offset = 0, .len = 0, .line = 1 },
        .{ .id = "b", .parent = 0, .kind = .context_edit, .offset = 0, .len = omit.len, .line = 2 },
        .{ .id = "c", .parent = 1, .kind = .context_edit, .offset = omit.len, .len = replace.len, .line = 3 },
    };
    const source: records.Source = .{ .staged = omit ++ replace };
    try t.expectEqual(@as(?usize, 0), visible(&nodes, 2, false));
    try t.expectEqual(@as(?usize, 2), visible(&nodes, 2, true));
    try t.expectEqualStrings("[context omit: a]", try label(pool.allocator(), nodes[1], source));
    try t.expectEqualStrings("[context replace: a]", try label(pool.allocator(), nodes[2], source));
}
