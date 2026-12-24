//! Attribute ranges over the original UTF-8. Wrapping and search keep the same offsets.
const std = @import("std");
const Editor = @import("editor.zig").Editor;
const Bytes = []const u8;
pub const Style = enum { plain, accent, bold, underline, added, removed };

fn code(line: Bytes, styles: []Style) void {
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        const c = line[i];
        i += 1;
        if (c == '"' or c == '\'') {
            while (i < line.len) {
                const ch = line[i];
                i += 1;
                if (ch == c) break;
                if (ch == '\\' and i < line.len) i += 1;
            }
            @memset(styles[start..i], .underline);
        } else if (c == '#' or (c == '/' and i < line.len and line[i] == '/')) {
            @memset(styles[start..], .bold);
            return;
        } else if (std.ascii.isAlphanumeric(c) or c == '_') {
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
            if (std.ascii.isDigit(c) or std.meta.stringToEnum(enum {
                @"const",
                @"var",
                let,
                function,
                def,
                @"fn",
                @"pub",
                @"return",
                @"if",
                @"else",
                @"for",
                @"while",
                @"try",
                @"catch",
                @"struct",
                class,
                import,
                from,
                true,
                false,
                null,
            }, line[start..i]) != null) @memset(styles[start..i], .accent);
        }
    }
}

fn markdown(line: Bytes, styles: []Style) void {
    var hashes: usize = 0;
    while (hashes < line.len and line[hashes] == '#') hashes += 1;
    if (hashes > 0 and hashes <= 6 and hashes < line.len and line[hashes] == ' ') {
        @memset(styles, .accent);
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        i += 1;
        switch (line[start]) {
            '|', '>' => styles[start] = .accent,
            '`', '*' => |ch| {
                const marker: Bytes = if (ch == '`') "`" else "**";
                if (!std.mem.startsWith(u8, line[start..], marker)) continue;
                const end = std.mem.findPos(u8, line, start + marker.len, marker) orelse continue;
                i = end + marker.len;
                @memset(styles[start..i], if (ch == '`') .accent else .bold);
            },
            '[' => {
                const end = std.mem.findScalarPos(u8, line, i, ']') orelse return;
                i = end + 1;
                if (i < line.len and line[i] == '(') @memset(styles[start..i], .underline);
            },
            else => {},
        }
    }
}

const Hunk = struct {
    old: usize,
    new: usize,

    fn count(range: Bytes, sign: u8) ?usize {
        if (range.len < 2 or range[0] != sign) return null;
        var fields = std.mem.splitScalar(u8, range[1..], ',');
        _ = std.fmt.parseInt(usize, fields.next().?, 10) catch return null;
        const n = fields.next() orelse return 1;
        if (fields.next() != null) return null;
        return std.fmt.parseInt(usize, n, 10) catch null;
    }
    fn parse(line: Bytes) ?Hunk {
        const tail = std.mem.cutPrefix(u8, line, "@@ ") orelse return null;
        var it = std.mem.tokenizeScalar(u8, tail, ' ');
        const old = count(it.next() orelse return null, '-') orelse return null;
        const new = count(it.next() orelse return null, '+') orelse return null;
        if (!std.mem.eql(u8, it.next() orelse return null, "@@")) return null;
        return .{ .old = old, .new = new };
    }
    fn consume(self: *Hunk, line: Bytes) ?Style {
        if (line.len == 0) return null;
        switch (line[0]) {
            '+' => if (self.new == 0) return null,
            '-' => if (self.old == 0) return null,
            ' ' => if (self.old == 0 or self.new == 0) return null,
            '\\' => return .plain,
            else => return null,
        }
        if (line[0] != '+') self.old -= 1;
        if (line[0] != '-') self.new -= 1;
        return if (line[0] == '+') .added else if (line[0] == '-') .removed else .plain;
    }
};

pub fn classify(text: Bytes, styles: []Style) void {
    @memset(styles, .plain);
    var fence: Bytes = "";
    var diff = false;
    var hunk: ?Hunk = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const offset = @intFromPtr(raw.ptr) - @intFromPtr(text.ptr);
        if (hunk) |*part| {
            if (part.consume(raw)) |style| {
                @memset(styles[offset..][0..raw.len], style);
                continue;
            }
            hunk = null;
        }
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        const at = @intFromPtr(line.ptr) - @intFromPtr(text.ptr);
        const row = styles[at..][0..line.len];
        var n: usize = 0;
        if (line[0] == '`' or line[0] == '~') {
            while (n < line.len and line[n] == line[0]) n += 1;
        }
        if (n >= 3 and fence.len == 0) {
            fence = line[0..n];
            diff = std.mem.eql(u8, std.mem.trim(u8, line[n..], " \t"), "diff");
            @memset(row, .accent);
        } else if (fence.len != 0 and n == line.len and n >= fence.len and line[0] == fence[0]) {
            fence = "";
            diff = false;
            @memset(row, .accent);
        } else if (fence.len != 0 and !diff) {
            code(line, row);
        } else if (std.mem.startsWith(u8, line, "@@") or std.mem.startsWith(u8, line, "diff --git ")) {
            if (fence.len == 0) hunk = Hunk.parse(line);
            @memset(row, .accent);
        } else if (diff and (raw[0] == '+' or raw[0] == '-')) {
            @memset(row, if (raw[0] == '+') .added else .removed);
        } else if (!diff) markdown(line, row);
    }
}

test "bare patch ends with its hunk and a shorter nested fence remains literal" {
    const text = "@@ -1 +1 @@\n-old\n+new\n- list\n````zig\n```\nconst x = 1;\n````\n# end";
    var styles: [text.len]Style = undefined;
    classify(text, &styles);
    for ([_]Bytes{ "-old", "+new", "- list", "const", "# end" }, [_]Style{ .removed, .added, .plain, .accent, .accent }) |word, expected| {
        try std.testing.expectEqual(expected, styles[std.mem.find(u8, text, word).?]);
    }
}

pub fn draw(term: anytype, editor: *const Editor, styles: []const Style, from: usize, to: usize) !void {
    const text = editor.text.items;
    if (!term.color) return term.draft(text[from..to], false);
    var at = from;
    while (at < to) {
        const style = styles[at];
        var end = at + 1;
        while (end < to and (styles[end] == style or !editor.boundaries.isSet(end))) end += 1;
        switch (style) {
            .plain => {},
            .accent => try term.highlight(),
            .bold => try term.write("\x1b[1m"),
            .underline => try term.write("\x1b[4m"),
            .added => try term.write("\x1b[32m"),
            .removed => try term.write("\x1b[31m"),
        }
        try term.draft(text[at..end], false);
        if (style != .plain) try term.write("\x1b[0m");
        at = end;
    }
}

test "style ranges span wraps without crossing fences or consuming link targets" {
    const text = "# Heading\r\n| 中 | [link](url) |\n```zig\nconst s = \"a\";\n```\n```diff\n-old\n+new\n```\nplain";
    var styles: [text.len]Style = undefined;
    classify(text, &styles);
    const t = std.testing;
    for ([_]Bytes{ "Heading", "|", "link", "url", "const", "\"a", "-old", "+new", "plain" }, [_]Style{ .accent, .accent, .underline, .plain, .accent, .underline, .removed, .added, .plain }) |word, expected| {
        try t.expectEqual(expected, styles[std.mem.find(u8, text, word).?]);
    }
}
