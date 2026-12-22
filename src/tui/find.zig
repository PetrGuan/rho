//! Read-only Find in the history list; the owner advances one bounded slice per poll.
// Pi tui/src/alt-screen-search.ts and tui-alt-screen.ts (MIT, Earendil Inc.).
const std = @import("std");
const cli = @import("../cli.zig");
const Fold = @import("../platform/unicode.zig").Fold;
const Terminal = @import("../platform/tty.zig").Terminal;
const Key = @import("input.zig").Key;
const Editor = @import("editor.zig").Editor;
const Bytes = []const u8;
const query_limit = 256;
const max_hits = 4096;

pub const Hit = struct { ordinal: u32, from: u32, to: u32 };

const Tokens = struct {
    it: std.unicode.Utf8Iterator,
    space: bool = true,
    at: usize = 0,

    fn init(bytes: Bytes) !Tokens {
        return .{ .it = (try std.unicode.Utf8View.init(bytes)).iterator() };
    }
    fn next(self: *Tokens, fold: *Fold) !?u21 {
        while (self.it.i < self.it.bytes.len) {
            self.at = self.it.i;
            const raw = self.it.nextCodepoint().?;
            if (raw == '\r' and self.it.i < self.it.bytes.len and self.it.bytes[self.it.i] == '\n') continue;
            const cp = if (@import("../platform/tty.zig").replaced(raw)) '?' else raw;
            if (cli.whitespace(cp)) {
                if (self.space) continue;
                self.space = true;
                return ' ';
            }
            self.space = false;
            return try fold.scalar(cp);
        }
        return null;
    }
};

