//! Bounded, data-only metadata. No YAML tags, aliases, merge keys or external includes.
// Pi coding-agent/src/utils/frontmatter.ts, core/{skills,prompt-templates}.ts (MIT, Earendil Inc.).
const std = @import("std");
const cli = @import("cli.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Document = struct {
    raw: Bytes,
    body: Bytes,
    name: ?Bytes = null,
    description: ?Bytes = null,
    manual: bool = false,

    pub fn hint(self: Document, a: Allocator) !Bytes {
        if (self.description) |text| if (text.len != 0) return text;
        var lines = std.mem.splitScalar(u8, self.body, '\n');
        while (lines.next()) |line| {
            if ((try cli.trimPipe(line)).len == 0) continue;
            var it = (try std.unicode.Utf8View.init(line)).iterator();
            var units: usize = 0;
            while (it.i < line.len) {
                const start = it.i;
                units += if (it.nextCodepoint().? > 0xffff) @as(usize, 2) else 1;
                if (units > 60) return std.mem.concat(a, u8, &.{ line[0..start], "..." });
            }
            return line;
        }
        return "";
    }
};

fn bare(s: Bytes) Bytes {
    for (s, 0..) |ch, i| if (ch == '#' and (i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t')) return std.mem.trimEnd(u8, s[0..i], " \t");
    return s;
}
fn scalar(a: Allocator, raw: Bytes) !?Bytes {
    if (raw.len == 0) return null;
    if (raw[0] == '\'' or raw[0] == '"') {
        const q = raw[0];
        var i: usize = 1;
        while (i < raw.len) : (i += 1) {
            if (q == '"' and raw[i] == '\\') {
                i += 1;
                continue;
            }
            if (raw[i] != q) continue;
            if (q == '\'' and i + 1 < raw.len and raw[i + 1] == q) {
                i += 1;
                continue;
            }
            const rest = std.mem.trimStart(u8, raw[i + 1 ..], " \t");
            if (rest.len != 0 and rest[0] != '#') return error.InvalidFrontmatter;
            if (q == '\'') return try std.mem.replaceOwned(u8, a, raw[1..i], "''", "'");
            const value = @import("protocol/wire.zig").parse(a, raw[0 .. i + 1]) catch |err| return if (err == error.OutOfMemory) err else error.InvalidFrontmatter;
            return if (value == .string) value.string else error.InvalidFrontmatter;
        }
        return error.InvalidFrontmatter;
    }
    const value = bare(raw);
    if (value.len == 0 or std.mem.eql(u8, value, "~")) return null;
    if (std.mem.findScalar(u8, "!&*[{>|", value[0]) != null or std.mem.find(u8, value, ": ") != null) return error.UnsupportedFrontmatter;
    for ([_]Bytes{ "null", "true", "false" }) |word| if (std.ascii.eqlIgnoreCase(word, value)) return null;
    if (std.fmt.parseFloat(f64, value)) |_| return null else |_| {}
    return value;
}

fn block(a: Allocator, lines: Bytes, folded: bool, strip: bool) !Bytes {
    var input = std.mem.splitScalar(u8, lines, '\n');
    var out: std.ArrayList(u8) = .empty;
    var indent: ?usize = null;
    var blank = false;
    while (input.next()) |line| {
        const text = std.mem.trimStart(u8, line, " ");
        if (text.len == 0) {
            if (out.items.len != 0) try out.append(a, '\n');
            blank = true;
            continue;
        }
        const spaces = line.len - text.len;
        if (indent == null) indent = spaces;
        if (spaces < indent.? or spaces == 0) return error.InvalidFrontmatter;
        if (out.items.len != 0 and (!folded or !blank)) try out.append(a, if (folded) ' ' else '\n');
        try out.appendSlice(a, line[indent.?..]);
        blank = false;
    }
    out.items.len = std.mem.trimEnd(u8, out.items, "\n").len;
    if (!strip and out.items.len != 0) try out.append(a, '\n');
    return out.items;
}

pub fn parse(a: Allocator, raw: Bytes) !Document {
    var text = std.mem.cutPrefix(u8, raw, "\xef\xbb\xbf") orelse raw;
    if (std.mem.findScalar(u8, text, '\r') != null) {
        const normalized = try std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
        std.mem.replaceScalar(u8, normalized, '\r', '\n');
        text = normalized;
    }
    if (!std.mem.startsWith(u8, text, "---\n")) return .{ .raw = text, .body = text };
    var pos: usize = 4;
    var doc: Document = .{ .raw = text, .body = "" };
    var seen = std.StringHashMapUnmanaged(void).empty;
    while (pos < text.len and pos <= 65536) {
        const end = std.mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[pos..end], " \t");
        pos = @min(text.len, end + 1);
        if (std.mem.eql(u8, line, "---")) {
            doc.body = try cli.trimPipe(text[pos..]);
            return doc;
        }
        if (line.len == 0 or line[0] == '#') continue;
        const pair = std.mem.cutScalar(u8, line, ':') orelse return error.InvalidFrontmatter;
        const key = std.mem.trimEnd(u8, pair[0], " ");
        if (key.len == 0 or key.len > 128 or seen.count() >= 128) return error.InvalidFrontmatter;
        for (key) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.UnsupportedFrontmatter;
        if ((try seen.getOrPut(a, key)).found_existing) return error.InvalidFrontmatter;
        const value = std.mem.trimStart(u8, pair[1], " \t");
        const nested = pos;
        while (pos < text.len and (text[pos] == ' ' or text[pos] == '\n')) {
            pos = if (std.mem.findScalarPos(u8, text, pos, '\n')) |n| n + 1 else text.len;
        }
        const children = std.mem.trimEnd(u8, text[nested..pos], "\n");
        if (std.mem.eql(u8, key, "disable-model-invocation")) {
            const flag = bare(value);
            if (children.len != 0 or (!std.ascii.eqlIgnoreCase(flag, "true") and !std.ascii.eqlIgnoreCase(flag, "false"))) return error.InvalidFrontmatter;
            doc.manual = std.ascii.eqlIgnoreCase(flag, "true");
        } else if (std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "description")) {
            const field = if (std.mem.eql(u8, key, "name")) &doc.name else &doc.description;
            const kind = bare(value);
            if (kind.len > 0 and (kind[0] == '|' or kind[0] == '>')) {
                if (kind.len > 2 or (kind.len == 2 and kind[1] != '-')) return error.UnsupportedFrontmatter;
                field.* = try block(a, children, kind[0] == '>', kind.len == 2);
            } else {
                if (children.len != 0) return error.UnsupportedFrontmatter;
                field.* = try scalar(a, value);
            }
        }
    }
    return error.InvalidFrontmatter;
}

test "CRLF and BOM, escaped quotes, folded descriptions and explicit-only skills" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const d = try parse(a, "\xef\xbb\xbf---\r\nname: 'don''t'\r\ndescription: >-\n  hello\n  world\ndisable-model-invocation: true\nmetadata:\n  nested: value\n---\n  body\r\n");
    try t.expectEqualStrings("don't", d.name.?);
    try t.expectEqualStrings("hello world", d.description.?);
    try t.expect(d.manual);
    try t.expectEqualStrings("body", d.body);
    try t.expectError(error.InvalidFrontmatter, parse(a, "---\nname: x\nname: y\n---\n"));
    try t.expectError(error.UnsupportedFrontmatter, parse(a, "---\ndescription: *alias\n---\n"));
}
