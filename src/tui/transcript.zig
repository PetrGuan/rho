//! Read-only viewport over the current projection. Only ordinals survive leaving the view.
// Pi tui/src/tui-{main,alt}-screen.ts and interactive-mode.ts:switchTuiMode (MIT, Earendil Inc.).
const std = @import("std");
const tty = @import("../platform/tty.zig");
const kitty = @import("../platform/kitty.zig");
const msg = @import("../protocol/message.zig");
const Session = @import("../session.zig").Session;
const Editor = @import("editor.zig").Editor;
const Key = @import("input.zig").Key;
const search = @import("find.zig");
const rich = @import("rich.zig");
const Bytes = []const u8;
const detail_limit = 64 * 1024;
const instructions = [_]Bytes{
    "History keys (read only)",
    "Up/Down: one row   PgUp/PgDn: one page",
    "Home/End: first or last",
    "Enter: open or close message   /: find in list",
    "Esc: back   F6: return to draft",
    "U user   A assistant   T tool   S summary   C custom",
};

const marker = "[image]";
const Line = struct { from: u32, to: u32, wide: bool, picture: ?u8 = null };
const Picture = struct { at: usize, image: kitty.Image, first: usize = 0, box: kitty.Box = undefined };
const Pictures = struct {
    items: [kitty.limit]Picture = undefined,
    count: usize = 0,
    budget: kitty.Budget = .{},

    fn add(self: *Pictures, at: usize, block: msg.Image) void {
        if (self.count == self.items.len) return;
        const image = self.budget.take(block.mimeType, block.data) orelse return;
        self.items[self.count] = .{ .at = at, .image = image };
        self.count += 1;
    }
};
const Paint = union(enum) {
    heading: usize,
    find_heading: u64,
    find_legend,
    legend,
    help: usize,
    empty,
    blank,
    entry: struct { index: usize, selected: bool, hit: ?search.Hit },
    detail: usize,

    fn headingStyle(self: Paint) bool {
        return self == .heading or self == .find_heading or (self == .help and self.help == 0);
    }
};
const Frame = struct {
    size: tty.Size,
    top: usize,
    count: usize,
    selected: usize,
    detail: bool,
    help: bool,
    query: ?u64,
    hit: ?search.Hit,

    fn row(self: Frame, y: usize) Paint {
        if (self.help and y < instructions.len) return .{ .help = y };
        if (y == 0 and self.query != null) return .{ .find_heading = self.query.? };
        if (y == 0 and self.size.rows > 1) return .{ .heading = if (self.detail) self.top else self.selected };
        if (self.size.rows > 2 and y + 1 == self.size.rows) return if (self.query != null) .find_legend else .legend;
        const index = self.top + (y -| 1);
        if (self.count == 0 and index == 0) return .empty;
        if (index >= self.count) return .blank;
        if (self.detail) return .{ .detail = index };
        return .{ .entry = .{ .index = index, .selected = self.selected == index, .hit = if (self.hit != null and self.hit.?.ordinal == index) self.hit else null } };
    }

    fn damage(self: Frame, prior: ?Frame, recolor: bool) std.bit_set.StaticBitSet(256) {
        var changed: std.bit_set.StaticBitSet(256) = .empty;
        for (0..self.size.rows) |y| {
            const item = self.row(y);
            if (prior) |old| {
                if (!(recolor and (item.headingStyle() or item == .detail)) and std.meta.eql(item, old.row(y))) continue;
            } else if (item == .blank) continue;
            changed.set(y);
        }
        return changed;
    }
};

