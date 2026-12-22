//! In-memory draft. All cursor positions are UTF-8 offsets at grapheme boundaries.
// Input and history behavior based on Pi tui/src/components/editor.ts (MIT, Earendil Inc.).
const std = @import("std");
const unicode = @import("../platform/unicode.zig");
const limits = @import("../limits.zig");
const Key = @import("input.zig").Key;
const Pastes = @import("pastes.zig").Pastes;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const Reason = enum { paste, focus };
const Review = struct {
    start: usize,
    end: usize,
    reason: Reason = .paste,

    fn restored(text: Bytes, reason: Reason) ?Review {
        const empty: Review = .{ .start = 0, .end = 0, .reason = reason };
        return empty.edited(text, 0, 0, text.len);
    }

    // Keep both omission indicators through edits without rescanning the middle of a large paste.
    fn edited(self: Review, text: Bytes, from: usize, to: usize, added: usize) ?Review {
        // An actual deletion to empty must still guard a subsequent undo or history recall.
        if (text.len == 0) return if (self.reason == .focus and to > from) .{ .start = 0, .end = 0, .reason = .focus } else null;
        const whitespace = @import("../cli.zig").whitespace;
        var first = if (self.end == 0) from else @min(from, self.start);
        var last = from + added + (self.end -| to);
        if (to <= self.start or from >= self.end) {
            var insert = std.unicode.Utf8View.initUnchecked(text[from..][0..added]).iterator();
            while (insert.nextCodepoint()) |cp| {
                if (!whitespace(cp)) break;
            } else {
                if (from >= self.end) return self;
                return .{ .start = self.start - (to - from) + added, .end = last, .reason = self.reason };
            }
        }
        while (first < last) {
            const n = std.unicode.utf8ByteSequenceLength(text[first]) catch unreachable;
            if (!whitespace(std.unicode.utf8Decode(text[first..][0..n]) catch unreachable)) break;
            first += n;
        }
        while (first < last) {
            var pos = last - 1;
            while (text[pos] & 0xc0 == 0x80) pos -= 1;
            if (!whitespace(std.unicode.utf8Decode(text[pos..last]) catch unreachable)) break;
            last = pos;
        }
        // An empty visible range is not an empty draft: spaces still disable templates.
        return if (first == last) .{ .start = 0, .end = 0, .reason = self.reason } else .{ .start = first, .end = last, .reason = self.reason };
    }
};

const Snapshot = struct {
    text: Bytes,
    cursor: usize,
    needs_review: ?Reason = null,
    pastes: Pastes = .{},

    fn size(self: Snapshot) usize {
        return self.text.len + self.pastes.extra;
    }
    fn copy(self: Snapshot, gpa: Allocator) !Snapshot {
        const text = try gpa.dupe(u8, self.text);
        errdefer gpa.free(text);
        return .{ .text = text, .cursor = self.cursor, .needs_review = self.needs_review, .pastes = try self.pastes.clone(gpa) };
    }
    fn free(self: Snapshot, gpa: Allocator) void {
        gpa.free(self.text);
        var pastes = self.pastes;
        pastes.deinit(gpa);
    }
};
const Archive = struct {
    entries: std.ArrayList(Snapshot) = .empty,
    bytes: usize = 0,
    fn clear(self: *Archive, gpa: Allocator) void {
        for (self.entries.items) |s| s.free(gpa);
        self.entries.deinit(gpa);
        self.* = .{};
    }
    fn push(self: *Archive, gpa: Allocator, value: Snapshot) !void {
        try self.entries.ensureUnusedCapacity(gpa, 1);
        const owned = try value.copy(gpa);
        while (self.entries.items.len >= 64 or self.bytes + owned.size() > limits.max.frame) {
            const first = self.entries.orderedRemove(0);
            self.bytes -= first.size();
            first.free(gpa);
        }
        self.entries.appendAssumeCapacity(owned);
        self.bytes += owned.size();
    }
};