pub const Find = struct {
    query: Editor,
    fold: Fold = .{},
    needle: [query_limit]u21 = undefined,
    links: [query_limit]u16 = undefined,
    len: usize = 0,
    hits: std.ArrayList(Hit) = .empty,
    current: usize = 0,
    anchor: usize,
    next: usize = 0,
    pending: bool = false,
    truncated: bool = false,
    navigation: i32 = 0,
    problem: ?Bytes = null,
    revision: u64 = 1,

    pub fn create(gpa: std.mem.Allocator, anchor: usize) !*Find {
        const self = try gpa.create(Find);
        self.* = .{ .query = .{ .gpa = gpa }, .anchor = anchor };
        return self;
    }
    pub fn destroy(self: *Find) void {
        const gpa = self.query.gpa;
        self.query.deinit();
        self.hits.deinit(gpa);
        self.fold.deinit();
        gpa.destroy(self);
    }
    pub fn hit(self: *const Find) ?Hit {
        return if (self.pending or self.hits.items.len == 0) null else self.hits.items[self.current];
    }
    pub fn reject(self: *Find, reason: Bytes) void {
        self.problem = reason;
        self.revision +%= 1;
        self.len = 0;
        self.pending = false;
        self.hits.clearRetainingCapacity();
    }
    fn prepare(self: *Find) !void {
        var pattern: [query_limit]u21 = undefined;
        var count: usize = 0;
        var tokens = try Tokens.init(self.query.text.items);
        while (try tokens.next(&self.fold)) |cp| {
            pattern[count] = cp;
            count += 1;
        }
        if (count != 0 and pattern[count - 1] == ' ') count -= 1;
        self.problem = null;
        if (std.mem.eql(u21, self.needle[0..self.len], pattern[0..count])) return;
        if (self.hit()) |old| self.anchor = old.ordinal;
        self.hits.clearRetainingCapacity();
        self.len = count;
        self.truncated = false;
        self.next = 0;
        self.navigation = 0;
        self.pending = count != 0;
        if (!self.pending) return;
        @memcpy(self.needle[0..count], pattern[0..count]);
        self.links[0] = 0;
        var prefix: usize = 0;
        for (1..count) |i| {
            while (prefix != 0 and pattern[i] != pattern[prefix]) prefix = self.links[prefix - 1];
            if (pattern[i] == pattern[prefix]) prefix += 1;
            self.links[i] = @intCast(prefix);
        }
    }
    /// Match non-overlapping literals, retaining only one query's worth of source positions.
    pub fn scan(self: *Find, text: Bytes) !void {
        var positions: [query_limit]u32 = undefined;
        var seen: usize = 0;
        var matched: usize = 0;
        var tokens = try Tokens.init(text);
        while (try tokens.next(&self.fold)) |cp| {
            positions[seen % query_limit] = @intCast(tokens.at);
            seen += 1;
            while (matched != 0 and cp != self.needle[matched]) matched = self.links[matched - 1];
            if (cp == self.needle[matched]) matched += 1;
            if (matched != self.len) continue;
            if (self.hits.items.len == max_hits) {
                self.truncated = true;
                return;
            }
            try self.hits.append(self.query.gpa, .{ .ordinal = @intCast(self.next), .from = positions[(seen - self.len) % query_limit], .to = @intCast(tokens.it.i) });
            matched = 0;
        }
        self.next += 1;
    }
    pub fn finish(self: *Find) void {
        self.pending = false;
        self.current = 0;
        for (self.hits.items, 0..) |h, i| {
            if (h.ordinal < self.anchor) continue;
            self.current = i;
            break;
        }
        self.cycle(self.navigation);
        self.navigation = 0;
        self.revision +%= 1;
    }
    fn cycle(self: *Find, delta: i32) void {
        if (self.pending) {
            self.navigation +|= delta;
        } else if (self.hits.items.len != 0) {
            self.current = @intCast(@mod(@as(i64, @intCast(self.current)) + delta, @as(i64, @intCast(self.hits.items.len))));
        }
    }
    pub fn direction(k: Key) ?i32 {
        return switch (k) {
            .enter, .down, .search_next => 1,
            .newline, .up, .search_previous => -1,
            else => null,
        };
    }
    pub fn input(self: *Find, k: Key) !void {
        self.revision +%= 1;
        if (direction(k)) |delta| {
            if (self.len != 0) self.problem = null;
            return self.cycle(delta);
        }
        switch (k) {
            .left, .right, .home, .end => return self.query.edit(k),
            .backspace, .delete, .clear, .kill, .undo => try self.query.edit(k),
            .text, .paste => {
                const bytes = if (k == .text) k.text else k.paste;
                if (bytes.len > query_limit - self.query.text.items.len) {
                    self.problem = "Limit: 256 B";
                    return;
                }
                var buf: [query_limit]u8 = undefined;
                for (bytes, 0..) |ch, i| buf[i] = switch (ch) {
                    '\t', '\n', '\r' => ' ',
                    else => ch,
                };
                const value = buf[0..bytes.len];
                try self.query.edit(if (k == .text) .{ .text = value } else .{ .paste = value });
            },
            .bad_paste => {
                self.problem = "Invalid paste";
                return;
            },
            else => return,
        }
        self.prepare() catch |err| {
            if (err != error.UnicodeLibraryUnavailable) return err;
            self.reject("Unicode unavailable");
        };
    }
    pub fn draw(self: *Find, t: *Terminal, width: usize) !void {
        var buf: [64]u8 = undefined;
        const status: Bytes = self.problem orelse if (self.pending) "Searching" else if (self.len == 0) "Find" else if (self.hits.items.len == 0) "No matches" else try std.fmt.bufPrint(&buf, "{d}/{d}{s}", .{ self.current + 1, self.hits.items.len, if (self.truncated) @as(Bytes, "+") else "" });
        const prefix: Bytes = if (status.len + 3 <= width) status else if (width < 3) "" else if (self.problem != null) "!" else if (self.pending) "~" else if (self.len != 0 and self.hits.items.len == 0) "-" else "/";
        if (prefix.len != 0) {
            try t.write(prefix);
            try t.write(" ");
        }
        const room = width -| (if (prefix.len == 0) @as(usize, 1) else prefix.len + 2);
        const span = try self.query.window(room);
        const query = self.query.text.items;
        if (span.before) try t.write("?");
        try t.draft(query[span.start..self.query.cursor], false);
        try t.write("|");
        try t.draft(query[self.query.cursor..span.end], false);
        if (span.after) try t.write("?");
    }
};