pub const View = struct {
    scratch: Editor,
    indices: std.ArrayList(u32) = .empty,
    lines: std.ArrayList(Line) = .empty,
    styles: std.ArrayList(rich.Style) = .empty,
    pictures: Pictures = .{},
    finder: ?*search.Find = null,
    searched: bool = false,
    hit: ?search.Hit = null,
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
    last_accent: @import("../platform/colors.zig").Accent = .{ .ansi = 5 },

    pub fn deinit(self: *View) void {
        self.endFind();
        self.indices.deinit(self.scratch.gpa);
        self.lines.deinit(self.scratch.gpa);
        self.styles.deinit(self.scratch.gpa);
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
        self.last = null;
    }
    pub fn close(self: *View) void {
        self.endFind();
        self.searched = false;
        self.hit = null;
        self.detail = false;
        self.help = false;
        self.previous = .opened;
        self.scratch.reset();
        self.pictures = .{};
        self.lines.clearRetainingCapacity();
        self.last = null;
    }
    fn message(self: *const View, s: *const Session, index: usize) msg.Message {
        return s.history.entries.items[self.indices.items[index]].message;
    }
    fn endFind(self: *View) void {
        if (self.finder) |find| find.destroy();
        self.finder = null;
    }
    pub fn searching(self: *const View) bool {
        return self.finder != null and self.finder.?.pending;
    }
    fn selectHit(self: *View, find: *const search.Find) void {
        self.hit = find.hit();
        if (self.hit) |h| self.selected = h.ordinal;
    }
    /// No worker borrows the projection. A new query or a closed view retires all old work.
    pub fn advance(self: *View, s: *const Session) !bool {
        const find = self.finder orelse return false;
        if (!find.pending) return false;
        const stop = @min(self.indices.items.len, find.next + 512);
        var bytes: usize = 0;
        while (find.next < stop and bytes < 128 * 1024 and !find.truncated) {
            _ = try collect(&self.scratch, self.message(s, find.next), detail_limit, null);
            bytes += self.scratch.text.items.len;
            find.scan(self.scratch.text.items) catch |err| {
                if (err != error.UnicodeLibraryUnavailable) return err;
                find.reject("Unicode unavailable");
                return true;
            };
        }
        if (find.next != self.indices.items.len and !find.truncated) return false;
        find.finish();
        self.selectHit(find);
        return true;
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
        if (self.hit != null and self.hit.?.ordinal != self.selected) self.hit = null;
    }
    /// true returns focus to the original editor; no key is forwarded or submitted.
    pub fn input(self: *View, k: Key, s: *const Session, size: tty.Size) !bool {
        if (k == .backtab) return false;
        if (k == .transcript) return true;
        if (self.finder) |find| {
            if (k == .escape or k == .search or k == .interrupt or k == .eof) {
                self.endFind();
                self.previous = .back;
            } else if (k == .page_up or k == .page_down) {
                try self.layout(size);
                self.move(k, size.rows);
            } else {
                try find.input(k);
                if (search.Find.direction(k) != null or find.hit() == null) self.selectHit(find);
            }
            return false;
        }
        if (k == .eof or k == .interrupt) return true;
        if (!self.help and !self.detail and (k == .search or (k == .text and std.mem.eql(u8, k.text, "/")))) {
            try self.layout(size);
            self.finder = try search.Find.create(self.scratch.gpa, self.top);
            self.searched = true;
            self.hit = null;
            self.previous = .other;
            self.last = null;
            return false;
        }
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
            self.pictures = .{};
            if (self.detail) {
                const m = self.message(s, self.selected);
                self.clipped = try collect(&self.scratch, m, detail_limit, if (m.hasImages() and kitty.enabled()) &self.pictures else null);
                try self.scratch.indexAll();
                try self.styles.resize(self.scratch.gpa, self.scratch.text.items.len);
                rich.classify(self.scratch.text.items, self.styles.items);
                for (self.pictures.items[0..self.pictures.count]) |p| {
                    // Adjacent user text cannot merge a marker into a surrounding grapheme.
                    self.scratch.boundaries.set(p.at);
                    self.scratch.boundaries.set(p.at + marker.len);
                }
                self.scroll = 0;
                self.wrapped = 0;
                try self.layout(size);
                if (self.hit) |h| self.locate(h.from);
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
            const anchor = if (self.wrapped != 0) self.lines.items[self.scroll] else null;
            const old = if (anchor) |part| if (part.picture) |i| self.pictures.items[i] else null else null;
            self.lines.clearRetainingCapacity();
            const text = self.scratch.text.items;
            var at: usize = 0;
            var from: usize = 0;
            var used: usize = 0;
            var index: usize = 0;
            while (at < text.len) {
                if (index < self.pictures.count and at == self.pictures.items[index].at) {
                    if (from < at) try self.line(from, at, used > width);
                    const p = &self.pictures.items[index];
                    p.box = p.image.fit(size.columns);
                    p.first = self.lines.items.len;
                    for (0..p.box.rows) |_| try self.lines.append(self.scratch.gpa, .{
                        .from = @intCast(at),
                        .to = @intCast(at + marker.len),
                        .wide = false,
                        .picture = @intCast(index),
                    });
                    index += 1;
                    at += marker.len;
                    if (std.mem.startsWith(u8, text[at..], "\r\n")) at += 1;
                    if (at < text.len and text[at] == '\n') at += 1;
                    from = at;
                    used = 0;
                    continue;
                }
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
            if (from < at or at == 0 or text[at - 1] == '\n') try self.line(from, at, used > width);
            self.wrapped = width;
            if (old) |previous| {
                const current = self.pictures.items[anchor.?.picture.?];
                self.scroll = current.first + (self.scroll - previous.first) * current.box.rows / previous.box.rows;
            } else if (anchor) |point| self.locate(point.from);
        }
        self.scroll = @min(self.scroll, self.lines.items.len -| page);
    }
    fn locate(self: *View, byte: u32) void {
        for (self.lines.items, 0..) |part, i| {
            if (part.from > byte) break;
            self.scroll = i;
            if (part.picture != null and byte < part.to) break;
        }
    }
    fn placements(self: *const View, frame: Frame) kitty.Slots {
        var slots: kitty.Slots = @splat(null);
        for (0..frame.size.rows) |y| {
            const item = frame.row(y);
            if (item != .detail) continue; // Includes help, header and footer occlusion.
            const i = self.lines.items[item.detail].picture orelse continue;
            if (slots[i]) |*slot| {
                slot.rows += 1;
            } else {
                const p = self.pictures.items[i];
                slots[i] = .{ .image = p.image, .box = p.box, .row = y + 1, .hidden = item.detail - p.first, .rows = 1 };
            }
        }
        return slots;
    }
    pub fn paint(self: *View, term: *tty.Terminal, s: *const Session) !void {
        self.paintFrame(term, s) catch |err| {
            if (err != error.PreviewInterrupted) return err;
            try term.graphics.erase(term, null);
            try term.write("\x1b[?2026l");
            // A slow upload must not own input. Keep this detail textual until reopened.
            const anchor = self.lines.items[self.scroll].from;
            self.pictures = .{};
            try self.scratch.indexAll(); // Remove the boundaries forced around graphic rows.
            self.wrapped = 0;
            self.scroll = 0;
            self.last = null;
            try self.layout(term.size());
            self.locate(anchor);
            return self.paintFrame(term, s);
        };
    }
    fn paintFrame(self: *View, term: *tty.Terminal, s: *const Session) !void {
        const size = term.size();
        try self.layout(size);
        const frame: Frame = .{
            .size = size,
            .top = if (self.detail) self.scroll else self.top,
            .count = if (self.detail) self.lines.items.len else self.indices.items.len,
            .selected = self.selected,
            .detail = self.detail,
            .help = self.help,
            .query = if (self.finder) |f| f.revision else null,
            .hit = self.hit,
        };
        const full = self.last == null or !std.meta.eql(self.last.?.size, size) or self.last.?.detail != frame.detail;
        const recolor = term.color and !std.meta.eql(term.accent, self.last_accent);
        const unchanged = !full and std.meta.eql(self.last.?, frame);
        if (unchanged and !recolor) return;
        const damage = frame.damage(if (full) null else self.last, recolor);
        if (!full and damage.count() == 0) {
            self.last = frame;
            self.last_accent = term.accent;
            return;
        }
        var next: kitty.Slots = undefined;
        if (!unchanged and self.pictures.count != 0) next = self.placements(frame);
        try term.write("\x1b[?2026h");
        // ED 2 can evict unplaced Kitty data; only reuse an upload on incremental frames.
        if (!unchanged) try term.graphics.erase(term, if (full or self.pictures.count == 0) null else &next);
        if (full) try term.write("\x1b[2J\x1b[H");
        var rows = damage.iterator(.{});
        while (rows.next()) |y| {
            const item = frame.row(y);
            if (unchanged and item == .detail and self.lines.items[item.detail].picture != null) continue;
            var buf: [32]u8 = undefined;
            try term.write(try std.fmt.bufPrint(&buf, "\x1b[{d};1H\x1b[2K", .{y + 1}));
            const highlight = term.color and (item.headingStyle() or (item == .entry and item.entry.selected));
            if (highlight) {
                if (item.headingStyle()) try term.highlight() else try term.write("\x1b[7m");
            }
            try self.drawRow(term, s, frame, item);
            if (highlight) try term.write("\x1b[0m");
        }
        // Cell-backed terminals lose any image row touched by a later line clear.
        if (!unchanged and self.pictures.count != 0) try term.graphics.draw(term, self.scratch.gpa, &next);
        try term.write("\x1b[?2026l");
        self.last = frame;
        self.last_accent = term.accent;
    }
    fn drawRow(self: *View, t: *tty.Terminal, s: *const Session, frame: Frame, item: Paint) !void {
        const width = @max(1, frame.size.columns -| 1);
        var buf: [128]u8 = undefined;
        const ascii: Bytes = switch (item) {
            .blank => return,
            .help => |i| instructions[i],
            .legend => if (self.detail) "Esc: list  Up/Down  PgUp/PgDn  F6: return" else "F6: return  Enter: open  /: find  PgUp/PgDn  ?: keys",
            .find_heading => return self.finder.?.draw(t, width),
            .find_legend => "Enter: next  Shift+Enter: previous  Esc: list",
            .empty => "No conversation yet",
            .heading => |pos| if (self.detail)
                try std.fmt.bufPrint(&buf, "Message {d} ({s}) {d}/{d}{s}", .{ self.selected + 1, @tagName(self.message(s, self.selected).role), pos + 1, frame.count, if (self.clipped) @as(Bytes, " [clipped]") else "" })
            else
                try std.fmt.bufPrint(&buf, "History {d}/{d} (read only)", .{ @min(pos + 1, frame.count), frame.count }),
            .detail => |i| {
                const part = self.lines.items[i];
                if (part.picture != null) return;
                if (part.wide) return t.write("?");
                return rich.draw(t, &self.scratch, self.styles.items, part.from, part.to);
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
                if (row.hit) |h| {
                    const clipped = try collect(&self.scratch, m, detail_limit, null);
                    return search.preview(t, &self.scratch, h, room, clipped);
                }
                const more = try collect(&self.scratch, m, 2 * room + 8, null);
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

fn collect(e: *Editor, m: msg.Message, max: usize, pictures: ?*Pictures) !bool {
    e.reset();
    const clipped = blk: {
        if (m.summary) |text| break :blk try append(e, text, max);
        if (m.toolName) |name| if (try append(e, name, max) or try append(e, ": ", max)) break :blk true;
        for (m.content) |block| switch (block) {
            .text => |text| if (try append(e, text, max)) break :blk true,
            .signed_text => |part| if (try append(e, part.text, max)) break :blk true,
            .image => |block_image| {
                const at = e.text.items.len;
                if (try append(e, marker, max)) break :blk true;
                if (pictures) |p| p.add(at, block_image);
            },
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
        if (pictures) |p| {
            while (p.count > 0 and p.items[p.count - 1].at + marker.len > end) p.count -= 1;
        }
    }
    return clipped;
}

test {
    _ = kitty;
    _ = search;
}

test "frame damage distinguishes selection, a removed tail and an occluded row" {
    const t = std.testing;
    const initial = Frame{ .size = .{ .columns = 10, .rows = 6 }, .top = 0, .count = 4, .selected = 0, .detail = false, .help = false, .query = null, .hit = null };
    var next = initial;
    next.selected = 1;
    next.count = 3;
    const changes = next.damage(initial, false);
    try t.expect(changes.count() == 4 and changes.isSet(0) and changes.isSet(1) and changes.isSet(2) and changes.isSet(4));
    var overlay = next;
    overlay.help = true;
    try t.expectEqual(6, next.damage(overlay, false).count());
    try t.expectEqual(1, next.damage(next, true).count());
    try t.expectEqual(0, next.damage(next, false).count());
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
    try t.expect(!try view.input(.backtab, &session, .{}));
    try t.expect(try view.input(.transcript, &session, .{}));
    try t.expect(view.previous == .opened);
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

test "Find yields to edits and disposal without publishing a partial result" {
    const t = std.testing;
    var s = Session{ .gpa = t.allocator, .cwd = "/", .system = "", .model = .{ .id = "m" }, .provider = undefined };
    defer s.deinit();
    for (0..513) |i| _ = try s.history.append(t.allocator, .{ .role = .user, .content = &.{.{ .text = if (i == 512) "new" else "old" }} });
    var view = View{ .scratch = .{ .gpa = t.allocator } };
    defer view.deinit();
    try view.open(&s);
    _ = try view.input(.search, &s, .{});
    _ = try view.input(.{ .text = "old" }, &s, .{});
    try t.expect(!try view.advance(&s));
    try t.expect(view.searching() and view.hit == null and view.selected == 512);
    _ = try view.input(.clear, &s, .{});
    _ = try view.input(.{ .text = "new" }, &s, .{});
    try t.expect(!try view.advance(&s));
    try t.expect(try view.advance(&s));
    try t.expectEqual(1, view.finder.?.hits.items.len);
    try t.expectEqual(512, view.hit.?.ordinal);
    _ = try view.input(.backspace, &s, .{});
    try t.expect(!try view.advance(&s));
    view.close();
    try s.reset();
    try t.expect(!try view.advance(&s));
    try t.expect(!view.searching() and view.hit == null);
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