pub const Editor = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    pastes: Pastes = .{},
    cursor: usize = 0,
    version: u64 = 0,
    review: ?Review = null,
    // A displayed decision belongs to the exact live draft, never to an undo or history copy.
    reviewed: enum { pending, unchanged, shown } = .pending,
    typing: bool = false,
    undo: Archive = .{},
    history: Archive = .{},
    draft: ?Snapshot = null,
    position: usize = 0,
    boundaries: std.bit_set.Dynamic = .{},
    indexed_from: usize = 0,
    indexed: usize = 0,
    rows: @import("rows.zig").Rows = .{},

    pub fn deinit(self: *Editor) void {
        self.reset();
        self.text.deinit(self.gpa);
        self.boundaries.deinit(self.gpa);
        self.rows.deinit(self.gpa);
        self.history.clear(self.gpa);
    }
    pub fn reset(self: *Editor) void {
        self.version +%= 1;
        if (self.draft) |old| old.free(self.gpa);
        self.draft = null;
        self.pastes.deinit(self.gpa);
        self.text.clearRetainingCapacity();
        self.indexed_from = 0;
        self.indexed = 0;
        self.rows.invalidate();
        self.cursor = 0;
        self.review = null;
        self.reviewed = .pending;
        self.typing = false;
        self.undo.clear(self.gpa);
    }
    pub fn remember(self: *Editor) !void {
        if (self.text.items.len > 0) {
            var item = self.capture();
            item.cursor = self.text.items.len;
            try self.history.push(self.gpa, item);
        }
        self.reset();
    }
    fn capture(self: *const Editor) Snapshot {
        return .{ .text = self.text.items, .cursor = self.cursor, .needs_review = if (self.review) |r| r.reason else null, .pastes = self.pastes };
    }
    fn restore(self: *Editor, s: Snapshot) !void {
        try self.text.ensureTotalCapacity(self.gpa, s.text.len);
        const pastes = try s.pastes.clone(self.gpa);
        self.pastes.deinit(self.gpa);
        self.pastes = pastes;
        self.text.clearRetainingCapacity();
        self.text.appendSliceAssumeCapacity(s.text);
        self.cursor = s.cursor;
        self.review = if (s.needs_review) |reason| Review.restored(s.text, reason) else null;
        self.reviewed = .pending;
        self.indexed_from = 0;
        self.indexed = 0;
        self.rows.invalidate();
        self.typing = false;
    }
    fn recall(self: *Editor, previous: bool) !void {
        const total = self.history.entries.items.len;
        if (total == 0 or (!previous and self.draft == null) or (previous and self.draft != null and self.position == 0)) return;
        if (self.draft == null) {
            self.draft = try self.capture().copy(self.gpa);
            self.position = total;
        }
        self.position = if (previous) self.position -| 1 else @min(total, self.position + 1);
        self.undo.clear(self.gpa);
        if (self.position < total) return self.restore(self.history.entries.items[self.position]);
        try self.restore(self.draft.?);
        self.draft.?.free(self.gpa);
        self.draft = null;
    }
    /// A bounded read-only detail will visit every row. Segment it once, not once per LF.
    pub fn indexAll(self: *Editor) !void {
        self.indexed_from = 0;
        self.indexed = 0;
        if (self.text.items.len != 0) try self.extendIndex(self.text.items.len);
    }
    fn extendIndex(self: *Editor, end: usize) !void {
        const text = self.text.items;
        const capacity = self.boundaries.capacity();
        if (capacity <= text.len) try self.boundaries.resize(self.gpa, @min(limits.max.frame + 1, @max(text.len + 1, capacity * 2)), false);
        // CoreFoundation can group a following combining mark with a control byte.
        var pos = self.indexed;
        for (self.pastes.slots.items) |slot| {
            if (slot.at < pos) continue;
            if (slot.at >= end) break;
            try unicode.markClusters(text[0..slot.at], pos, &self.boundaries);
            pos = slot.at + 1;
        }
        try unicode.markClusters(text[0..end], pos, &self.boundaries);
        self.indexed = end;
    }
    fn indexThrough(self: *Editor, byte: usize) !void {
        if (byte >= self.indexed_from and byte < self.indexed) return;
        const text = self.text.items;
        if (byte < self.indexed_from or byte > self.indexed + 1024) {
            self.indexed_from = unicode.clusterStart(text, byte);
            self.indexed = self.indexed_from;
        }
        var span: usize = 1024;
        while (self.indexed <= byte) : (span *= 2) {
            var end = @min(text.len, byte + span);
            if (std.mem.findScalar(u8, text[byte..end], '\n')) |i| end = byte + i + 1;
            while (end < text.len and text[end] & 0xc0 == 0x80) end += 1;
            try self.extendIndex(end);
            if (end == text.len or text[end - 1] == '\n') return;
            // A partial final cluster can still grow. Extend geometrically if it spans the cursor.
            self.indexed -= 1;
            while (!self.boundaries.isSet(self.indexed)) self.indexed -= 1;
        }
    }
    pub fn step(self: *Editor, cursor: usize, left: bool) !usize {
        const text = self.text.items;
        if (left and cursor == 0) return 0;
        if (!left and cursor == text.len) return text.len;
        const pos = if (left) cursor - 1 else cursor;
        if (left and pos != 0 and text[pos] == '\n' and text[pos - 1] == '\r') return pos - 1;
        if (!left and std.mem.startsWith(u8, text[pos..], "\r\n")) return pos + 2;
        if (text[pos] < 128 and (pos == 0 or text[pos - 1] < 128) and (pos + 1 == text.len or text[pos + 1] < 128)) return if (left) pos else pos + 1;
        try self.indexThrough(pos);
        var at = if (left) pos else pos + 1;
        while (!self.boundaries.isSet(at)) {
            if (left) at -= 1 else at += 1;
        }
        return at;
    }
    fn replace(self: *Editor, from: usize, to: usize, data: Bytes, mode: enum { plain, typing, paste }) !void {
        if (from == to and data.len == 0) return;
        try self.pastes.check(self.text.items.len, from, to, data.len);
        const block = if (mode == .paste) try self.pastes.prepare(self.gpa, data) else null;
        defer if (block) |b| b.release(self.gpa);
        const bytes: Bytes = if (block != null) "\x00" else data;
        const typing = mode == .typing;
        try self.text.ensureTotalCapacity(self.gpa, self.text.items.len - (to - from) + bytes.len);
        if (!typing or !self.typing) try self.undo.push(self.gpa, self.capture());
        const suffix_delete = to == self.text.items.len and bytes.len == 0;
        self.text.replaceRangeAssumeCapacity(from, to - from, bytes);
        self.pastes.splice(self.gpa, from, to, bytes.len, block);
        // Editing can join the preceding cluster with new text; earlier boundaries remain valid.
        if (from <= self.indexed_from) {
            self.indexed_from = 0;
            self.indexed = 0;
        } else if (from <= self.indexed) {
            self.indexed = from;
            if (!suffix_delete and from > 0) {
                self.indexed -= 1;
                while (!self.boundaries.isSet(self.indexed)) self.indexed -= 1;
            }
        }
        self.rows.changed(from);
        self.reviewed = .pending;
        if (self.review) |review| self.review = review.edited(self.text.items, from, to, bytes.len);
        self.cursor = from + bytes.len;
        if (self.cursor > 0 and self.cursor < self.text.items.len and self.text.items[self.cursor - 1] == '\r' and self.text.items[self.cursor] == '\n') self.cursor += 1;
        if (self.cursor < self.text.items.len and self.cursor != 0 and (self.text.items[self.cursor] >= 128 or self.text.items[self.cursor - 1] >= 128)) {
            try self.indexThrough(self.cursor);
            while (!self.boundaries.isSet(self.cursor)) self.cursor += 1;
        }
        self.typing = typing;
    }
    pub fn loadDraft(self: *Editor, text: Bytes) !void {
        try limits.check(0, text.len, limits.max.frame);
        try self.text.ensureTotalCapacity(self.gpa, text.len);
        self.reset();
        try self.restore(.{ .text = text, .cursor = text.len });
    }
    pub fn expanded(self: *const Editor) !?[]u8 {
        return self.pastes.expand(self.gpa, self.text.items);
    }
    /// A delayed Alt shortcut must not silently turn a command into a request or vice versa.
    pub fn guardCommand(self: *Editor, byte: ?u8) void {
        if (self.review) |*r| {
            r.reason = .focus;
            if (self.reviewed == .shown) self.reviewed = .pending;
            return;
        }
        const range = Review.restored(self.text.items, .focus) orelse if (byte == '/') Review{ .start = 0, .end = 0, .reason = .focus } else return;
        const may_expose = byte == '/' or byte == 21; // Insert a slash or delete a prefix.
        if (!may_expose and (range.end == 0 or (self.text.items[range.start] != '/' and self.badge(range.start, 1) == null))) return;
        self.review = range;
        self.reviewed = .unchanged; // Only an actual edit invalidates the original draft.
        self.typing = false;
    }
    pub fn reveal(self: *Editor, text: Bytes, start: usize, len: usize) !void {
        self.version +%= 1;
        try self.replace(0, self.text.items.len, text, .plain);
        // Undo can cross the original paste. Never transplant expanded offsets into a folded draft.
        const reason = if (self.review) |r| r.reason else Reason.paste;
        for (self.undo.entries.items) |*prior| {
            if (prior.needs_review != .focus) prior.needs_review = reason;
        }
        self.cursor = start;
        self.review = .{ .start = start, .end = start + len, .reason = reason };
    }
    fn pasted(self: *Editor, data: Bytes) !void {
        if (std.mem.findScalar(u8, data, '\r') == null) return self.replace(self.cursor, self.cursor, data, .paste);
        const text = try self.gpa.alloc(u8, data.len);
        defer self.gpa.free(text);
        var n: usize = 0;
        for (data, 0..) |b, i| {
            if (b == '\n' and i > 0 and data[i - 1] == '\r') continue;
            text[n] = if (b == '\r') '\n' else b;
            n += 1;
        }
        try self.replace(self.cursor, self.cursor, text[0..n], .paste);
    }
    fn vertical(self: *Editor, up: bool) !void {
        const edge = if (up) 0 else self.text.items.len;
        if (self.cursor == edge) {
            self.rows.preferred = null;
            return self.recall(up);
        }
        if (try self.rows.move(self, up)) |at| {
            self.cursor = at;
            return;
        }
        self.rows.preferred = null;
        self.cursor = edge;
    }
    const Window = struct { start: usize, end: usize, before: bool = false, after: bool = false, prefix: Bytes = "", suffix: Bytes = "" };
    pub fn activeReview(self: *const Editor) ?Review {
        return if (self.reviewed == .unchanged) null else self.review;
    }
    pub fn window(self: *Editor, columns: usize) !Window {
        const width: usize = @min(columns, 4096);
        var view = try self.clip(width, width);
        const review = self.activeReview() orelse return view;
        if (review.end == 0) return view;
        var prefix: Bytes = "";
        var suffix: Bytes = "";
        // Reserving one side can cause the other side to clip as well.
        for (0..2) |_| {
            const reserved = prefix.len + suffix.len;
            if (view.start > review.start) prefix = if (width >= 7) "..." else "<";
            if (view.end < review.end) suffix = if (width >= 7) "..." else ">";
            if (reserved == prefix.len + suffix.len) break;
            if (prefix.len + suffix.len > width) return .{ .start = self.cursor, .end = self.cursor, .suffix = if (width == 0) "" else "*" };
            view = try self.clip(width - prefix.len - suffix.len, width);
        }
        view.prefix = prefix;
        view.suffix = suffix;
        return view;
    }
    /// Drawing must not wrap even if the terminal treats ambiguous scalars as wide.
    fn clip(self: *Editor, budget: usize, width: usize) !Window {
        const text = self.text.items;
        var room = budget;
        const review = self.activeReview();
        if (review == null and self.pastes.extra == 0 and text.len <= room / 2) return .{ .start = 0, .end = text.len };
        var view: Window = .{ .start = self.cursor, .end = self.cursor };
        for ([_]bool{ true, false }) |left| {
            const edge = if (left) &view.start else &view.end;
            while (room > 0) {
                if (left and review != null and edge.* <= review.?.start) break;
                const next = try self.step(edge.*, left);
                if (next == edge.*) break;
                const g = text[@min(next, edge.*)..@max(next, edge.*)];
                const cells = if (self.badge(@min(next, edge.*), width)) |b| b.len else previewCells(g, width);
                if (cells > room) {
                    if (edge.* == self.cursor and cells > width) {
                        if (left) view.before = true else view.after = true;
                        room -= 1;
                    }
                    break;
                }
                room -= cells;
                edge.* = next;
            }
        }
        return view;
    }
    pub fn badge(self: *const Editor, at: usize, columns: usize) ?Bytes {
        if (self.text.items[at] != 0) return null;
        return self.pastes.badge(at, columns);
    }
    fn previewCells(g: Bytes, width: usize) usize {
        if (g[g.len - 1] == '\n') return 2;
        if (g.len > 2 * width) return g.len;
        var cells: usize = 0;
        for (g) |byte| {
            if (byte < 128) cells += 1 else if (byte >= 0xc0) cells += 2;
        }
        return cells;
    }
    fn boundary(self: *Editor, at: usize) !bool {
        const text = self.text.items;
        if (at == 0 or at == text.len) return true;
        if (text[at - 1] == '\r' and text[at] == '\n') return false;
        try self.indexThrough(at);
        return self.boundaries.isSet(at);
    }
    /// Replace the offered token, never a folded block, a partial grapheme or an arbitrary suffix.
    pub fn complete(self: *Editor, from: usize, to: usize, value: Bytes, inside_quote: bool) !void {
        if (from > self.cursor or to < self.cursor or to > self.text.items.len) return error.InvalidCompletion;
        if (to != self.cursor and (to != self.cursor + 1 or self.text.items[self.cursor] != '"')) return error.InvalidCompletion;
        if (std.mem.findScalar(u8, self.text.items[from..to], 0) != null or !try self.boundary(from) or !try self.boundary(to)) return error.InvalidCompletion;
        if (value.len == 0 or !std.unicode.utf8ValidateSlice(value) or (inside_quote and value[value.len - 1] != '"')) return error.InvalidCompletion;
        self.version +%= 1;
        try self.replace(from, to, value, .plain);
        if (inside_quote) self.cursor = try self.step(self.cursor, true);
    }
    pub fn edit(self: *Editor, key: Key) !void {
        self.version +%= 1;
        if (key != .text) self.typing = false;
        if (key != .up and key != .down) self.rows.preferred = null;
        switch (key) {
            .text => |s| try self.replace(self.cursor, self.cursor, s, .typing),
            .paste => |s| try self.pasted(s),
            .newline => try self.replace(self.cursor, self.cursor, "\n", .plain),
            .backspace => try self.replace(try self.step(self.cursor, true), self.cursor, "", .plain),
            .delete => try self.replace(self.cursor, try self.step(self.cursor, false), "", .plain),
            .left => self.cursor = try self.step(self.cursor, true),
            .right => self.cursor = try self.step(self.cursor, false),
            .home => self.cursor = 0,
            .end => self.cursor = self.text.items.len,
            .kill => try self.replace(self.cursor, self.text.items.len, "", .plain),
            .clear => try self.replace(0, self.cursor, "", .plain),
            .up, .down => try self.vertical(key == .up),
            .history_previous, .history_next => try self.recall(key == .history_previous),
            .review_restored => {
                self.review = Review.restored(self.text.items, .focus);
                self.reviewed = .pending;
            },
            .undo => if (self.undo.entries.getLastOrNull()) |s| {
                try self.restore(s);
                self.undo.bytes -= s.size();
                self.undo.entries.pop().?.free(self.gpa);
            },
            else => {},
        }
    }
};

