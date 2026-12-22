//! Visual row starts, indexed by UTF-8 offset. One bit per byte even for all-newline input.
// Pi tui/src/components/editor.ts:wordWrapLine, moveToVisualLine (MIT, Earendil Inc.).
const std = @import("std");
const Cells = @import("../platform/cells.zig").Cells;
const Editor = @import("editor.zig").Editor;
const Bytes = []const u8;

const Kind = enum { space, cjk, other };
fn kind(g: Bytes) Kind {
    if (g[0] < 128) return if (std.ascii.isWhitespace(g[0])) .space else .other;
    var it = std.unicode.Utf8View.initUnchecked(g).iterator();
    return switch (it.nextCodepoint().?) {
        0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => .space,
        0x1100...0x11ff, 0x2e80...0x2fff, 0x3001...0x31ff, 0x3400...0x9fff, 0xac00...0xd7ff, 0xf900...0xfaff, 0xff66...0xff9f, 0x20000...0x323af => .cjk,
        else => .other,
    };
}

pub const Rows = struct {
    columns: usize = 77,
    preferred: ?usize = null,
    starts: std.bit_set.Dynamic = .{},
    cells: Cells = .{},
    first: usize = 0,
    after: usize = 0,

    pub fn deinit(self: *Rows, gpa: std.mem.Allocator) void {
        self.starts.deinit(gpa);
        self.cells.deinit();
    }
    pub fn invalidate(self: *Rows) void {
        self.first = 0;
        self.after = 0;
        self.preferred = null;
    }
    pub fn changed(self: *Rows, from: usize) void {
        if (from <= self.first or self.first == self.after) return self.invalidate();
        self.preferred = null;
        // A join may change the preceding grapheme; a word break can look one row ahead.
        var at = self.start(@min(from, self.after - 1));
        for (0..2) |_| {
            if (at == self.first) break;
            at = self.start(at - 1);
        }
        self.after = at;
    }
    pub fn resize(self: *Rows, columns: usize) void {
        const usable = @max(1, columns);
        if (self.columns == usable) return;
        self.columns = usable;
        self.invalidate();
    }
    /// Only lay out enough rows to locate `byte`. A hard newline needs no prior layout.
    fn cover(self: *Rows, e: *Editor, byte: usize) !void {
        if (self.first <= byte and byte < self.after) return;
        const text = e.text.items;
        if (self.starts.capacity() <= text.len) try self.starts.resize(e.gpa, text.len + 1, false);
        if (byte < self.first or byte > self.after) {
            const begin = if (byte < self.first) 0 else self.after;
            const line = if (std.mem.findScalarLast(u8, text[begin..byte], '\n')) |lf| begin + lf + 1 else begin;
            if (byte < self.first or line > self.after) {
                self.first = line;
                self.after = line;
            }
        }
        while (self.after <= byte) {
            const end = try self.nextRow(e, self.after);
            self.starts.setRangeValue(.{ .start = self.after, .end = end }, false);
            self.starts.set(self.after);
            self.after = end;
        }
    }
    fn width(self: *Rows, e: *Editor, at: usize, next: usize) !usize {
        if (e.badge(at, self.columns)) |label| return label.len;
        return self.cells.width(e.text.items[at..next]);
    }
    fn nextRow(self: *Rows, e: *Editor, start_at: usize) !usize {
        const text = e.text.items;
        var pos = start_at;
        var used: usize = 0;
        var previous: Kind = .other;
        var split: ?struct { pos: usize, used: usize } = null;
        while (pos < text.len) {
            const next = try e.step(pos, false);
            const unit = text[pos..next];
            if (unit[unit.len - 1] == '\n') return next;
            const w = try self.width(e, pos, next);
            const current = kind(unit);
            if (used != 0 and current != .space and (previous != .other or current == .cjk)) split = .{ .pos = pos, .used = used };
            if (used != 0 and used + w > self.columns) {
                // Keep whitespace on the preceding row; split inside a word only if it cannot fit.
                if (split) |gap| if (used - gap.used + w <= self.columns) return gap.pos;
                return pos;
            }
            used += w;
            previous = current;
            pos = next;
        }
        return text.len + 1;
    }
    fn start(self: *const Rows, cursor: usize) usize {
        var i = cursor;
        while (!self.starts.isSet(i)) i -= 1;
        return i;
    }
    fn column(self: *Rows, e: *Editor, from: usize) !usize {
        var x: usize = 0;
        var at = from;
        while (at < e.cursor) {
            const next = try e.step(at, false);
            x += try self.width(e, at, next);
            at = next;
        }
        return x;
    }
    /// null means a history/edge decision, not a cursor position on an adjacent row.
    pub fn move(self: *Rows, e: *Editor, up: bool) !?usize {
        try self.cover(e, e.cursor);
        const from = self.start(e.cursor);
        const wanted = self.preferred orelse try self.column(e, from);
        const target = if (up) blk: {
            if (from == 0) return null;
            break :blk from - 1;
        } else blk: {
            var i = e.cursor + 1;
            while (i < self.after and !self.starts.isSet(i)) i += 1;
            if (i > e.text.items.len) return null;
            break :blk i;
        };
        try self.cover(e, target);
        var at = self.start(target);
        var x: usize = 0;
        while (x < wanted and at < e.text.items.len) {
            const next = try e.step(at, false);
            if (next == self.after or self.starts.isSet(next)) break; // Boundary belongs to the next row.
            const w = try self.width(e, at, next);
            if (x + w > wanted) break;
            x += w;
            at = next;
        }
        self.preferred = if (x == wanted) null else wanted;
        return at;
    }
};