/// Narrow the selected row around the match without styling a partial grapheme.
pub fn preview(t: *Terminal, e: *Editor, h: Hit, width: usize, more: bool) !void {
    const text = e.text.items;
    // Locate the containing cluster lazily; no need to segment an entire long
    // message again when cycling between occurrences in the same few rows.
    var from: usize = h.from;
    if (from != 0) {
        const prev = try e.step(from, true);
        if (try e.step(prev, false) > from) from = prev;
    }
    const brackets = !t.color and width >= 6;
    var room: usize = if (brackets) width - 2 else width;
    var start = from;
    while (start != 0) {
        const previous = try e.step(start, true);
        const cells = @max(1, try e.rows.cells.width(text[previous..start]));
        if (width - room + cells > width / 3) break;
        room -= cells;
        start = previous;
    }
    if (start != 0 and room > 2) {
        try t.write("<");
        room -= 1;
    }
    try t.draft(text[start..from], false);
    var end = from;
    var to = from;
    while (end < text.len) {
        const next = try e.step(end, false);
        const part = text[end..next];
        const cells = @max(1, try e.rows.cells.width(part));
        if (cells > room or (end != from and cells == room and (next < text.len or more))) break;
        if (end < h.to) to = next;
        end = next;
        room -= cells;
    }
    if (end == from) return t.write("?");
    if (t.color) try t.write("\x1b[1;4m") else if (brackets) try t.write("[");
    try t.draft(text[from..to], false);
    if (t.color) try t.write("\x1b[22;24m") else if (brackets) try t.write("]");
    if (end > to) try t.draft(text[to..end], false);
    if (room != 0 and (end != text.len or more)) try t.write(">");
}

test "Find folds Unicode scalars and whitespace, preserves byte offsets and wraps at the viewport" {
    const t = std.testing;
    const f = try Find.create(t.allocator, 1);
    defer f.destroy();
    try f.input(.{ .text = "\tλ  ς " });
    const line = "前 Λ\r\n　Σ and λ ς";
    try f.scan("Λ Σ");
    try f.scan(line);
    f.finish();
    try t.expectEqual(3, f.hits.items.len);
    const h = f.hit().?;
    try t.expectEqual(1, h.ordinal);
    try t.expectEqualStrings("Λ\r\n　Σ", line[h.from..h.to]);
    try f.input(.{ .text = " " });
    try t.expect(!f.pending and f.current == 1);
    try f.input(.search_previous);
    try f.input(.up);
    try t.expectEqual(2, f.current);
    try f.input(.enter);
    try t.expectEqual(0, f.current);
}

test "Find rejects oversized edits, replaces partial work and bounds non-overlapping matches" {
    const t = std.testing;
    const f = try Find.create(t.allocator, 0);
    defer f.destroy();
    try f.input(.{ .text = "aba" });
    try f.scan("ababa");
    try t.expectEqual(1, f.hits.items.len);
    try f.input(.{ .text = "b" });
    try t.expect(f.next == 0 and f.hits.items.len == 0);
    const run: [(max_hits + 1) * 2]u8 = @splat('a');
    try f.input(.{ .paste = run[0..query_limit] });
    try t.expect(f.problem != null and f.pending);
    try t.expectEqualStrings("abab", f.query.text.items);
    try f.scan("abab");
    try f.input(.bad_paste);
    try t.expect(f.pending and f.next == 1 and f.hits.items.len == 1);
    try f.input(.clear);
    try f.input(.{ .text = "aa" });
    try f.input(.up);
    try f.scan(&run);
    f.finish();
    try t.expect(f.truncated and f.hits.items.len == max_hits);
    try t.expectEqual(max_hits * 2, f.hit().?.to);
}

fn exercise(a: std.mem.Allocator) !void {
    const f = try Find.create(a, 0);
    defer f.destroy();
    try f.input(.{ .paste = "a\ta" });
    try f.scan("A   a\na a");
    f.finish();
    try std.testing.expectEqual(2, f.hits.items.len);
}

test "an interrupted search owns only its query and the collected offsets" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{});
}
