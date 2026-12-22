//! The editor holds one control slot per folded paste. Only a matching owned position expands;
//! literal marker text (or a literal NUL) in input, pasted data or a restored draft stays literal.
// Thresholds and labels: Pi tui/src/components/editor.ts:handlePaste (MIT, Earendil Inc.).
const std = @import("std");
const limits = @import("../limits.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Block = struct {
    refs: usize = 1,
    text: Bytes,
    label: [48]u8 = undefined,
    len: usize = 0,

    pub fn badge(self: *const Block, columns: usize) Bytes {
        if (self.len <= columns) return self.label[0..self.len];
        return if (columns >= 3) "[+]" else "+";
    }
    pub fn release(self: *Block, gpa: Allocator) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        gpa.free(self.text);
        gpa.destroy(self);
    }
};

const Slot = struct { at: usize, block: *Block };

pub const Pastes = struct {
    slots: std.ArrayList(Slot) = .empty,
    extra: usize = 0,
    serial: u32 = 0,

    pub fn deinit(self: *Pastes, gpa: Allocator) void {
        for (self.slots.items) |slot| slot.block.release(gpa);
        self.slots.deinit(gpa);
        self.* = .{};
    }
    /// Only the editor owner holds references. Undo/history copy positions, not immutable bodies.
    pub fn clone(self: Pastes, gpa: Allocator) !Pastes {
        var copy = self;
        copy.slots = try self.slots.clone(gpa);
        for (copy.slots.items) |slot| slot.block.refs += 1;
        return copy;
    }
    pub fn prepare(self: *Pastes, gpa: Allocator, text: Bytes) !?*Block {
        const line_count = 1 + std.mem.countScalar(u8, text, '\n');
        const chars = if (line_count <= 10 and text.len > 1000) try std.unicode.calcUtf16LeLen(text) else 0;
        if (line_count <= 10 and chars <= 1000) return null;
        if (self.slots.items.len >= 256) return error.TooManyPastes;
        if (self.serial == std.math.maxInt(u32)) return error.LimitExceeded;
        try self.slots.ensureUnusedCapacity(gpa, 1);
        const block = try gpa.create(Block);
        errdefer gpa.destroy(block);
        block.* = .{ .text = try gpa.dupe(u8, text) };
        const label = if (line_count > 10)
            std.fmt.bufPrint(&block.label, "[paste #{d} +{d} lines]", .{ self.serial + 1, line_count }) catch unreachable
        else
            std.fmt.bufPrint(&block.label, "[paste #{d} {d} chars]", .{ self.serial + 1, chars }) catch unreachable;
        block.len = label.len;
        return block;
    }
    pub fn badge(self: *const Pastes, at: usize, columns: usize) ?Bytes {
        for (self.slots.items) |slot| {
            if (slot.at == at) return slot.block.badge(columns);
            if (slot.at > at) break;
        }
        return null;
    }
    pub fn check(self: *const Pastes, len: usize, from: usize, to: usize, added: usize) !void {
        var kept = len - (to - from) + self.extra;
        if (from != to) for (self.slots.items) |slot| {
            if (slot.at >= from and slot.at < to) kept -= slot.block.text.len - 1;
        };
        try limits.check(kept, added, limits.max.frame);
    }
    /// All fallible work, including reserving a slot and the undo copy, precedes this edit.
    pub fn splice(self: *Pastes, gpa: Allocator, from: usize, to: usize, added: usize, insert: ?*Block) void {
        var i = self.slots.items.len;
        while (i > 0 and self.slots.items[i - 1].at >= to) {
            i -= 1;
            self.slots.items[i].at = self.slots.items[i].at - (to - from) + added;
        }
        const end = i;
        while (i > 0 and self.slots.items[i - 1].at >= from) {
            i -= 1;
            const block = self.slots.items[i].block;
            self.extra -= block.text.len - 1;
            block.release(gpa);
        }
        if (i < end) self.slots.replaceRangeAssumeCapacity(i, end - i, &.{});
        if (insert) |block| {
            block.refs += 1;
            self.serial += 1;
            self.extra += block.text.len - 1;
            self.slots.insertAssumeCapacity(i, .{ .at = from, .block = block });
        }
    }
    pub fn expand(self: *const Pastes, gpa: Allocator, text: Bytes) !?[]u8 {
        if (self.slots.items.len == 0) return null;
        const out = try gpa.alloc(u8, text.len + self.extra);
        var start: usize = 0;
        var dest = out;
        for (self.slots.items) |slot| {
            const n = slot.at - start;
            @memcpy(dest[0..n], text[start..slot.at]);
            const data = slot.block.text;
            @memcpy(dest[n..][0..data.len], data);
            dest = dest[n + data.len ..];
            start = slot.at + 1;
        }
        @memcpy(dest, text[start..]);
        return out;
    }
};

