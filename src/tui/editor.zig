//! In-memory draft. All cursor positions are UTF-8 offsets at grapheme boundaries.
// Input and history behavior based on Pi tui/src/components/editor.ts (MIT, Earendil Inc.).
const std = @import("std");
const unicode = @import("../platform/unicode.zig");
const limits = @import("../limits.zig");
const Key = @import("input.zig").Key;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const Snapshot = struct { text: Bytes, cursor: usize };
const Archive = struct {
    entries: std.ArrayList(Snapshot) = .empty,
    bytes: usize = 0,
    fn clear(self: *Archive, gpa: Allocator) void {
        for (self.entries.items) |s| gpa.free(s.text);
        self.entries.deinit(gpa);
        self.* = .{};
    }
    fn push(self: *Archive, gpa: Allocator, value: Snapshot) !void {
        const copy = try gpa.dupe(u8, value.text);
        errdefer gpa.free(copy);
        while (self.entries.items.len >= 64 or self.bytes + copy.len > limits.max.frame) {
            const first = self.entries.orderedRemove(0);
            self.bytes -= first.text.len;
            gpa.free(first.text);
        }
        try self.entries.append(gpa, .{ .text = copy, .cursor = value.cursor });
        self.bytes += copy.len;
    }
};

pub const Editor = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    typing: bool = false,
    undo: Archive = .{},
    history: Archive = .{},
    draft: ?Snapshot = null,
    position: usize = 0,
    boundaries: std.bit_set.Dynamic = .{},
    indexed: bool = false,

    pub fn deinit(self: *Editor) void {
        self.reset();
        self.text.deinit(self.gpa);
        self.boundaries.deinit(self.gpa);
        self.history.clear(self.gpa);
    }
    pub fn reset(self: *Editor) void {
        if (self.draft) |old| self.gpa.free(old.text);
        self.draft = null;
        self.text.clearRetainingCapacity();
        self.indexed = false;
        self.cursor = 0;
        self.typing = false;
        self.undo.clear(self.gpa);
    }
    pub fn remember(self: *Editor) !void {
        if (self.text.items.len > 0) try self.history.push(self.gpa, .{ .text = self.text.items, .cursor = self.text.items.len });
        self.reset();
    }
    fn capture(self: *const Editor) Snapshot {
        return .{ .text = self.text.items, .cursor = self.cursor };
    }
    fn restore(self: *Editor, s: Snapshot) !void {
        try self.text.ensureTotalCapacity(self.gpa, s.text.len);
        self.text.clearRetainingCapacity();
        self.text.appendSliceAssumeCapacity(s.text);
        self.cursor = s.cursor;
        self.indexed = false;
        self.typing = false;
    }
    fn recall(self: *Editor, previous: bool) !void {
        const total = self.history.entries.items.len;
        if (total == 0 or (!previous and self.draft == null)) return;
        if (self.draft == null) {
            self.draft = .{ .text = try self.gpa.dupe(u8, self.text.items), .cursor = self.cursor };
            self.position = total;
        }
        self.position = if (previous) self.position -| 1 else @min(total, self.position + 1);
        self.undo.clear(self.gpa);
        if (self.position < total) return self.restore(self.history.entries.items[self.position]);
        try self.restore(self.draft.?);
        self.gpa.free(self.draft.?.text);
        self.draft = null;
    }
    fn index(self: *Editor) !void {
        if (self.indexed) return;
        try self.boundaries.resize(self.gpa, self.text.items.len + 1, false);
        try unicode.markClusters(self.text.items, &self.boundaries);
        self.indexed = true;
    }
    fn shift(self: *Editor, left: bool) !usize {
        const text = self.text.items;
        if (left and self.cursor == 0) return 0;
        if (!left and self.cursor == text.len) return text.len;
        const pos = if (left) self.cursor - 1 else self.cursor;
        if (left and pos != 0 and text[pos] == '\n' and text[pos - 1] == '\r') return pos - 1;
        if (!left and std.mem.startsWith(u8, text[pos..], "\r\n")) return pos + 2;
        if (text[pos] < 128 and (pos + 1 == text.len or text[pos + 1] < 128)) return if (left) pos else pos + 1;
        try self.index();
        var at = if (left) pos else pos + 1;
        while (!self.boundaries.isSet(at)) {
            if (left) at -= 1 else at += 1;
        }
        return at;
    }
    fn replace(self: *Editor, from: usize, to: usize, bytes: Bytes, typing: bool) !void {
        if (from == to and bytes.len == 0) return;
        try limits.check(self.text.items.len - (to - from), bytes.len, limits.max.frame);
        if (!typing or !self.typing) try self.undo.push(self.gpa, self.capture());
        const suffix_delete = to == self.text.items.len and bytes.len == 0;
        try self.text.replaceRange(self.gpa, from, to - from, bytes);
        if (!suffix_delete) self.indexed = false;
        self.cursor = from + bytes.len;
        if (self.cursor > 0 and self.cursor < self.text.items.len and self.text.items[self.cursor - 1] == '\r' and self.text.items[self.cursor] == '\n') self.cursor += 1;
        if (self.cursor < self.text.items.len and self.cursor != 0 and self.text.items[self.cursor] >= 128) {
            try self.index();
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
    fn pasted(self: *Editor, data: Bytes) !void {
        const text = try self.gpa.alloc(u8, data.len);
        defer self.gpa.free(text);
        var n: usize = 0;
        for (data, 0..) |b, i| {
            if (b == '\n' and i > 0 and data[i - 1] == '\r') continue;
            text[n] = if (b == '\r') '\n' else b;
            n += 1;
        }
        try self.replace(self.cursor, self.cursor, text[0..n], false);
    }
    pub fn edit(self: *Editor, key: Key) !void {
        if (key != .text) self.typing = false;
        switch (key) {
            .text => |s| try self.replace(self.cursor, self.cursor, s, true),
            .paste => |s| try self.pasted(s),
            .newline => try self.replace(self.cursor, self.cursor, "\n", false),
            .backspace => try self.replace(try self.shift(true), self.cursor, "", false),
            .delete => try self.replace(self.cursor, try self.shift(false), "", false),
            .left => self.cursor = try self.shift(true),
            .right => self.cursor = try self.shift(false),
            .home => self.cursor = 0,
            .end => self.cursor = self.text.items.len,
            .kill => try self.replace(self.cursor, self.text.items.len, "", false),
            .clear => try self.replace(0, self.cursor, "", false),
            .up, .down => try self.recall(key == .up),
            .undo => if (self.undo.entries.pop()) |s| {
                defer self.gpa.free(s.text);
                self.undo.bytes -= s.text.len;
                try self.restore(s);
            },
            else => {},
        }
    }
};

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
    try e.edit(.up);
    try e.edit(.backspace);
    try e.edit(.down);
    try t.expectEqualStrings("abc", e.text.items);
    try t.expectEqual(2, e.cursor);
    try e.edit(.up);
    try t.expect(std.mem.endsWith(u8, e.text.items, "👩‍💻"));
}