test "review bounds follow trimmed text across edits to either end and the middle" {
    const t = std.testing;
    const trim = @import("../cli.zig").trimPipe;
    const original = "　 /new  private-id \n　";
    const before = try trim(original);
    const start = std.mem.findScalar(u8, original, '/').?;
    const range: Review = .{ .start = start, .end = start + before.len };
    var buf: [96]u8 = undefined;
    for (0..original.len + 1) |from| {
        if (from < original.len and original[from] & 0xc0 == 0x80) continue;
        for (from..original.len + 1) |to| {
            if (to < original.len and original[to] & 0xc0 == 0x80) continue;
            for ([_]Bytes{ "", "　 ", "🇬🇧", "\tfoo\n" }) |s| {
                const edited = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ original[0..from], s, original[to..] });
                const text = try trim(edited);
                const actual = range.edited(edited, from, to, s.len);
                if (edited.len == 0) {
                    try t.expect(actual == null);
                } else if (text.len == 0) {
                    try t.expect(actual.?.start == 0 and actual.?.end == 0);
                } else {
                    const at = @intFromPtr(text.ptr) - @intFromPtr(edited.ptr);
                    try t.expectEqual(at, actual.?.start);
                    try t.expectEqual(at + text.len, actual.?.end);
                }
            }
        }
    }
}

