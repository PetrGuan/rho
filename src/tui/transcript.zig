//! Read-only viewport over the current projection. Only ordinals survive leaving the view.
// Pi tui/src/tui-{main,alt}-screen.ts and interactive-mode.ts:switchTuiMode (MIT, Earendil Inc.).
const std = @import("std");
const tty = @import("../platform/tty.zig");
const msg = @import("../protocol/message.zig");
const Session = @import("../session.zig").Session;
const Editor = @import("editor.zig").Editor;
const Key = @import("input.zig").Key;
const Bytes = []const u8;
const detail_limit = 64 * 1024;
const instructions = [_]Bytes{
    "History keys (read only)",
    "Up/Down: one row   PgUp/PgDn: one page",
    "Home/End: first or last",
    "Enter: open or close message",
    "Esc: back   F6: return to draft",
    "U user   A assistant   T tool   S summary   C custom",
};

const Line = struct { from: u32, to: u32, wide: bool };
const Paint = union(enum) {
    heading: usize,
    legend,
    help: usize,
    empty,
    blank,
    entry: struct { index: usize, selected: bool },
    detail: usize,
};
const Frame = struct {
    size: tty.Size,
    top: usize,
    count: usize,
    selected: usize,
    detail: bool,
    help: bool,

    fn row(self: Frame, y: usize) Paint {
        if (self.help and y < instructions.len) return .{ .help = y };
        if (y == 0 and self.size.rows > 1) return .{ .heading = if (self.detail) self.top else self.selected };
        if (self.size.rows > 2 and y + 1 == self.size.rows) return .legend;
        const index = self.top + (y -| 1);
        if (self.count == 0 and index == 0) return .empty;
        if (index >= self.count) return .blank;
        if (self.detail) return .{ .detail = index };
        return .{ .entry = .{ .index = index, .selected = self.selected == index } };
    }
};

