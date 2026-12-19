//! Line windows around sorted edits. Pi core/tools/edit-diff.ts (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Change = struct {
    start: usize,
    end: usize,
    text: Bytes,

    pub fn less(_: void, x: Change, y: Change) bool {
        return x.start < y.start;
    }
};

pub const Details = struct { diff: Bytes, patch: Bytes, firstChangedLine: usize };
const Span = struct { start: usize, end: usize };
const Block = struct { old: Span, new: Span };

fn next(s: Bytes, i: usize) usize {
    return if (std.mem.findScalarPos(u8, s, i, '\n')) |p| p + 1 else s.len;
}

fn previous(s: Bytes, i: usize) usize {
    const stop = if (i > 0 and s[i - 1] == '\n') i - 1 else i;
    return if (std.mem.findScalarLast(u8, s[0..stop], '\n')) |p| p + 1 else 0;
}

fn lines(s: Bytes) usize {
    return std.mem.countScalar(u8, s, '\n') + @as(usize, @intFromBool(s.len > 0 and s[s.len - 1] != '\n'));
}

/// Expand to shared line boundaries, then trim equal context.
/// shortcut: interior equal lines may be shown as replaced; split further if a client needs jsdiff alignment.
fn blocks(a: Allocator, old: Bytes, new: Bytes, changes: []const Change) ![]Block {
    const list = try a.alloc(Block, changes.len);
    var count: usize = 0;
    var i: usize = 0;
    var x: usize = 0;
    var y: usize = 0;
    while (i < changes.len) {
        var start = if (std.mem.findScalarLast(u8, old[0..changes[i].start], '\n')) |p| p + 1 else 0;
        var dest = y + (start - x);
        var end = next(old, changes[i].end);
        while (i < changes.len and changes[i].start < end) : (i += 1) {
            const change = changes[i];
            y += change.start - x + change.text.len;
            x = change.end;
            if (x >= end) end = next(old, x);
        }
        y += end - x;
        x = end;
        var dest_end = y;
        while (start < end and dest < dest_end) {
            const p = next(old, start);
            const q = next(new, dest);
            if (!std.mem.eql(u8, old[start..p], new[dest..q])) break;
            start = p;
            dest = q;
        }
        while (start < end and dest < dest_end) {
            const p = previous(old, end);
            const q = previous(new, dest_end);
            if (!std.mem.eql(u8, old[p..end], new[q..dest_end])) break;
            end = p;
            dest_end = q;
        }
        if (start == end and dest == dest_end) continue;
        if (count > 0 and list[count - 1].old.end == start) {
            list[count - 1].old.end = end;
            list[count - 1].new.end = dest_end;
            continue;
        }
        list[count] = .{ .old = .{ .start = start, .end = end }, .new = .{ .start = dest, .end = dest_end } };
        count += 1;
    }
    return list[0..count];
}

fn context(old: Bytes, block: Block) Span {
    var span = block.old;
    for (0..4) |_| {
        span.start = previous(old, span.start);
        span.end = next(old, span.end);
    }
    return span;
}

const Output = struct {
    const spaces: [20]u8 = @splat(' ');
    a: Allocator,
    width: usize,
    display: std.ArrayList(u8) = .empty,
    patch: std.ArrayList(u8) = .empty,
    old_line: usize = 1,
    new_line: usize = 1,

    fn add(self: *Output, dst: *std.ArrayList(u8), s: Bytes) !void {
        if (s.len > limits.max.diff - dst.items.len) return error.DiffTooLarge;
        try dst.appendSlice(self.a, s);
    }

    fn skip(self: *Output) !void {
        try self.add(&self.display, spaces[0 .. self.width + 1]);
        try self.add(&self.display, " ...\n");
    }

    fn emit(self: *Output, tag: u8, text: Bytes) !void {
        var i: usize = 0;
        while (i < text.len) {
            const end = next(text, i);
            const line = text[i..end];
            const number = if (tag == '+') self.new_line else self.old_line;
            var buf: [20]u8 = undefined;
            const digits = try std.fmt.bufPrint(&buf, "{d} ", .{number});
            try self.add(&self.display, &.{tag});
            try self.add(&self.display, spaces[0 .. self.width + 1 - digits.len]);
            try self.add(&self.display, digits);
            try self.add(&self.display, line);
            try self.add(&self.patch, &.{tag});
            try self.add(&self.patch, line);
            if (line[line.len - 1] != '\n') {
                try self.add(&self.display, "\n");
                try self.add(&self.patch, "\n\\ No newline at end of file\n");
            }
            if (tag != '+') self.old_line += 1;
            if (tag != '-') self.new_line += 1;
            i = end;
        }
    }
};

pub fn generate(a: Allocator, path: Bytes, old: Bytes, new: Bytes, changes: []const Change) !Details {
    if (std.mem.findAny(u8, path, "\r\n\t") != null) return error.BadPatchPath;
    const changed = try blocks(a, old, new, changes);
    if (changed.len == 0) return error.NoChange;
    var buf: [96]u8 = undefined;
    const max_line = 1 + @max(std.mem.countScalar(u8, old, '\n'), std.mem.countScalar(u8, new, '\n'));
    var out: Output = .{ .a = a, .width = (try std.fmt.bufPrint(&buf, "{d}", .{max_line})).len };
    try out.add(&out.patch, try std.fmt.allocPrint(a, "--- {s}\n+++ {s}\n", .{ path, path }));
    var pos: usize = 0;
    var i: usize = 0;
    while (i < changed.len) {
        var h = changed[i];
        h.old = context(old, h);
        var end = i + 1;
        while (end < changed.len) : (end += 1) {
            const b = context(old, changed[end]);
            if (b.start > h.old.end) break;
            h.old.end = b.end;
        }
        h.new.start -= changed[i].old.start - h.old.start;
        h.new.end = changed[end - 1].new.end + (h.old.end - changed[end - 1].old.end);
        if (pos < h.old.start) {
            try out.skip();
            const skipped = lines(old[pos..h.old.start]);
            out.old_line += skipped;
            out.new_line += skipped;
        }
        const removed = lines(old[h.old.start..h.old.end]);
        const added = lines(new[h.new.start..h.new.end]);
        try out.add(&out.patch, try std.fmt.bufPrint(&buf, "@@ -{d},{d} +{d},{d} @@\n", .{
            out.old_line - @as(usize, @intFromBool(removed == 0)), removed,
            out.new_line - @as(usize, @intFromBool(added == 0)),   added,
        }));
        pos = h.old.start;
        while (i < end) : (i += 1) {
            const b = changed[i];
            try out.emit(' ', old[pos..b.old.start]);
            try out.emit('-', old[b.old.start..b.old.end]);
            try out.emit('+', new[b.new.start..b.new.end]);
            pos = b.old.end;
        }
        try out.emit(' ', old[pos..h.old.end]);
        pos = h.old.end;
    }
    if (pos < old.len) try out.skip();
    return .{ .diff = out.display.items[0 .. out.display.items.len - 1], .patch = out.patch.items, .firstChangedLine = lines(old[0..changed[0].old.start]) + 1 };
}