test "review indicators and visible text together fit even when both ends are hidden" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    const text = "/new                               private-id";
    try e.reveal(text, 0, text.len);
    for (0..22) |_| try e.edit(.right);
    for (1..18) |width| {
        const view = try e.window(width);
        try t.expect(view.end - view.start + view.prefix.len + view.suffix.len <= width);
        if (width == 1) try t.expectEqualStrings("*", view.suffix) else try t.expect(view.prefix.len > 0 and view.suffix.len > 0);
    }
}

test "vertical movement restores the preferred display cell after short and wide targets" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    try e.loadDraft("abcdef\r\nx\n\n中👩‍💻\ne\u{301}🇯🇵");
    const end = e.cursor;
    try e.edit(.up);
    try t.expectEqual("abcdef\r\nx\n\n中".len, e.cursor);
    try e.edit(.up);
    try t.expectEqual("abcdef\r\nx\n".len, e.cursor);
    try e.edit(.up);
    try t.expectEqual("abcdef\r\nx".len, e.cursor);
    try e.edit(.up);
    try t.expectEqual(3, e.cursor);
    for (0..4) |_| try e.edit(.down);
    try t.expectEqual(end, e.cursor);
    try e.edit(.up);
    try e.edit(.left);
    try e.edit(.up);
    try e.edit(.up);
    try e.edit(.up);
    try t.expectEqual(0, e.cursor);
}