const Editor = @import("editor.zig").Editor;
const t = std.testing;
const lines = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9\n10";

test "fold exactly above ten lines or 1000 UTF-16 units, never by UTF-8 length" {
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    var emoji: [2004]u8 = undefined;
    for (0..501) |i| @memcpy(emoji[4 * i ..][0..4], "😀");
    try e.edit(.{ .paste = emoji[0..2000] });
    try e.edit(.{ .paste = "0\n1\n2\n3\n4\n5\n6\n7\n8\n9" });
    try t.expect(try e.expanded() == null);
    e.reset();
    try e.edit(.{ .paste = &emoji });
    try e.edit(.{ .paste = "0\r\n1\r2\r3\r4\n5\n6\n7\n8\n9\n10" });
    try t.expectEqual(2, e.cursor);
    try t.expectEqualStrings("[paste #1 1002 chars]", e.badge(0, 80).?);
    try t.expectEqualStrings("[paste #2 +11 lines]", e.badge(1, 80).?);
    try e.edit(.left);
    try e.edit(.backspace);
    const actual = (try e.expanded()).?;
    defer t.allocator.free(actual);
    try t.expectEqualStrings(lines, actual);
    try e.edit(.delete);
    try t.expect(e.text.items.len == 0 and try e.expanded() == null);
}

test "slot membership is positional even beside NUL, literal markers and Unicode" {
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    const raw = "[paste #1 +11 lines]\x00👩‍💻";
    try e.loadDraft(raw);
    try e.edit(.{ .paste = lines });
    try e.edit(.{ .text = "\u{301}" });
    try e.edit(.left);
    try t.expectEqual(raw.len + 1, e.cursor);
    try e.edit(.left);
    try t.expectEqual(raw.len, e.cursor);
    try e.edit(.{ .paste = "[paste #1 +11 lines]\n" ++ lines });
    const actual = (try e.expanded()).?;
    defer t.allocator.free(actual);
    try t.expectEqualStrings(raw ++ "[paste #1 +11 lines]\n" ++ lines ++ lines ++ "\u{301}", actual);
    try e.edit(.kill);
    try e.edit(.clear);
    try t.expect(e.pastes.extra == 0 and e.pastes.slots.items.len == 0);
    try e.edit(.undo);
    try e.edit(.undo);
    const restored = (try e.expanded()).?;
    defer t.allocator.free(restored);
    try t.expectEqualStrings(actual, restored);
}

test "active block count is bounded and a rejected edit keeps every slot" {
    var e: Editor = .{ .gpa = t.allocator };
    defer e.deinit();
    for (0..256) |_| try e.edit(.{ .paste = lines });
    try t.expectError(error.TooManyPastes, e.edit(.{ .paste = lines }));
    try t.expectEqual(256, e.cursor);
    try t.expectEqualStrings("[paste #256 +11 lines]", e.badge(255, 80).?);
    try e.edit(.backspace);
    try e.edit(.{ .paste = lines });
    try t.expectEqual(256 * lines.len, e.text.items.len + e.pastes.extra);
}

fn exercise(gpa: Allocator) !void {
    var e: Editor = .{ .gpa = gpa };
    defer e.deinit();
    try e.edit(.{ .paste = lines });
    try e.edit(.{ .text = "!" });
    try e.edit(.home);
    try e.edit(.{ .paste = "a\n" ++ lines });
    try e.remember();
    try e.edit(.{ .paste = "draft\n" ++ lines });
    try e.edit(.history_previous);
    try e.edit(.left);
    try e.edit(.backspace);
    try e.edit(.undo);
    const previous = (try e.expanded()).?;
    defer gpa.free(previous);
    try t.expectEqualStrings("a\n" ++ lines ++ lines ++ "!", previous);
    try e.edit(.history_next);
    const draft = (try e.expanded()).?;
    defer gpa.free(draft);
    try t.expectEqualStrings("draft\n" ++ lines, draft);
    try e.reveal(draft, 0, draft.len);
    try t.expect(try e.expanded() == null);
    try e.edit(.undo);
    try t.expectEqualStrings("[paste #1 +12 lines]", e.badge(0, 80).?);
}

test "all folded content and snapshot references are released on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}