pub const View = struct {
    scratch: Editor,
    indices: std.ArrayList(u32) = .empty,
    lines: std.ArrayList(Line) = .empty,
    active: bool = false,
    detail: bool = false,
    help: bool = false,
    previous: enum { opened, back, other } = .opened,
    clipped: bool = false,
    generation: u64 = 0,
    leaf: ?usize = null,
    selected: usize = 0,
    top: usize = 0,
    scroll: usize = 0,
    wrapped: usize = 0,
    last: ?Frame = null,

    pub fn deinit(self: *View) void {
        self.indices.deinit(self.scratch.gpa);
        self.lines.deinit(self.scratch.gpa);
        self.scratch.deinit();
    }
    /// Only called while idle. Hidden edits, old summaries and system prompts are not chat.
    pub fn open(self: *View, s: *const Session) !void {
        const history = &s.history;
        const old = self.indices.items.len;
        self.indices.clearRetainingCapacity();
        try self.indices.ensureTotalCapacity(self.scratch.gpa, history.count());
        if (history.checkpoint) |i| self.indices.appendAssumeCapacity(@intCast(i));
        var visible: msg.History.Retained = .{};
        for (history.entries.items, 0..) |entry, i| {
            if (!visible.accept(entry) or entry.memory != .none) continue;
            self.indices.appendAssumeCapacity(@intCast(i));
        }
        if (self.generation != s.generation or self.leaf != s.leaf() or self.indices.items.len != old) {
            self.selected = self.indices.items.len -| 1;
            self.top = self.selected;
        }
        self.generation = s.generation;
        self.leaf = s.leaf();
        self.active = true;
        self.last = null;
    }
    pub fn close(self: *View) void {
        self.active = false;
        self.detail = false;
        self.help = false;
        self.previous = .opened;
        self.scratch.reset();
        self.lines.clearRetainingCapacity();
        self.last = null;
    }
    fn message(self: *const View, s: *const Session, index: usize) msg.Message {
        return s.history.entries.items[self.indices.items[index]].message;
    }
    fn move(self: *View, k: Key, height: usize) void {
        const page = @max(1, height -| 2);
        const step = @max(1, page -| 4); // Pi's four-row overlap, even in short viewports.
        if (!self.detail) switch (k) {
            .page_up => self.top -|= step,
            .page_down => self.top = @min(self.indices.items.len -| page, self.top + step),
            else => {},
        };
        const cursor = if (self.detail) &self.scroll else &self.selected;
        const max = if (self.detail) self.lines.items.len -| page else self.indices.items.len -| 1;
        cursor.* = switch (k) {
            .up => cursor.* -| 1,
            .down => @min(max, cursor.* + 1),
            .page_up => cursor.* -| step,
            .page_down => @min(max, cursor.* + step),
            .home => 0,
            .end => max,
            else => cursor.*,
        };
    }
    /// true returns focus to the original editor; no key is forwarded or submitted.
    pub fn input(self: *View, k: Key, s: *const Session, size: tty.Size) !bool {
        if (k == .transcript or k == .eof or k == .interrupt) return true;
        const back = k == .escape or (k == .text and std.mem.eql(u8, k.text, "q"));
        if (back and !self.help and !self.detail) return true;
        self.previous = if (back) .back else .other;
        if (k == .text and std.mem.eql(u8, k.text, "?")) {
            self.help = !self.help;
            return false;
        }
        if (self.help) {
            if (back or k == .enter) self.help = false;
            return false;
        }
        if (back or k == .enter) {
            if (self.indices.items.len == 0) return false;
            self.detail = !self.detail;
            self.last = null; // Several keys in one read can reopen detail on a different message.
            if (self.detail) {
                self.clipped = try collect(&self.scratch, self.message(s, self.selected), detail_limit);
                try self.scratch.indexAll();
                self.scroll = 0;
                self.wrapped = 0;
                try self.layout(size);
            }
        } else {
            try self.layout(size);
            self.move(k, size.rows);
        }
        return false;
    }
    fn line(self: *View, from: usize, to: usize, wide: bool) !void {
        try self.lines.append(self.scratch.gpa, .{ .from = @intCast(from), .to = @intCast(to), .wide = wide });
    }
    fn layout(self: *View, size: tty.Size) !void {
        const page = @max(1, size.rows -| 2);
        if (!self.detail) {
            self.top = @min(self.top, self.indices.items.len -| page);
            if (self.selected < self.top) self.top = self.selected;
            if (self.selected >= self.top + page) self.top = self.selected + 1 - page;
            return;
        }
        const width = @max(1, size.columns -| 1);
        if (self.wrapped != width) {
            // Keep the first visible character in view when width changes.
            const anchor = if (self.wrapped != 0) self.lines.items[self.scroll].from else 0;
            self.lines.clearRetainingCapacity();
            const text = self.scratch.text.items;
            var at: usize = 0;
            var from: usize = 0;
            var used: usize = 0;
            while (at < text.len) {
                const next = try self.scratch.step(at, false);
                defer at = next;
                if (text[next - 1] == '\n') {
                    try self.line(from, at, used > width);
                    from = next;
                    used = 0;
                    continue;
                }
                const cells = @max(1, try self.scratch.rows.cells.width(text[at..next]));
                if (used != 0 and used + cells > width) {
                    try self.line(from, at, used > width);
                    from = at;
                    used = 0;
                }
                used += cells;
            }
            try self.line(from, at, used > width);
            self.wrapped = width;
            self.scroll = 0;
            for (self.lines.items, 0..) |part, i| {
                if (part.from > anchor) break;
                self.scroll = i;
            }
        }
        self.scroll = @min(self.scroll, self.lines.items.len -| page);
    }
    pub fn paint(self: *View, term: *tty.Terminal, s: *const Session) !void {
        const size = term.size();
        try self.layout(size);
        const frame: Frame = .{ .size = size, .top = if (self.detail) self.scroll else self.top, .count = if (self.detail) self.lines.items.len else self.indices.items.len, .selected = self.selected, .detail = self.detail, .help = self.help };
        const full = self.last == null or !std.meta.eql(self.last.?.size, size) or self.last.?.detail != frame.detail;
        if (!full and std.meta.eql(self.last.?, frame)) return;
        try term.write("\x1b[?2026h");
        if (full) try term.write("\x1b[2J\x1b[H");
        for (0..size.rows) |y| {
            const item = frame.row(y);
            if (full and item == .blank) continue;
            if (!full and std.meta.eql(item, self.last.?.row(y))) continue;
            var buf: [32]u8 = undefined;
            try term.write(try std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[2K", .{y + 1}));
            const highlight = term.color and (item == .heading or (item == .entry and item.entry.selected));
            if (highlight) try term.write(if (item == .heading) "\x1b[1;36m" else "\x1b[7m");
            try self.drawRow(term, s, frame, item);
            if (highlight) try term.write("\x1b[0m");
        }
        try term.write("\x1b[?2026l");
        self.last = frame;
    }
    fn drawRow(self: *View, t: *tty.Terminal, s: *const Session, frame: Frame, item: Paint) !void {
        const width = @max(1, frame.size.columns -| 1);
        var buf: [128]u8 = undefined;
        const ascii: Bytes = switch (item) {
            .blank => return,
            .help => |i| instructions[i],
            .legend => if (self.detail) "Esc: list  Up/Down  PgUp/PgDn  F6: return" else "F6: return  Enter: open  PgUp/PgDn  ?: keys",
            .empty => "No conversation yet",
            .heading => |pos| if (self.detail)
                try std.fmt.bufPrint(&buf, "Message {d} ({s}) {d}/{d}{s}", .{ self.selected + 1, @tagName(self.message(s, self.selected).role), pos + 1, frame.count, if (self.clipped) @as(Bytes, " [clipped]") else "" })
            else
                try std.fmt.bufPrint(&buf, "History {d}/{d} (read only)", .{ @min(pos + 1, frame.count), frame.count }),
            .detail => |i| {
                const part = self.lines.items[i];
                if (part.wide) return t.write("?");
                return t.draft(self.scratch.text.items[part.from..part.to], false);
            },
            .entry => |row| {
                const m = self.message(s, row.index);
                const label: u8 = switch (m.role) {
                    .user => 'U',
                    .assistant => 'A',
                    .toolResult => 'T',
                    .custom => 'C',
                    .compactionSummary, .branchSummary => 'S',
                    .system => unreachable,
                };
                const prefix = [_]u8{ if (row.selected) '>' else ' ', label, ' ' };
                try t.write(prefix[0..@min(width, prefix.len)]);
                if (width <= prefix.len) return;
                const room = width - prefix.len;
                const more = try collect(&self.scratch, m, 2 * room + 8);
                const text = self.scratch.text.items;
                const view = try self.scratch.window(room);
                if (!more and view.end == text.len) return t.draft(text, false);
                const clipped = try self.scratch.window(room - 1);
                try t.draft(text[0..clipped.end], false);
                return t.write(">");
            },
        };
        return t.write(ascii[0..@min(width, ascii.len)]);
    }
};

fn append(e: *Editor, bytes: Bytes, max: usize) !bool {
    var n = @min(bytes.len, max - e.text.items.len);
    if (n < bytes.len) while (n > 0 and bytes[n] & 0xc0 == 0x80) {
        n -= 1;
    };
    try e.text.appendSlice(e.gpa, bytes[0..n]);
    return n != bytes.len;
}

fn collect(e: *Editor, m: msg.Message, max: usize) !bool {
    e.reset();
    const clipped = blk: {
        if (m.summary) |text| break :blk try append(e, text, max);
        if (m.toolName) |name| if (try append(e, name, max) or try append(e, ": ", max)) break :blk true;
        for (m.content) |block| switch (block) {
            .text => |text| if (try append(e, text, max)) break :blk true,
            .image => if (try append(e, "[image]", max)) break :blk true,
            .call => |call| if (try append(e, "[tool: ", max) or try append(e, call.name, max) or try append(e, "]", max)) break :blk true,
            .thinking => {},
        };
        if (m.errorMessage) |err| break :blk try append(e, err, max);
        break :blk false;
    };
    if (clipped and e.text.items.len != 0) {
        // A byte cap may have cut the final grapheme, even if the UTF-8 scalar is intact.
        const end = try e.step(e.text.items.len, true);
        e.text.shrinkRetainingCapacity(end);
    }
    return clipped;
}

test "viewer ordinal index follows memory checkpoint projection, not the raw journal" {
    const t = std.testing;
    var session = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined };
    defer session.deinit();
    const h = &session.history;
    _ = try h.append(t.allocator, .{ .role = .system });
    _ = try h.append(t.allocator, .{ .role = .user });
    _ = try h.append(t.allocator, .{ .role = .assistant, .stopReason = .stop });
    _ = try h.append(t.allocator, .{ .role = .compactionSummary, .summary = "older" });
    h.entries.items[3].memory = .{ .keep = 2 };
    h.applyCheckpoint(3);
    _ = try h.append(t.allocator, .{ .role = .system });
    _ = try h.append(t.allocator, .{ .role = .user });
    const bytes = h.bytes;
    var view = View{ .scratch = .{ .gpa = t.allocator } };
    defer view.deinit();
    try view.open(&session);
    try t.expectEqualSlices(u32, &.{ 3, 2, 5 }, view.indices.items);
    _ = try view.input(.up, &session, .{});
    view.close();
    try view.open(&session);
    try t.expectEqual(1, view.selected);
    try t.expectEqual(bytes, h.bytes);
    view.close();
    try session.reset();
    try view.open(&session);
    try t.expect(view.selected == 0 and view.indices.items.len == 0);
}

fn exercise(gpa: std.mem.Allocator) !void {
    const t = std.testing;
    var session = Session{ .gpa = gpa, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined };
    defer session.deinit();
    _ = try session.history.append(gpa, .{ .role = .user, .content = &.{.{ .text = "abc\r\n\n中👩‍💻\nlast" }} });
    var view = View{ .scratch = .{ .gpa = gpa } };
    defer view.deinit();
    try view.open(&session);
    _ = try view.input(.enter, &session, .{ .columns = 10, .rows = 4 });
    try t.expectEqual(4, view.lines.items.len);
    try t.expectEqual(view.lines.items[1].from, view.lines.items[1].to);
    _ = try view.input(.end, &session, .{ .columns = 3, .rows = 4 });
    try t.expectEqual(view.lines.items.len - 2, view.scroll);
    _ = try view.input(.home, &session, .{ .columns = 2, .rows = 1 });
    try t.expectEqual(0, view.scroll);
}

test "a detail with empty rows, CRLF and wide clusters tolerates allocation failure and resize" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{});
}