test "the draft window never cuts a grapheme and the updated index matches a fresh draft" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    var clean: Editor = .{ .gpa = t.allocator };
    defer clean.deinit();
    for ([_]Bytes{ "ab", "e", "\u{301}", "👩", "‍", "💻", "🇬", "🇧", "🇺", "🇸", "\r", "\n", "中" }) |part| {
        try e.edit(.{ .text = part });
        try e.indexThrough(e.cursor - 1);
        try clean.loadDraft(e.text.items);
        try clean.indexThrough(clean.cursor - 1);
        for (0..e.cursor + 1) |i| try t.expectEqual(clean.boundaries.isSet(i), e.boundaries.isSet(i));
    }
    try e.loadDraft("e\u{301}👩‍💻");
    const left = try e.window(6);
    try t.expectEqualStrings("👩‍💻", e.text.items[left.start..left.end]);
    try e.edit(.home);
    const right = try e.window(3);
    try t.expectEqualStrings("e\u{301}", e.text.items[right.start..right.end]);
}

test "dedicated history bypasses rows and undo snapshots cannot alias recalled edits" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    try e.loadDraft("old\nentry");
    try e.remember();
    try e.loadDraft("pending\nxyz");
    try e.edit(.left);
    try e.edit(.history_previous);
    try t.expectEqualStrings("old\nentry", e.text.items);
    try e.edit(.backspace);
    try e.edit(.backspace);
    try e.edit(.undo);
    try e.edit(.{ .text = "!" });
    try e.edit(.undo);
    try t.expectEqualStrings("old\nentr", e.text.items);
    try e.edit(.undo);
    try t.expectEqualStrings("old\nentry", e.text.items);
    try e.edit(.up);
    try e.edit(.history_next);
    try t.expectEqualStrings("pending\nxyz", e.text.items);
    try t.expectEqual("pending\nxy".len, e.cursor);
}

