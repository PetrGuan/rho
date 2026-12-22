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
    valid: bool = false,

    pub fn deinit(self: *Rows, gpa: std.mem.Allocator) void {
        self.starts.deinit(gpa);
        self.cells.deinit();
    }
    pub fn invalidate(self: *Rows) void {
        self.valid = false;
        self.preferred = null;
    }
    pub fn resize(self: *Rows, columns: usize) void {
        const width = @max(1, columns);
        if (self.columns == width) return;
        self.columns = width;
        self.invalidate();
    }
    fn layout(self: *Rows, e: *Editor) !void {
        if (self.valid) return;
        const text = e.text.items;
        try self.starts.resize(e.gpa, text.len + 1, false);
        self.starts.unsetAll();
        self.starts.set(0);
        if (text.len > 0) try e.indexThrough(text.len - 1);
        var pos: usize = 0;
        var used: usize = 0;
        var previous: Kind = .other;
        var split: ?struct { pos: usize, used: usize } = null;
        while (pos < text.len) {
            const next = try e.step(pos, false);
            defer pos = next;
            const unit = text[pos..next];
            if (unit[unit.len - 1] == '\n') {
                self.starts.set(next);
                used = 0;
                split = null;
                continue;
            }
            const w = try self.cells.width(unit);
            const current = kind(unit);
            if (used != 0 and current != .space and (previous != .other or current == .cjk)) split = .{ .pos = pos, .used = used };
            if (used != 0 and used + w > self.columns) {
                // Keep whitespace on the preceding row; split inside a word only if it cannot fit.
                if (split != null and used - split.?.used + w <= self.columns) {
                    self.starts.set(split.?.pos);
                    used -= split.?.used;
                } else {
                    self.starts.set(pos);
                    used = 0;
                }
                split = null;
            }
            used += w;
            previous = current;
        }
        self.valid = true;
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
            x += try self.cells.width(e.text.items[at..next]);
            at = next;
        }
        return x;
    }
    /// null means a history/edge decision, not a cursor position on an adjacent row.
    pub fn move(self: *Rows, e: *Editor, up: bool) !?usize {
        try self.layout(e);
        const from = self.start(e.cursor);
        var at = if (up) blk: {
            if (from == 0) return null;
            break :blk self.start(from - 1);
        } else blk: {
            var i = e.cursor + 1;
            while (i <= e.text.items.len) : (i += 1) if (self.starts.isSet(i)) break :blk i;
            return null;
        };
        const wanted = self.preferred orelse try self.column(e, from);
        var x: usize = 0;
        while (x < wanted and at < e.text.items.len) {
            const next = try e.step(at, false);
            if (self.starts.isSet(next)) break; // A soft boundary belongs to the next row.
            const w = try self.cells.width(e.text.items[at..next]);
            if (x + w > wanted) break;
            x += w;
            at = next;
        }
        self.preferred = if (x == wanted) null else wanted;
        return at;
    }
};