test "jumps index the visible suffix and moving in the first two rows ignores later lines" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    var body: [16384 * 3]u8 = undefined;
    for (0..16384) |i| @memcpy(body[i * 3 ..][0..3], "中");
    const text = try std.mem.concat(t.allocator, u8, &.{ "a\nb\n", &body, "\n末" });
    defer t.allocator.free(text);
    try e.loadDraft(text);
    try e.edit(.home);
    try e.edit(.{ .text = "补" });
    try e.edit(.down);
    try t.expectEqual("补a\nb".len, e.cursor);
    try t.expect(e.rows.after <= "补a\nb\n".len and e.indexed < 1024);
    try e.edit(.end);
    const view = try e.window(77);
    try t.expect(std.mem.endsWith(u8, e.text.items[view.start..view.end], "末"));
    try t.expect(e.indexed_from > body.len - 2048);
    try e.edit(.home);
    try e.edit(.right);
    try t.expectEqual("补".len, e.cursor);
    try t.expect(e.indexed_from == 0 and e.indexed < 1024);
}

test "a jump to the end of non-ASCII prose does not segment the skipped prefix" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for ([_]Bytes{ "слово ", "Ελληνικά", "é", "e\u{301}", "한국어", "👩‍💻" }) |token| {
        e.reset();
        for (0..2048) |_| try e.edit(.{ .text = token });
        try e.edit(.home);
        try e.edit(.{ .text = "x" });
        try e.edit(.end);
        const view = try e.window(77);
        try t.expect(e.indexed_from > e.cursor - 2048);
        if (std.mem.eql(u8, token, "👩‍💻")) try t.expectEqual(0, (view.start - 1) % token.len);
    }
}

test "a jump looks beyond a run of regional indicators without guessing its pairing" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for (0..4096) |_| try e.edit(.{ .text = "слово " });
    const before = e.cursor;
    for (0..200) |_| try e.edit(.{ .text = "🇬🇧" });
    try e.edit(.home);
    try e.edit(.{ .text = "x" });
    try e.edit(.end);
    _ = try e.window(77);
    try t.expect(e.indexed_from > before - 2048 and e.indexed_from <= before + 1);
    const end = e.cursor;
    try e.edit(.backspace);
    try t.expectEqual(end - "🇬🇧".len, e.cursor);
    try t.expect(std.mem.endsWith(u8, e.text.items, "🇬🇧"));
}

test "the final partial search window still honors a hard break before flags" {
    var text: [2049]u8 = @splat('x');
    text[1000] = '\n';
    for (0..131) |i| @memcpy(text[1001 + i * 8 ..][0..8], "🇬🇧");
    try std.testing.expectEqual(1001, unicode.clusterStart(&text, 2048));
    try std.testing.expectEqual(1001, unicode.clusterStart(&text, 2047));
}

test "whole-detail indexing keeps hard breaks separate from following combining marks" {
    var e = Editor{ .gpa = std.testing.allocator };
    defer e.deinit();
    inline for (.{ "\n", "\r\n" }) |lf| {
        try e.loadDraft("a" ++ lf ++ "\u{301}月");
        try e.indexAll();
        try std.testing.expectEqual(1 + lf.len, try e.step(1, false));
        try std.testing.expectEqual(1 + lf.len, try e.step(1 + lf.len + "\u{301}".len, true));
    }
}

test "jump anchors are boundaries in the full composed-character index" {
    const t = std.testing;
    const fragment = "слово a\u{301}क्‍ष\u{600}ب👩‍💻🇯🇵🇬🇧1️⃣\u{1100}\u{1161}\u{11a8}한」";
    var text: [40 * fragment.len]u8 = undefined;
    for (0..40) |i| @memcpy(text[i * fragment.len ..][0..fragment.len], fragment);
    var marks: std.bit_set.Dynamic = .{};
    defer marks.deinit(t.allocator);
    try marks.resize(t.allocator, text.len + 1, false);
    try unicode.markClusters(&text, 0, &marks);
    for (1025..1025 + fragment.len) |byte| {
        const start = unicode.clusterStart(&text, byte);
        try t.expect(start <= byte and marks.isSet(start));
    }
}

test "vertical keys at the two outer edges need no layout or cluster index" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    const text: [32768]u8 = @splat('x');
    try e.loadDraft(&text);
    try e.edit(.down);
    try t.expectEqual(text.len, e.cursor);
    try e.edit(.home);
    try e.edit(.up);
    try t.expectEqual(0, e.cursor);
    try t.expect(e.rows.starts.capacity() == 0 and e.boundaries.capacity() == 0);
}

test "tail edits keep only the unaffected prefix of a long wrapped line" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    const text: [8192]u8 = @splat('a');
    e.rows.resize(10);
    try e.loadDraft(&text);
    try e.edit(.up);
    try t.expectEqual(8182, e.cursor);
    try e.edit(.{ .text = "Z" });
    try t.expect(e.rows.after >= 8150 and e.rows.after <= 8180);
    try e.edit(.up);
    try t.expectEqual(8173, e.cursor);
    try e.edit(.down);
    try t.expectEqual(8183, e.cursor);
}

test "repair near the start is local and partial index pages never split a combining run" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    const tail: [16384]u8 = @splat('z');
    try e.loadDraft("x\n中" ++ &tail);
    try e.edit(.home);
    try e.edit(.{ .text = "字" });
    try t.expect(e.indexed <= "字x\n".len);
    try e.loadDraft("x" ++ &tail);
    try e.edit(.home);
    try e.edit(.{ .text = "字" });
    try t.expect(e.indexed < 2048);
    var run: [4096]u8 = undefined;
    for (0..run.len / 2) |i| @memcpy(run[i * 2 ..][0..2], "\u{301}");
    const text = try std.mem.concat(t.allocator, u8, &.{ "a", &run, "b" });
    defer t.allocator.free(text);
    try e.loadDraft(text);
    try e.edit(.home);
    try e.edit(.right);
    try t.expectEqual(1 + run.len, e.cursor);
    try e.edit(.backspace);
    try t.expectEqualStrings("b", e.text.items);
}

test "editing recalled text then moving to the edge does not discard the edit" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for ([_]Bytes{ "old", "recent" }) |text| {
        try e.loadDraft(text);
        try e.remember();
    }
    try e.edit(.history_previous);
    try e.edit(.{ .text = "!" });
    try e.edit(.up);
    try t.expectEqual(0, e.cursor);
    try e.edit(.down);
    try t.expectEqualStrings("recent!", e.text.items);
    try t.expectEqual(7, e.cursor);
    try e.edit(.undo);
    try t.expectEqualStrings("recent", e.text.items);
}

test "the preview clips a wide cluster in the last cell without calling it oversized" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for ([_]Bytes{ "ab中", "ab😀" }) |text| {
        try e.loadDraft(text);
        try e.edit(.left);
        const view = try e.window(3);
        try t.expect(!view.after and view.end == 2);
        try e.edit(.right);
        const tail = try e.window(3);
        try t.expect(!tail.before and tail.start == 1 and tail.end == text.len);
    }
}

test "the preview allows two cells per ambiguous non-ASCII scalar" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for (0..60) |_| try e.edit(.{ .text = "α" });
    const window = try e.window(77);
    try t.expectEqual(38 * "α".len, window.end - window.start);
}

test "restored CRLF is a single editable boundary, including after a join" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    try e.loadDraft("a\r\nb");
    try e.edit(.left);
    try e.edit(.left);
    try t.expectEqual(1, e.cursor);
    try e.edit(.right);
    try t.expectEqual(3, e.cursor);
    try e.edit(.backspace);
    try t.expectEqualStrings("ab", e.text.items);
    try e.loadDraft("a\rx\nb");
    try e.edit(.left);
    try e.edit(.left);
    try e.edit(.backspace);
    try t.expectEqualStrings("a\r\nb", e.text.items);
    try t.expectEqual(3, e.cursor);
    try e.edit(.left);
    try e.edit(.delete);
    try t.expectEqualStrings("ab", e.text.items);
}

test "grapheme edits, paste undo and draft/history snapshots are independent" {
    const t = std.testing;
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    try e.edit(.{ .paste = "a\r\nb\r中e\u{301}👩‍💻" });
    try e.edit(.backspace);
    try t.expectEqualStrings("a\nb\n中e\u{301}", e.text.items);
    try e.edit(.left);
    try e.edit(.delete);
    try t.expectEqualStrings("a\nb\n中", e.text.items);
    try e.edit(.undo);
    try e.edit(.undo);
    try t.expectEqualStrings("a\nb\n中e\u{301}👩‍💻", e.text.items);
    try e.remember();
    try e.edit(.{ .text = "abc" });
    try e.edit(.left);
    try e.edit(.history_previous);
    try e.edit(.backspace);
    try e.edit(.history_next);
    try t.expectEqualStrings("abc", e.text.items);
    try t.expectEqual(2, e.cursor);
    try e.edit(.history_previous);
    try t.expect(std.mem.endsWith(u8, e.text.items, "👩‍💻"));
}
